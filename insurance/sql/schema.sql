-- 損害保険(個人向け自動車保険) 契約・保険金  PostgreSQL 16
-- 使い方: createdb insurance && psql -v ON_ERROR_STOP=1 -d insurance -f schema.sql
CREATE EXTENSION IF NOT EXISTS btree_gist;

-- ① 契約 -------------------------------------------------------------
CREATE TABLE party (
  party_id   bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  name_kanji text NOT NULL,
  name_kana  text NOT NULL
);

CREATE TABLE agency (
  agency_id   bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  agency_code text NOT NULL UNIQUE,
  name        text NOT NULL
);

-- 精算規則。会社・商品ごとに異なるので、契約時の規則を証券に固定する
CREATE TABLE premium_rule (
  rule_code     text PRIMARY KEY,
  change_method text NOT NULL CHECK (change_method IN ('DAILY','MONTHLY')),
  cancel_method text NOT NULL CHECK (cancel_method IN ('DAILY','MONTHLY','SHORT')),
  rounding_unit int  NOT NULL CHECK (rounding_unit > 0),
  -- 異動が月割で解約が日割だと、異動直後の解約で既経過分が負になりうる
  CHECK (NOT (change_method = 'MONTHLY' AND cancel_method = 'DAILY'))
);

-- 短期率。既経過が max_days 以内、または max_months 以内なら該当。該当する中で最小の率を使う
CREATE TABLE short_rate (
  max_days   int UNIQUE,
  max_months int UNIQUE,
  rate       numeric(4,3) NOT NULL CHECK (rate <= 1),
  CHECK (num_nonnulls(max_days, max_months) = 1),
  -- 月割より契約者に有利になる率は誤り
  CHECK (rate >= coalesce(max_months / 12.0, max_days / 365.0))
);

-- 料率。実際の料率は会社の商品設計なので、差し替える前提の最小の形にしてある
CREATE TABLE tariff (
  tariff_id    int PRIMARY KEY,
  base_amount  numeric(12,0) NOT NULL,
  vehicle_rate numeric(8,6) NOT NULL
);
CREATE TABLE tariff_factor (
  tariff_id int  NOT NULL REFERENCES tariff,
  item      text NOT NULL CHECK (item IN ('GRADE','GRADE_ACC','AGE','USAGE')),
  key       text NOT NULL,
  factor    numeric(6,3) NOT NULL CHECK (factor > 0),
  PRIMARY KEY (tariff_id, item, key)
);

CREATE TABLE policy (
  policy_id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  policy_no          text NOT NULL UNIQUE,
  holder_id          bigint NOT NULL REFERENCES party,
  agency_id          bigint NOT NULL REFERENCES agency,
  insurance_period   tstzrange NOT NULL,
  previous_policy_id bigint UNIQUE REFERENCES policy,
  rule_code          text NOT NULL REFERENCES premium_rule,
  tariff_id          int  NOT NULL REFERENCES tariff,
  -- 契約への処理のたびに増やす。行を実際に更新するので、REPEATABLE READ で古い記録を
  -- 見たまま処理した側は、保険料がずれる代わりに直列化エラー(40001)になる
  revision           bigint NOT NULL DEFAULT 0,
  CHECK (NOT isempty(insurance_period) AND lower_inc(insurance_period) AND NOT upper_inc(insurance_period)
         AND NOT lower_inf(insurance_period) AND NOT upper_inf(insurance_period))
);

-- 契約に対する処理1件(新規・異動・訂正・解約)。版を作るのは必ずこの行
CREATE TABLE policy_transaction (
  txn_id       bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  policy_id    bigint NOT NULL REFERENCES policy,
  txn_type     text NOT NULL CHECK (txn_type IN ('NEW','ENDORSE','CORRECT','CANCEL','REGRADE')),
  effective_at timestamptz NOT NULL,   -- 効力がいつから生じるか
  recorded_at  timestamptz NOT NULL,   -- 会社がいつ記録したか
  reason       text NOT NULL,
  entered_by   text NOT NULL,
  approved_by  text,
  CHECK (approved_by IS DISTINCT FROM entered_by)
);
CREATE INDEX ON policy_transaction (policy_id, recorded_at);

-- 契約内容の版。有効期間 × 記録期間 の二つの時間軸を持つ
CREATE TABLE policy_version (
  version_id        bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  policy_id         bigint NOT NULL REFERENCES policy,
  valid_period      tstzrange NOT NULL CHECK (NOT isempty(valid_period)),
  recorded_period   tstzrange NOT NULL CHECK (NOT isempty(recorded_period)),
  registration_no   text NOT NULL,     -- 登録番号
  driver_age_cond   int  NOT NULL,     -- 運転者年齢条件 0=全年齢
  usage_type        text NOT NULL CHECK (usage_type IN ('LEISURE','COMMUTE','BUSINESS')),
  vehicle_insured   numeric(12,0),     -- 車両保険金額 NULL=付帯なし
  vehicle_deductible numeric(12,0) NOT NULL DEFAULT 0,
  grade             int NOT NULL CHECK (grade BETWEEN 1 AND 20),          -- 等級は後から訂正されうる
  accident_term     int NOT NULL CHECK (accident_term BETWEEN 0 AND 6),
  annual_premium    numeric(12,0) NOT NULL CHECK (annual_premium >= 0),  -- この内容で1年契約した場合の額
  created_by_txn    bigint NOT NULL REFERENCES policy_transaction,
  -- 同じ契約の「同じ時点」について、「同じ時期に」二通りの内容を信じていることはない
  CONSTRAINT policy_version_no_overlap
    EXCLUDE USING gist (policy_id WITH =, valid_period WITH &&, recorded_period WITH &&)
);
-- GiST の policy_id は bigint 同士の比較でしか使われない。整数リテラル(int)で引く場合に備える
CREATE INDEX policy_version_policy_id_idx ON policy_version (policy_id);

-- ② 保険料 -----------------------------------------------------------
-- 計上月。行は先に用意しておき、締めるときに closed_at を入れる。
-- 計上する側はこの行を FOR SHARE で押さえるので、締めと計上がすれ違わない
CREATE TABLE closing_period (
  booking_month date PRIMARY KEY CHECK (extract(day FROM booking_month) = 1),
  closed_at     timestamptz
);

CREATE TABLE premium_entry (
  entry_id      bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  txn_id        bigint NOT NULL REFERENCES policy_transaction,
  entry_type    text NOT NULL CHECK (entry_type IN ('INITIAL','ADDITIONAL','RETURN')),
  amount        numeric(12,0) NOT NULL,
  booking_month date NOT NULL REFERENCES closing_period,
  CHECK ((entry_type = 'RETURN' AND amount < 0) OR (entry_type <> 'RETURN' AND amount > 0))
);

CREATE TABLE premium_receipt (
  receipt_id  bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  request_id  text NOT NULL UNIQUE,   -- 収納機関が付けた番号。入金の通知を再送されても二重に計上しない
  policy_id   bigint NOT NULL REFERENCES policy,
  received_at timestamptz NOT NULL,
  amount      numeric(12,0) NOT NULL CHECK (amount > 0)
);

-- ③ 事故・保険金 -----------------------------------------------------
CREATE TABLE accident (
  accident_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  accident_no text NOT NULL UNIQUE,
  policy_id   bigint NOT NULL REFERENCES policy,
  occurred_at timestamptz NOT NULL,
  reported_at timestamptz NOT NULL,
  CHECK (reported_at >= occurred_at)
);
CREATE INDEX ON accident (policy_id, occurred_at);

-- 等級への影響の判定。最新の行が有効で、行がなければ未決
CREATE TABLE grade_decision (
  decision_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  accident_id bigint NOT NULL REFERENCES accident,
  effect      text NOT NULL CHECK (effect IN ('DOWN3','DOWN1','NO_COUNT')),
  decided_at  timestamptz NOT NULL,
  decided_by  text NOT NULL
);
CREATE INDEX ON grade_decision (accident_id, decision_id DESC);

CREATE TABLE claim (
  claim_id      bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  accident_id   bigint NOT NULL REFERENCES accident,
  coverage_code text NOT NULL CHECK (coverage_code IN ('BODILY','PROPERTY','PERSONAL','VEHICLE')),
  claimant_id   bigint NOT NULL REFERENCES party,
  docs_completed_at timestamptz,       -- 請求完了日。支払期限の起算点
  due_date      date,
  revision      bigint NOT NULL DEFAULT 0,   -- 支払を直列化する(policy.revision と同じ役割)
  UNIQUE (accident_id, coverage_code, claimant_id)
);

-- 査定。どの版を、いつ時点の記録で見て判断したかを固定する
CREATE TABLE assessment (
  assessment_id      bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  claim_id           bigint NOT NULL REFERENCES claim,
  applied_version_id bigint REFERENCES policy_version,
  known_at           timestamptz NOT NULL,
  decision           text NOT NULL CHECK (decision IN ('PAY','DENY')),
  amount             numeric(12,0) NOT NULL CHECK (amount >= 0),  -- 請求に対する総額。再査定でも差額ではない
  assessed_by        text NOT NULL,
  approved_by        text NOT NULL,
  CHECK (assessed_by <> approved_by),
  CHECK (decision = 'DENY' OR applied_version_id IS NOT NULL),
  CHECK ((decision = 'DENY') = (amount = 0))
);

CREATE TABLE reserve_movement (
  movement_id   bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  claim_id      bigint NOT NULL REFERENCES claim,
  delta         numeric(12,0) NOT NULL CHECK (delta <> 0),
  reason        text NOT NULL CHECK (reason IN ('OPEN','REVISE','PAID','CLOSE')),
  moved_at      timestamptz NOT NULL,
  booking_month date NOT NULL REFERENCES closing_period
);

CREATE TABLE claim_payment (
  payment_id    bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  assessment_id bigint NOT NULL REFERENCES assessment,
  request_id    text NOT NULL UNIQUE,  -- 支払依頼の番号。再送しても二重に支払わない
  amount        numeric(12,0) NOT NULL CHECK (amount <> 0),  -- 負=戻入
  paid_at       timestamptz NOT NULL,
  booking_month date NOT NULL REFERENCES closing_period
);

CREATE TABLE subrogation (
  subrogation_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  payment_id     bigint NOT NULL REFERENCES claim_payment,
  debtor_name    text NOT NULL,
  recovered      numeric(12,0) NOT NULL DEFAULT 0 CHECK (recovered >= 0)
);

-- ④ 書き換え防止 -----------------------------------------------------
CREATE FUNCTION reject_change() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION '% は追記のみ。訂正は新しい行で行う', TG_TABLE_NAME;
END $$;

CREATE FUNCTION reject_closed_month() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
  v_closed timestamptz;
BEGIN
  SELECT closed_at INTO v_closed FROM closing_period WHERE booking_month = NEW.booking_month FOR SHARE;
  IF v_closed IS NOT NULL THEN
    RAISE EXCEPTION '計上月 % は締め済み', to_char(NEW.booking_month, 'YYYY-MM');
  END IF;
  RETURN NULL;
END $$;

-- 締めは READ COMMITTED で行う。REPEATABLE READ では、締める直前に確定した計上が
-- 締めの集計から見えないことがある
CREATE FUNCTION check_closing() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF current_setting('transaction_isolation') = 'repeatable read' THEN
    RAISE EXCEPTION '月次締めは REPEATABLE READ では実行できない';
  END IF;
  IF OLD.closed_at IS NOT NULL THEN
    RAISE EXCEPTION '計上月 % は既に締め済み', to_char(OLD.booking_month, 'YYYY-MM');
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER check_closing BEFORE UPDATE ON closing_period FOR EACH ROW EXECUTE FUNCTION check_closing();

-- 支払の合計は、最新の査定額を超えず、負にもならない
CREATE FUNCTION check_payment_total() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
  v_claim bigint;
  v_limit numeric;
  v_paid  numeric;
BEGIN
  SELECT claim_id INTO STRICT v_claim FROM assessment WHERE assessment_id = NEW.assessment_id;
  UPDATE claim SET revision = revision + 1 WHERE claim_id = v_claim;
  SELECT amount INTO v_limit FROM assessment WHERE claim_id = v_claim ORDER BY assessment_id DESC LIMIT 1;
  SELECT sum(p.amount) INTO v_paid FROM claim_payment p JOIN assessment USING (assessment_id) WHERE claim_id = v_claim;
  IF v_paid < 0 OR (NEW.amount > 0 AND v_paid > v_limit) THEN
    RAISE EXCEPTION '支払の合計 % が査定額 % の範囲外', v_paid, v_limit;
  END IF;
  RETURN NULL;
END $$;

DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['policy_transaction','premium_entry','grade_decision','assessment','reserve_movement','claim_payment'] LOOP
    EXECUTE format('CREATE TRIGGER append_only BEFORE UPDATE OR DELETE ON %I FOR EACH ROW EXECUTE FUNCTION reject_change()', t);
    -- 行ごとのトリガーは TRUNCATE では動かない。表を空にする操作は別に止める
    EXECUTE format('CREATE TRIGGER no_truncate BEFORE TRUNCATE ON %I FOR EACH STATEMENT EXECUTE FUNCTION reject_change()', t);
  END LOOP;
  FOREACH t IN ARRAY ARRAY['premium_entry','reserve_movement','claim_payment'] LOOP
    -- AFTER にするのは、ON CONFLICT DO NOTHING で捨てられる再送に反応させないため
    EXECUTE format('CREATE TRIGGER closed_month AFTER INSERT ON %I FOR EACH ROW EXECUTE FUNCTION reject_closed_month()', t);
  END LOOP;
END $$;
CREATE TRIGGER payment_total AFTER INSERT ON claim_payment FOR EACH ROW EXECUTE FUNCTION check_payment_total();

-- 版に許す更新は「記録期間を一度だけ閉じる」ことだけ
CREATE FUNCTION only_close_version() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF TG_OP = 'UPDATE'
     AND upper_inf(OLD.recorded_period) AND NOT upper_inf(NEW.recorded_period)
     AND lower(OLD.recorded_period) = lower(NEW.recorded_period)
     AND to_jsonb(OLD) - 'recorded_period' = to_jsonb(NEW) - 'recorded_period' THEN
    RETURN NEW;
  END IF;
  RAISE EXCEPTION 'policy_version は記録期間を閉じる以外の変更を許さない';
END $$;
CREATE TRIGGER only_close BEFORE UPDATE OR DELETE ON policy_version
  FOR EACH ROW EXECUTE FUNCTION only_close_version();
CREATE TRIGGER no_truncate BEFORE TRUNCATE ON policy_version FOR EACH STATEMENT EXECUTE FUNCTION reject_change();

-- ⑤ 保険料の計算 -----------------------------------------------------
CREATE FUNCTION calc_annual_premium(v policy_version) RETURNS numeric LANGUAGE plpgsql STABLE AS $$
DECLARE
  r numeric;
BEGIN
  SELECT round((t.base_amount + coalesce(v.vehicle_insured, 0) * t.vehicle_rate)
               * g.factor * a.factor * u.factor / pr.rounding_unit) * pr.rounding_unit
    INTO r
  FROM policy p
  JOIN premium_rule pr USING (rule_code)
  JOIN tariff t USING (tariff_id)
  JOIN tariff_factor g ON g.tariff_id = t.tariff_id AND g.key = v.grade::text
       AND g.item = CASE WHEN v.accident_term > 0 THEN 'GRADE_ACC' ELSE 'GRADE' END  -- 事故有 / 無事故の係数
  JOIN tariff_factor a ON a.tariff_id = t.tariff_id AND a.item = 'AGE'   AND a.key = v.driver_age_cond::text
  JOIN tariff_factor u ON u.tariff_id = t.tariff_id AND u.item = 'USAGE' AND u.key = v.usage_type
  WHERE p.policy_id = v.policy_id;
  IF r IS NULL THEN
    RAISE EXCEPTION '料率表に該当がない: 等級=% 適用期間=% 年齢条件=% 使用目的=%', v.grade, v.accident_term, v.driver_age_cond, v.usage_type;
  END IF;
  RETURN r;
END $$;

-- p_at の時点で、まだ経過していない割合(始期=1、満期=0)。日付は日本時間で数える
CREATE FUNCTION unexpired_ratio(p_method text, p_period tstzrange, p_at timestamptz)
RETURNS numeric LANGUAGE plpgsql STABLE AS $$
DECLARE
  d0 date := (lower(p_period) AT TIME ZONE 'Asia/Tokyo')::date;
  d1 date := (upper(p_period) AT TIME ZONE 'Asia/Tokyo')::date;
  d  date := (p_at            AT TIME ZONE 'Asia/Tokyo')::date;
  m  int;
BEGIN
  IF p_method = 'DAILY' THEN
    RETURN (d1 - d)::numeric / (d1 - d0);
  END IF;
  -- 1か月に満たない端数は1か月とみなす
  SELECT min(n) INTO STRICT m FROM generate_series(0, 12) n WHERE (d0 + make_interval(months => n))::date >= d;
  IF p_method = 'MONTHLY' THEN
    RETURN 1 - m / 12.0;
  END IF;
  RETURN 1 - (SELECT min(rate) FROM short_rate WHERE max_days >= d - d0 OR max_months >= m);
END $$;

-- 現在の記録に照らして、この契約で受け取るべき保険料の総額。
-- 版ごとに 年間保険料 ×(始まりの未経過割合 − 終わりの未経過割合)を足す。
-- 満期より前に終わる版は解約なので、終わりの割合だけ解約の規則で求める
-- 先に6桁で丸めるのは、1/12 が割り切れず、ちょうど半分の額がわずかにずれて、四捨五入の向きが変わるのを防ぐため
CREATE FUNCTION premium_due(p_policy_id bigint) RETURNS numeric LANGUAGE sql STABLE AS $$
  SELECT coalesce(round(round(sum(s.annual_premium * (s.u_from - s.u_to)), 6) / max(s.rounding_unit)) * max(s.rounding_unit), 0)
  FROM (
    SELECT v.annual_premium, r.rounding_unit,
           unexpired_ratio(r.change_method, p.insurance_period, lower(v.valid_period)) AS u_from,
           unexpired_ratio(
             CASE WHEN upper(v.valid_period) = upper(p.insurance_period)
                    OR lead(lower(v.valid_period)) OVER w = upper(v.valid_period)
                  THEN r.change_method ELSE r.cancel_method END,
             p.insurance_period, upper(v.valid_period)) AS u_to
    FROM policy p
    JOIN premium_rule r USING (rule_code)
    JOIN policy_version v ON v.policy_id = p.policy_id AND upper_inf(v.recorded_period)
    WHERE p.policy_id = p_policy_id
    WINDOW w AS (ORDER BY v.valid_period)
  ) s
$$;

-- 受け取るべき総額と、計上済みの合計との差だけを計上する
CREATE FUNCTION settle_premium(p_txn_id bigint) RETURNS numeric LANGUAGE plpgsql AS $$
DECLARE
  t      policy_transaction;
  v_diff numeric;
  v_month date;
  v_closed timestamptz;
BEGIN
  SELECT * INTO STRICT t FROM policy_transaction WHERE txn_id = p_txn_id;
  v_diff := premium_due(t.policy_id)
          - (SELECT coalesce(sum(e.amount), 0) FROM premium_entry e JOIN policy_transaction x USING (txn_id)
             WHERE x.policy_id = t.policy_id);
  IF v_diff = 0 THEN RETURN 0; END IF;

  -- 記録した月に計上する。締め済みなら、次の開いている月へ送る
  v_month := date_trunc('month', t.recorded_at AT TIME ZONE 'Asia/Tokyo')::date;
  LOOP
    SELECT closed_at INTO v_closed FROM closing_period WHERE booking_month = v_month FOR SHARE;
    IF NOT FOUND THEN RAISE EXCEPTION '計上月 % が用意されていない', to_char(v_month, 'YYYY-MM'); END IF;
    EXIT WHEN v_closed IS NULL;
    v_month := (v_month + interval '1 month')::date;
  END LOOP;

  INSERT INTO premium_entry (txn_id, entry_type, amount, booking_month)
  VALUES (p_txn_id, CASE WHEN t.txn_type = 'NEW' THEN 'INITIAL' WHEN v_diff > 0 THEN 'ADDITIONAL' ELSE 'RETURN' END,
          v_diff, v_month);
  RETURN v_diff;
END $$;

-- ⑥ 等級 -------------------------------------------------------------
-- 翌年の等級と事故有係数適用期間
CREATE FUNCTION next_grade(p_grade int, p_term int, p_down3 int, p_down1 int,
                           OUT grade int, OUT accident_term int) LANGUAGE sql IMMUTABLE AS $$
  SELECT least(20, greatest(1, CASE WHEN p_down3 + p_down1 = 0 THEN p_grade + 1
                                    ELSE p_grade - 3 * p_down3 - p_down1 END)),
         least(6, greatest(p_term - 1, 0) + 3 * p_down3 + p_down1)
$$;

-- 前契約の現在の等級と、判定済みの事故から、次の契約の等級を求める。未決の事故は数えない
CREATE FUNCTION renewal_grade(p_policy_id bigint, OUT grade int, OUT accident_term int) LANGUAGE sql STABLE AS $$
  SELECT n.grade, n.accident_term
  FROM (SELECT v.grade, v.accident_term FROM policy_version v
        WHERE v.policy_id = p_policy_id AND upper_inf(v.recorded_period) LIMIT 1) cur,
       (SELECT count(*) FILTER (WHERE d.effect = 'DOWN3')::int AS d3, count(*) FILTER (WHERE d.effect = 'DOWN1')::int AS d1
        FROM accident a
        CROSS JOIN LATERAL (SELECT g.effect FROM grade_decision g WHERE g.accident_id = a.accident_id
                            ORDER BY g.decision_id DESC LIMIT 1) d
        WHERE a.policy_id = p_policy_id) acc,
       LATERAL next_grade(cur.grade, cur.accident_term, acc.d3, acc.d1) n
$$;

-- 計上月を締め、締めた時点の集計を返す。計上中の処理は、この行の FOR SHARE が外れるまで待つ。
-- REPEATABLE READ では待った後も古い記録を見るので、待った相手の計上を集計から漏らす
CREATE FUNCTION close_month(p_month date, p_closed_at timestamptz DEFAULT NULL,
                            OUT premium numeric, OUT reserve numeric, OUT paid numeric) LANGUAGE plpgsql AS $$
BEGIN
  IF current_setting('transaction_isolation') = 'repeatable read' THEN
    RAISE EXCEPTION '月次締めは READ COMMITTED か SERIALIZABLE で行う';
  END IF;
  UPDATE closing_period SET closed_at = coalesce(p_closed_at, clock_timestamp())
   WHERE booking_month = p_month AND closed_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION '計上月 % は締め済みか、用意されていない', to_char(p_month, 'YYYY-MM');
  END IF;
  SELECT coalesce(sum(e.amount), 0) INTO premium FROM premium_entry e WHERE e.booking_month = p_month;
  SELECT coalesce(sum(m.delta), 0) INTO reserve FROM reserve_movement m WHERE m.booking_month = p_month;
  SELECT coalesce(sum(c.amount), 0) INTO paid FROM claim_payment c WHERE c.booking_month = p_month;
END $$;

-- ⑦ 契約処理 ---------------------------------------------------------
-- 新規契約と更改。1年契約・年払のみを扱う。前契約があれば、等級を NULL で渡すと前契約から求める
CREATE FUNCTION issue_policy(
  p_policy_no text, p_holder_id bigint, p_agency_id bigint, p_start timestamptz,
  p_grade int, p_accident_term int, p_rule_code text, p_tariff_id int, p_attributes jsonb,
  p_entered_by text, p_approved_by text DEFAULT NULL, p_previous_policy_id bigint DEFAULT NULL,
  p_recorded_at timestamptz DEFAULT clock_timestamp()
) RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE
  v_policy bigint;
  v_txn    bigint;
  v        policy_version;
  v_period tstzrange := tstzrange(p_start, ((p_start AT TIME ZONE 'Asia/Tokyo') + interval '1 year') AT TIME ZONE 'Asia/Tokyo');
BEGIN
  IF p_start < p_recorded_at AND p_approved_by IS NULL THEN
    RAISE EXCEPTION '遡及する処理には承認者が必要';
  END IF;
  IF p_previous_policy_id IS NOT NULL THEN
    -- 前契約の等級の判定とすれ違わないようにする
    UPDATE policy SET revision = revision + 1 WHERE policy_id = p_previous_policy_id;
    SELECT coalesce(p_grade, g.grade), coalesce(p_accident_term, g.accident_term)
      INTO p_grade, p_accident_term FROM renewal_grade(p_previous_policy_id) g;
  END IF;
  INSERT INTO policy (policy_no, holder_id, agency_id, insurance_period, previous_policy_id, rule_code, tariff_id)
  VALUES (p_policy_no, p_holder_id, p_agency_id, v_period, p_previous_policy_id, p_rule_code, p_tariff_id)
  RETURNING policy_id INTO v_policy;
  INSERT INTO policy_transaction (policy_id, txn_type, effective_at, recorded_at, reason, entered_by, approved_by)
  VALUES (v_policy, 'NEW', p_start, p_recorded_at, '新規契約', p_entered_by, p_approved_by)
  RETURNING txn_id INTO v_txn;

  v := jsonb_populate_record(NULL::policy_version, p_attributes);
  v.policy_id := v_policy;
  v.grade := p_grade;
  v.accident_term := p_accident_term;
  INSERT INTO policy_version (policy_id, valid_period, recorded_period, registration_no, driver_age_cond, usage_type,
                              vehicle_insured, vehicle_deductible, grade, accident_term, annual_premium, created_by_txn)
  VALUES (v_policy, v_period, tstzrange(p_recorded_at, NULL), v.registration_no, v.driver_age_cond, v.usage_type,
          v.vehicle_insured, coalesce(v.vehicle_deductible, 0), v.grade, v.accident_term, calc_annual_premium(v), v_txn);
  PERFORM settle_premium(v_txn);
  RETURN v_policy;
END $$;

-- 本番では p_recorded_at を渡さない(入力者に記録時刻を決めさせない)。
-- 引数にしてあるのは scenario.sql で日付を再現するため。
CREATE FUNCTION endorse_policy(
  p_policy_id bigint, p_type text, p_effective_at timestamptz, p_changes jsonb,
  p_reason text, p_entered_by text, p_approved_by text DEFAULT NULL,
  p_effective_to timestamptz DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE
  v_period tstzrange;
  v_target tstzrange;
  v_txn    bigint;
  v_old    policy_version;
  v_new    policy_version;
  v_part   tstzrange;
BEGIN
  -- 同じ契約への処理を直列化する。FOR UPDATE では足りない(policy.revision の説明を参照)
  UPDATE policy SET revision = revision + 1 WHERE policy_id = p_policy_id
  RETURNING insurance_period INTO STRICT v_period;
  -- 記録時刻はロックを取った後に決める。待つ前に決めると、並行処理で前後が逆転しうる
  p_recorded_at := coalesce(p_recorded_at, clock_timestamp());

  IF p_type NOT IN ('ENDORSE','CORRECT','CANCEL','REGRADE') THEN
    RAISE EXCEPTION '処理種別が不正: %', p_type;
  END IF;
  IF p_type = 'CANCEL' AND p_effective_to IS NOT NULL THEN
    RAISE EXCEPTION '解約に終わりは指定できない';
  END IF;
  -- 等級は契約の全期間に一つなので、保険期間の途中からは変えられない
  IF p_type = 'REGRADE' AND (p_effective_at <> lower(v_period) OR p_effective_to IS NOT NULL) THEN
    RAISE EXCEPTION '等級の訂正は保険期間の全体に対して行う';
  END IF;
  IF p_changes - (CASE WHEN p_type = 'REGRADE' THEN ARRAY['grade','accident_term']
       ELSE ARRAY['registration_no','driver_age_cond','usage_type','vehicle_insured','vehicle_deductible'] END) <> '{}' THEN
    RAISE EXCEPTION '変更できない項目を含む: %', p_changes;
  END IF;
  IF NOT v_period @> p_effective_at THEN
    RAISE EXCEPTION '効力発生日時が保険期間外';
  END IF;
  -- 遡及する処理は承認者を必須にする
  IF p_effective_at < p_recorded_at AND p_approved_by IS NULL THEN
    RAISE EXCEPTION '遡及する処理には承認者が必要';
  END IF;

  v_target := tstzrange(p_effective_at, coalesce(p_effective_to, upper(v_period)));

  INSERT INTO policy_transaction (policy_id, txn_type, effective_at, recorded_at, reason, entered_by, approved_by)
  VALUES (p_policy_id, p_type, p_effective_at, p_recorded_at, p_reason, p_entered_by, p_approved_by)
  RETURNING txn_id INTO v_txn;

  FOR v_old IN
    SELECT * FROM policy_version
    WHERE policy_id = p_policy_id AND upper_inf(recorded_period) AND valid_period && v_target
    ORDER BY lower(valid_period)
  LOOP
    UPDATE policy_version
       SET recorded_period = tstzrange(lower(recorded_period), p_recorded_at)
     WHERE version_id = v_old.version_id;

    -- 対象期間の外側は、内容を変えずに記録し直す
    FOR v_part IN
      SELECT r FROM unnest(tstzmultirange(v_old.valid_period) - tstzmultirange(v_target)) AS r
    LOOP
      INSERT INTO policy_version (policy_id, valid_period, recorded_period, registration_no, driver_age_cond,
                                  usage_type, vehicle_insured, vehicle_deductible, grade, accident_term, annual_premium, created_by_txn)
      VALUES (p_policy_id, v_part, tstzrange(p_recorded_at, NULL), v_old.registration_no, v_old.driver_age_cond,
              v_old.usage_type, v_old.vehicle_insured, v_old.vehicle_deductible, v_old.grade,
              v_old.accident_term, v_old.annual_premium, v_txn);
    END LOOP;

    -- 対象期間の内側は、変更項目だけを上書きする(既にある後続の異動を消さない)。
    -- 年間保険料は版ごとに計算し直す。同じ変更でも、版によって増減額が違うため
    IF p_type <> 'CANCEL' THEN
      v_new := jsonb_populate_record(v_old, p_changes);
      INSERT INTO policy_version (policy_id, valid_period, recorded_period, registration_no, driver_age_cond,
                                  usage_type, vehicle_insured, vehicle_deductible, grade, accident_term, annual_premium, created_by_txn)
      VALUES (p_policy_id, v_old.valid_period * v_target, tstzrange(p_recorded_at, NULL), v_new.registration_no,
              v_new.driver_age_cond, v_new.usage_type, v_new.vehicle_insured, v_new.vehicle_deductible, v_new.grade,
              v_new.accident_term, calc_annual_premium(v_new), v_txn);
    END IF;
  END LOOP;

  IF NOT FOUND THEN
    RAISE EXCEPTION '対象期間に有効な版がない';
  END IF;
  PERFORM settle_premium(v_txn);
  RETURN v_txn;
END $$;

-- 事故日 p_valid_at の契約内容を、p_known_at 時点の記録で見る
CREATE FUNCTION policy_as_of(p_policy_id bigint, p_valid_at timestamptz, p_known_at timestamptz)
RETURNS SETOF policy_version LANGUAGE sql STABLE AS $$
  SELECT * FROM policy_version
  WHERE policy_id = p_policy_id AND valid_period @> p_valid_at AND recorded_period @> p_known_at
$$;

-- 事故の等級への影響を判定し、既に始まっている後続の契約まで等級と保険料を訂正する。
-- 戻り値は訂正した契約の数。古い契約から順にロックするので、判定どうしはデッドロックしない
CREATE FUNCTION decide_grade_effect(
  p_accident_id bigint, p_effect text, p_decided_by text, p_approved_by text, p_recorded_at timestamptz DEFAULT NULL
) RETURNS int LANGUAGE plpgsql AS $$
DECLARE
  v_cur   bigint;
  v_next  bigint;
  v_no    text;
  v_start timestamptz;
  v_want  record;
  v_have  record;
  v_count int := 0;
BEGIN
  SELECT policy_id, accident_no INTO STRICT v_cur, v_no FROM accident WHERE accident_id = p_accident_id;
  UPDATE policy SET revision = revision + 1 WHERE policy_id = v_cur;
  INSERT INTO grade_decision (accident_id, effect, decided_at, decided_by)
  VALUES (p_accident_id, p_effect, coalesce(p_recorded_at, clock_timestamp()), p_decided_by);

  LOOP
    SELECT policy_id, lower(insurance_period) INTO v_next, v_start FROM policy WHERE previous_policy_id = v_cur;
    EXIT WHEN NOT FOUND;
    SELECT * INTO v_want FROM renewal_grade(v_cur);
    -- 始期から取り消された契約には等級がない。その先は自動で決めず grade_to_confirm に残す
    EXIT WHEN v_want.grade IS NULL;
    SELECT grade, accident_term INTO v_have FROM policy_version
     WHERE policy_id = v_next AND upper_inf(recorded_period) LIMIT 1;
    -- 変わらなければ、その先の契約も変わらない
    EXIT WHEN NOT FOUND OR (v_want.grade, v_want.accident_term) = (v_have.grade, v_have.accident_term);
    PERFORM endorse_policy(v_next, 'REGRADE', v_start,
      jsonb_build_object('grade', v_want.grade, 'accident_term', v_want.accident_term),
      '等級訂正 ' || v_no, p_decided_by, p_approved_by, p_recorded_at => p_recorded_at);
    v_count := v_count + 1;
    v_cur := v_next;
  END LOOP;
  RETURN v_count;
END $$;

-- ⑧ 点検用ビュー -----------------------------------------------------
-- 事故の後に記録され、効力が事故以前へ遡る処理(正当な遡及もアフロスもここに並ぶ)。
-- 等級訂正は補償内容を変えられないので除く
CREATE VIEW after_loss_review AS
SELECT a.accident_no, a.occurred_at, a.reported_at, t.txn_id, t.txn_type,
       t.effective_at, t.recorded_at, t.reason, t.entered_by, t.approved_by
FROM accident a
JOIN policy_transaction t USING (policy_id)
WHERE t.recorded_at > a.occurred_at AND t.effective_at <= a.occurred_at AND t.txn_type <> 'REGRADE';

-- 最新の記録では、査定時と契約内容が変わっている支払
CREATE VIEW assessment_to_recheck AS
SELECT s.assessment_id, s.claim_id, s.known_at, s.applied_version_id, cur.version_id AS current_version_id
FROM assessment s
JOIN claim c USING (claim_id)
JOIN accident a USING (accident_id)
LEFT JOIN policy_version old ON old.version_id = s.applied_version_id
LEFT JOIN policy_version cur ON cur.policy_id = a.policy_id
      AND cur.valid_period @> a.occurred_at AND upper_inf(cur.recorded_period)
WHERE (to_jsonb(old) - ARRAY['version_id','valid_period','recorded_period','grade','accident_term','annual_premium','created_by_txn'])
      IS DISTINCT FROM
      (to_jsonb(cur) - ARRAY['version_id','valid_period','recorded_period','grade','accident_term','annual_premium','created_by_txn']);

CREATE VIEW outstanding_reserve AS
SELECT claim_id, sum(delta) AS balance FROM reserve_movement GROUP BY claim_id;

-- 計上済みの保険料が、契約内容から計算した額と食い違う契約(常に0件のはず)
CREATE VIEW premium_mismatch AS
SELECT * FROM (
  SELECT p.policy_id, premium_due(p.policy_id) AS due,
         coalesce((SELECT sum(e.amount) FROM premium_entry e JOIN policy_transaction t USING (txn_id)
                   WHERE t.policy_id = p.policy_id), 0) AS booked
  FROM policy p) q
WHERE due <> booked;

-- 等級が確定していない、または前契約から求めた等級と違う契約
CREATE VIEW grade_to_confirm AS
SELECT p.policy_id, p.policy_no, v.grade, v.accident_term, g.grade AS expected_grade, g.accident_term AS expected_term,
       (SELECT count(*) FROM accident a WHERE a.policy_id = p.previous_policy_id
          AND NOT EXISTS (SELECT 1 FROM grade_decision d WHERE d.accident_id = a.accident_id)) AS undecided
FROM policy p
JOIN LATERAL (SELECT grade, accident_term FROM policy_version
              WHERE policy_id = p.policy_id AND upper_inf(recorded_period) LIMIT 1) v ON true
CROSS JOIN LATERAL renewal_grade(p.previous_policy_id) g
WHERE p.previous_policy_id IS NOT NULL AND ((v.grade, v.accident_term) IS DISTINCT FROM (g.grade, g.accident_term)
   OR EXISTS (SELECT 1 FROM accident a WHERE a.policy_id = p.previous_policy_id
              AND NOT EXISTS (SELECT 1 FROM grade_decision d WHERE d.accident_id = a.accident_id)));
