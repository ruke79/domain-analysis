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
  item      text NOT NULL CHECK (item IN ('GRADE','AGE','USAGE')),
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
  grade              int NOT NULL CHECK (grade BETWEEN 1 AND 20),
  accident_term      int NOT NULL CHECK (accident_term BETWEEN 0 AND 6),
  rule_code          text NOT NULL REFERENCES premium_rule,
  tariff_id          int  NOT NULL REFERENCES tariff,
  CHECK (NOT isempty(insurance_period) AND lower_inc(insurance_period) AND NOT upper_inc(insurance_period)
         AND NOT lower_inf(insurance_period) AND NOT upper_inf(insurance_period))
);

-- 契約に対する処理1件(新規・異動・訂正・解約)。版を作るのは必ずこの行
CREATE TABLE policy_transaction (
  txn_id       bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  policy_id    bigint NOT NULL REFERENCES policy,
  txn_type     text NOT NULL CHECK (txn_type IN ('NEW','ENDORSE','CORRECT','CANCEL')),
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
  annual_premium    numeric(12,0) NOT NULL CHECK (annual_premium >= 0),  -- この内容で1年契約した場合の額
  created_by_txn    bigint NOT NULL REFERENCES policy_transaction,
  -- 同じ契約の「同じ時点」について、「同じ時期に」二通りの内容を信じていることはない
  CONSTRAINT policy_version_no_overlap
    EXCLUDE USING gist (policy_id WITH =, valid_period WITH &&, recorded_period WITH &&)
);
-- GiST の policy_id は bigint 同士の比較でしか使われない。整数リテラル(int)で引く場合に備える
CREATE INDEX policy_version_policy_id_idx ON policy_version (policy_id);

-- ② 保険料 -----------------------------------------------------------
CREATE TABLE closing_period (
  booking_month date PRIMARY KEY CHECK (extract(day FROM booking_month) = 1),
  closed_at     timestamptz NOT NULL
);

CREATE TABLE premium_entry (
  entry_id      bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  txn_id        bigint NOT NULL REFERENCES policy_transaction,
  entry_type    text NOT NULL CHECK (entry_type IN ('INITIAL','ADDITIONAL','RETURN')),
  amount        numeric(12,0) NOT NULL,
  booking_month date NOT NULL,
  CHECK ((entry_type = 'RETURN' AND amount < 0) OR (entry_type <> 'RETURN' AND amount > 0))
);

CREATE TABLE premium_receipt (
  receipt_id  bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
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
  grade_effect text NOT NULL DEFAULT 'UNDECIDED'
    CHECK (grade_effect IN ('UNDECIDED','DOWN3','DOWN1','NO_COUNT')),
  CHECK (reported_at >= occurred_at)
);
CREATE INDEX ON accident (policy_id, occurred_at);

CREATE TABLE claim (
  claim_id      bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  accident_id   bigint NOT NULL REFERENCES accident,
  coverage_code text NOT NULL CHECK (coverage_code IN ('BODILY','PROPERTY','PERSONAL','VEHICLE')),
  claimant_id   bigint NOT NULL REFERENCES party,
  docs_completed_at timestamptz,       -- 請求完了日。支払期限の起算点
  due_date      date,
  UNIQUE (accident_id, coverage_code, claimant_id)
);

-- 査定。どの版を、いつ時点の記録で見て判断したかを固定する
CREATE TABLE assessment (
  assessment_id      bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  claim_id           bigint NOT NULL REFERENCES claim,
  applied_version_id bigint REFERENCES policy_version,
  known_at           timestamptz NOT NULL,
  decision           text NOT NULL CHECK (decision IN ('PAY','DENY')),
  amount             numeric(12,0) NOT NULL CHECK (amount >= 0),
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
  booking_month date NOT NULL
);

CREATE TABLE claim_payment (
  payment_id    bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  assessment_id bigint NOT NULL REFERENCES assessment,
  amount        numeric(12,0) NOT NULL CHECK (amount <> 0),  -- 負=戻入
  paid_at       timestamptz NOT NULL,
  booking_month date NOT NULL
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
BEGIN
  IF EXISTS (SELECT 1 FROM closing_period WHERE booking_month = NEW.booking_month) THEN
    RAISE EXCEPTION '計上月 % は締め済み', to_char(NEW.booking_month, 'YYYY-MM');
  END IF;
  RETURN NEW;
END $$;

DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['policy_transaction','premium_entry','assessment','reserve_movement','claim_payment'] LOOP
    EXECUTE format('CREATE TRIGGER append_only BEFORE UPDATE OR DELETE ON %I FOR EACH ROW EXECUTE FUNCTION reject_change()', t);
  END LOOP;
  FOREACH t IN ARRAY ARRAY['premium_entry','reserve_movement','claim_payment'] LOOP
    EXECUTE format('CREATE TRIGGER closed_month BEFORE INSERT ON %I FOR EACH ROW EXECUTE FUNCTION reject_closed_month()', t);
  END LOOP;
END $$;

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
  JOIN tariff_factor g ON g.tariff_id = t.tariff_id AND g.item = 'GRADE' AND g.key = p.grade::text
  JOIN tariff_factor a ON a.tariff_id = t.tariff_id AND a.item = 'AGE'   AND a.key = v.driver_age_cond::text
  JOIN tariff_factor u ON u.tariff_id = t.tariff_id AND u.item = 'USAGE' AND u.key = v.usage_type
  WHERE p.policy_id = v.policy_id;
  IF r IS NULL THEN
    RAISE EXCEPTION '料率表に該当がない: 年齢条件=% 使用目的=%', v.driver_age_cond, v.usage_type;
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
CREATE FUNCTION premium_due(p_policy_id bigint) RETURNS numeric LANGUAGE sql STABLE AS $$
  SELECT coalesce(round(sum(s.annual_premium * (s.u_from - s.u_to)) / max(s.rounding_unit)) * max(s.rounding_unit), 0)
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
BEGIN
  SELECT * INTO STRICT t FROM policy_transaction WHERE txn_id = p_txn_id;
  v_diff := premium_due(t.policy_id)
          - (SELECT coalesce(sum(e.amount), 0) FROM premium_entry e JOIN policy_transaction x USING (txn_id)
             WHERE x.policy_id = t.policy_id);
  IF v_diff = 0 THEN RETURN 0; END IF;

  -- 記録した月に計上する。締め済みなら、次の開いている月へ送る
  v_month := date_trunc('month', t.recorded_at AT TIME ZONE 'Asia/Tokyo')::date;
  WHILE EXISTS (SELECT 1 FROM closing_period WHERE booking_month = v_month) LOOP
    v_month := (v_month + interval '1 month')::date;
  END LOOP;

  INSERT INTO premium_entry (txn_id, entry_type, amount, booking_month)
  VALUES (p_txn_id, CASE WHEN t.txn_type = 'NEW' THEN 'INITIAL' WHEN v_diff > 0 THEN 'ADDITIONAL' ELSE 'RETURN' END,
          v_diff, v_month);
  RETURN v_diff;
END $$;

-- ⑥ 契約処理 ---------------------------------------------------------
-- 新規契約。1年契約・年払のみを扱う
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
  INSERT INTO policy (policy_no, holder_id, agency_id, insurance_period, previous_policy_id, grade, accident_term, rule_code, tariff_id)
  VALUES (p_policy_no, p_holder_id, p_agency_id, v_period, p_previous_policy_id, p_grade, p_accident_term, p_rule_code, p_tariff_id)
  RETURNING policy_id INTO v_policy;
  INSERT INTO policy_transaction (policy_id, txn_type, effective_at, recorded_at, reason, entered_by, approved_by)
  VALUES (v_policy, 'NEW', p_start, p_recorded_at, '新規契約', p_entered_by, p_approved_by)
  RETURNING txn_id INTO v_txn;

  v := jsonb_populate_record(NULL::policy_version, p_attributes);
  v.policy_id := v_policy;
  INSERT INTO policy_version (policy_id, valid_period, recorded_period, registration_no, driver_age_cond, usage_type,
                              vehicle_insured, vehicle_deductible, annual_premium, created_by_txn)
  VALUES (v_policy, v_period, tstzrange(p_recorded_at, NULL), v.registration_no, v.driver_age_cond, v.usage_type,
          v.vehicle_insured, coalesce(v.vehicle_deductible, 0), calc_annual_premium(v), v_txn);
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
  -- 同じ契約への処理を直列化する
  SELECT insurance_period INTO STRICT v_period FROM policy WHERE policy_id = p_policy_id FOR UPDATE;
  -- 記録時刻はロックを取った後に決める。待つ前に決めると、並行処理で前後が逆転しうる
  p_recorded_at := coalesce(p_recorded_at, clock_timestamp());

  IF p_type NOT IN ('ENDORSE','CORRECT','CANCEL') THEN
    RAISE EXCEPTION '処理種別が不正: %', p_type;
  END IF;
  IF p_type = 'CANCEL' AND p_effective_to IS NOT NULL THEN
    RAISE EXCEPTION '解約に終わりは指定できない';
  END IF;
  IF p_changes - ARRAY['registration_no','driver_age_cond','usage_type','vehicle_insured','vehicle_deductible'] <> '{}' THEN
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
                                  usage_type, vehicle_insured, vehicle_deductible, annual_premium, created_by_txn)
      VALUES (p_policy_id, v_part, tstzrange(p_recorded_at, NULL), v_old.registration_no, v_old.driver_age_cond,
              v_old.usage_type, v_old.vehicle_insured, v_old.vehicle_deductible, v_old.annual_premium, v_txn);
    END LOOP;

    -- 対象期間の内側は、変更項目だけを上書きする(既にある後続の異動を消さない)。
    -- 年間保険料は版ごとに計算し直す。同じ変更でも、版によって増減額が違うため
    IF p_type <> 'CANCEL' THEN
      v_new := jsonb_populate_record(v_old, p_changes);
      INSERT INTO policy_version (policy_id, valid_period, recorded_period, registration_no, driver_age_cond,
                                  usage_type, vehicle_insured, vehicle_deductible, annual_premium, created_by_txn)
      VALUES (p_policy_id, v_old.valid_period * v_target, tstzrange(p_recorded_at, NULL), v_new.registration_no,
              v_new.driver_age_cond, v_new.usage_type, v_new.vehicle_insured, v_new.vehicle_deductible,
              calc_annual_premium(v_new), v_txn);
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

-- 翌年の等級と事故有係数適用期間
CREATE FUNCTION next_grade(p_grade int, p_term int, p_down3 int, p_down1 int,
                           OUT grade int, OUT accident_term int) LANGUAGE sql IMMUTABLE AS $$
  SELECT least(20, greatest(1, CASE WHEN p_down3 + p_down1 = 0 THEN p_grade + 1
                                    ELSE p_grade - 3 * p_down3 - p_down1 END)),
         least(6, greatest(p_term - 1, 0) + 3 * p_down3 + p_down1)
$$;

-- ⑦ 点検用ビュー -----------------------------------------------------
-- 事故の後に記録され、効力が事故以前へ遡る処理(正当な遡及もアフロスもここに並ぶ)
CREATE VIEW after_loss_review AS
SELECT a.accident_no, a.occurred_at, a.reported_at, t.txn_id, t.txn_type,
       t.effective_at, t.recorded_at, t.reason, t.entered_by, t.approved_by
FROM accident a
JOIN policy_transaction t USING (policy_id)
WHERE t.recorded_at > a.occurred_at AND t.effective_at <= a.occurred_at;

-- 最新の記録では、査定時と契約内容が変わっている支払
CREATE VIEW assessment_to_recheck AS
SELECT s.assessment_id, s.claim_id, s.known_at, s.applied_version_id, cur.version_id AS current_version_id
FROM assessment s
JOIN claim c USING (claim_id)
JOIN accident a USING (accident_id)
LEFT JOIN policy_version old ON old.version_id = s.applied_version_id
LEFT JOIN policy_version cur ON cur.policy_id = a.policy_id
      AND cur.valid_period @> a.occurred_at AND upper_inf(cur.recorded_period)
WHERE (to_jsonb(old) - ARRAY['version_id','valid_period','recorded_period','annual_premium','created_by_txn'])
      IS DISTINCT FROM
      (to_jsonb(cur) - ARRAY['version_id','valid_period','recorded_period','annual_premium','created_by_txn']);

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
