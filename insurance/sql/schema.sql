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

CREATE TABLE policy (
  policy_id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  policy_no          text NOT NULL UNIQUE,
  holder_id          bigint NOT NULL REFERENCES party,
  agency_id          bigint NOT NULL REFERENCES agency,
  insurance_period   tstzrange NOT NULL,
  previous_policy_id bigint UNIQUE REFERENCES policy,
  grade              int NOT NULL CHECK (grade BETWEEN 1 AND 20),
  accident_term      int NOT NULL CHECK (accident_term BETWEEN 0 AND 6),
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

-- ⑤ 契約処理 ---------------------------------------------------------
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
                                  usage_type, vehicle_insured, vehicle_deductible, created_by_txn)
      VALUES (p_policy_id, v_part, tstzrange(p_recorded_at, NULL), v_old.registration_no, v_old.driver_age_cond,
              v_old.usage_type, v_old.vehicle_insured, v_old.vehicle_deductible, v_txn);
    END LOOP;

    -- 対象期間の内側は、変更項目だけを上書きする(既にある後続の異動を消さない)
    IF p_type <> 'CANCEL' THEN
      v_new := jsonb_populate_record(v_old, p_changes);
      INSERT INTO policy_version (policy_id, valid_period, recorded_period, registration_no, driver_age_cond,
                                  usage_type, vehicle_insured, vehicle_deductible, created_by_txn)
      VALUES (p_policy_id, v_old.valid_period * v_target, tstzrange(p_recorded_at, NULL), v_new.registration_no,
              v_new.driver_age_cond, v_new.usage_type, v_new.vehicle_insured, v_new.vehicle_deductible, v_txn);
    END IF;
  END LOOP;

  IF NOT FOUND THEN
    RAISE EXCEPTION '対象期間に有効な版がない';
  END IF;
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

-- ⑥ 点検用ビュー -----------------------------------------------------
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
WHERE (to_jsonb(old) - ARRAY['version_id','valid_period','recorded_period','created_by_txn'])
      IS DISTINCT FROM
      (to_jsonb(cur) - ARRAY['version_id','valid_period','recorded_period','created_by_txn']);

CREATE VIEW outstanding_reserve AS
SELECT claim_id, sum(delta) AS balance FROM reserve_movement GROUP BY claim_id;
