-- 診療報酬請求(レセプト)  PostgreSQL 16
-- 使い方: createdb claim && psql -v ON_ERROR_STOP=1 -d claim -f schema.sql
CREATE EXTENSION IF NOT EXISTS btree_gist;

-- ① 点数マスター -----------------------------------------------------
CREATE TABLE item (
  item_code text PRIMARY KEY,
  kind      text NOT NULL CHECK (kind IN ('SI','IY','TO')),   -- 診療行為 / 医薬品 / 特定器材
  name      text NOT NULL
);

-- 点数は改定のたびに版を足す。必ず診療した日の版を使う
CREATE TABLE item_version (
  item_code     text NOT NULL REFERENCES item,
  valid         daterange NOT NULL CHECK (NOT isempty(valid)),
  points        int  NOT NULL CHECK (points >= 0),
  priority      int  NOT NULL DEFAULT 100,       -- 併算定できないとき、どちらを主とするか(小さい方が主)
  standard_code text,                            -- 施設基準の届出が要る場合
  min_age       int,
  max_age       int,
  CONSTRAINT item_version_no_overlap EXCLUDE USING gist (item_code WITH =, valid WITH &&)
);

-- ② 算定ルール -------------------------------------------------------
-- 併算定できない組。どちらを残すかは item_version の順位で決まるので、組に向きはない
CREATE TABLE exclusive_rule (
  rule_id int GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  item_a  text NOT NULL REFERENCES item,
  item_b  text NOT NULL REFERENCES item,
  scope   text NOT NULL CHECK (scope IN ('DAY','MONTH')),
  valid   daterange NOT NULL,
  CHECK (item_a < item_b),                       -- (A,B) と (B,A) の二重登録を防ぐ
  EXCLUDE USING gist (item_a WITH =, item_b WITH =, scope WITH =, valid WITH &&)
);
CREATE INDEX ON exclusive_rule (item_b);

-- 算定回数の上限
CREATE TABLE frequency_rule (
  rule_id   int GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  item_code text NOT NULL REFERENCES item,
  unit      text NOT NULL CHECK (unit IN ('DAY','MONTH','LIFETIME')),
  max_count int  NOT NULL CHECK (max_count > 0),
  valid     daterange NOT NULL,
  EXCLUDE USING gist (item_code WITH =, unit WITH =, valid WITH &&)
);

-- 適応の傷病名。算定は止めず、査定されるおそれとして知らせる
CREATE TABLE indication (
  item_code    text NOT NULL REFERENCES item,
  disease_code text NOT NULL,
  PRIMARY KEY (item_code, disease_code)
);

-- ③ 医療機関と患者 ---------------------------------------------------
CREATE TABLE facility_standard (                  -- 届け出た施設基準
  standard_code text NOT NULL,
  valid         daterange NOT NULL,
  EXCLUDE USING gist (standard_code WITH =, valid WITH &&)
);
CREATE TABLE patient (
  patient_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  birth_date date NOT NULL,
  revision   bigint NOT NULL DEFAULT 0            -- 算定を直列化する
);
CREATE TABLE coverage (
  coverage_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  patient_id  bigint NOT NULL REFERENCES patient,
  insurer_no  text NOT NULL,
  share_pct   int NOT NULL CHECK (share_pct IN (0,10,20,30)),
  valid       daterange NOT NULL,
  EXCLUDE USING gist (patient_id WITH =, valid WITH &&)
);
CREATE TABLE subsidy (                            -- 公費。優先順位の順に適用する
  patient_id  bigint NOT NULL REFERENCES patient,
  priority    int NOT NULL CHECK (priority BETWEEN 1 AND 4),
  payer_no    text NOT NULL,
  monthly_cap numeric(8,0) NOT NULL CHECK (monthly_cap >= 0),  -- 患者の月の自己負担の上限
  valid       daterange NOT NULL,
  EXCLUDE USING gist (patient_id WITH =, priority WITH =, valid WITH &&)
);
CREATE TABLE diagnosis (
  patient_id   bigint NOT NULL REFERENCES patient,
  disease_code text NOT NULL,
  term         daterange NOT NULL,
  EXCLUDE USING gist (patient_id WITH =, disease_code WITH =, term WITH &&)
);

-- ④ 実施の記録 -------------------------------------------------------
-- 何をしたか。算定できるかどうかとは無関係に、事実として残す
CREATE TABLE act (
  act_id       bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  patient_id   bigint NOT NULL REFERENCES patient,
  performed_on date NOT NULL,
  item_code    text NOT NULL REFERENCES item,
  qty          int NOT NULL CHECK (qty > 0),
  cancels      bigint UNIQUE REFERENCES act       -- 取り消す元の記録
);
CREATE INDEX ON act (patient_id, performed_on);

-- ⑤ レセプト ---------------------------------------------------------
-- 患者 × 保険 × 診療月 の請求書。提出したら変えず、再請求は新しい版を足す
CREATE TABLE claim (
  claim_id      bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  patient_id    bigint NOT NULL REFERENCES patient,
  coverage_id   bigint NOT NULL REFERENCES coverage,
  service_month date NOT NULL CHECK (extract(day FROM service_month) = 1),
  parent_id     bigint UNIQUE REFERENCES claim,   -- 返戻された前の版
  submitted_at  timestamptz
);
-- 診療月ごとに、親のない請求(初回)は1件だけ
CREATE UNIQUE INDEX claim_first_only ON claim (patient_id, coverage_id, service_month) WHERE parent_id IS NULL;
-- 上の部分索引は「患者の全請求」の検索には使えない。回数の上限を数えるために要る
CREATE INDEX claim_patient ON claim (patient_id);

CREATE TABLE claim_line (
  claim_id    bigint NOT NULL REFERENCES claim ON DELETE CASCADE,
  act_id      bigint NOT NULL REFERENCES act,
  points      int NOT NULL,                       -- 適用した点数の写し
  claimed_qty int NOT NULL CHECK (claimed_qty >= 0),
  dropped_qty int NOT NULL CHECK (dropped_qty >= 0),
  reason      text,                               -- 算定しなかった理由
  rule_id     int,                                -- 根拠のルール
  PRIMARY KEY (claim_id, act_id),
  CHECK ((dropped_qty = 0) = (reason IS NULL)),
  CHECK (claimed_qty + dropped_qty > 0)
);

-- 審査の結果。返戻は請求全体、査定は明細ごと
CREATE TABLE review_result (
  result_id   bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  claim_id    bigint NOT NULL REFERENCES claim,
  act_id      bigint,
  outcome     text NOT NULL CHECK (outcome IN ('RETURNED','REDUCED','RESTORED')),  -- 返戻 / 査定 / 再審査で復活
  points      int NOT NULL,                       -- 増減する点数
  reason      text NOT NULL,
  notified_on date NOT NULL,
  FOREIGN KEY (claim_id, act_id) REFERENCES claim_line,
  -- 同じ通知を二度取り込んでも、減点を二重にしない。取り込みは ON CONFLICT DO NOTHING で行う
  CONSTRAINT notice_once UNIQUE NULLS NOT DISTINCT (claim_id, act_id, outcome, notified_on),
  CHECK (CASE outcome WHEN 'RETURNED' THEN act_id IS NULL AND points = 0
                      WHEN 'REDUCED'  THEN act_id IS NOT NULL AND points < 0
                      ELSE act_id IS NOT NULL AND points > 0 END)
);

-- 窓口で受け取った額。追記のみ
CREATE TABLE copay_entry (
  entry_id      bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  patient_id    bigint NOT NULL REFERENCES patient,
  service_month date NOT NULL,
  amount        numeric(8,0) NOT NULL CHECK (amount <> 0),  -- 負は返金
  recorded_at   timestamptz NOT NULL
);

-- ⑥ 書き換え防止 -----------------------------------------------------
CREATE FUNCTION reject_change() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN RAISE EXCEPTION '% は追記のみ', TG_TABLE_NAME; END $$;
CREATE TRIGGER append_only BEFORE UPDATE OR DELETE ON act FOR EACH ROW EXECUTE FUNCTION reject_change();
-- 行ごとのトリガーは TRUNCATE では動かない。表を空にする操作は別に止める
CREATE TRIGGER no_truncate BEFORE TRUNCATE ON act FOR EACH STATEMENT EXECUTE FUNCTION reject_change();
CREATE TRIGGER append_only BEFORE UPDATE OR DELETE ON review_result FOR EACH ROW EXECUTE FUNCTION reject_change();
CREATE TRIGGER no_truncate BEFORE TRUNCATE ON review_result FOR EACH STATEMENT EXECUTE FUNCTION reject_change();
CREATE TRIGGER append_only BEFORE UPDATE OR DELETE ON copay_entry FOR EACH ROW EXECUTE FUNCTION reject_change();
CREATE TRIGGER no_truncate BEFORE TRUNCATE ON copay_entry FOR EACH STATEMENT EXECUTE FUNCTION reject_change();

CREATE FUNCTION freeze_claim() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF OLD.submitted_at IS NOT NULL THEN RAISE EXCEPTION '提出済みの請求は変更できない'; END IF;
  RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
END $$;
CREATE TRIGGER no_change_after_submit BEFORE UPDATE OR DELETE ON claim FOR EACH ROW EXECUTE FUNCTION freeze_claim();
CREATE FUNCTION freeze_line() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF EXISTS (SELECT 1 FROM claim WHERE claim_id = CASE WHEN TG_OP = 'INSERT' THEN NEW.claim_id ELSE OLD.claim_id END AND submitted_at IS NOT NULL) THEN
    RAISE EXCEPTION '提出済みの請求は変更できない';
  END IF;
  RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
END $$;
CREATE TRIGGER no_change_after_submit BEFORE INSERT OR UPDATE OR DELETE ON claim_line FOR EACH ROW EXECUTE FUNCTION freeze_line();

CREATE FUNCTION check_cancel() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF NEW.cancels IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM act o WHERE o.act_id = NEW.cancels AND o.cancels IS NULL
       AND (o.patient_id, o.performed_on, o.item_code, o.qty) = (NEW.patient_id, NEW.performed_on, NEW.item_code, NEW.qty)) THEN
    RAISE EXCEPTION '取消は元の記録と同じ内容でなければならない';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER check_cancel BEFORE INSERT ON act FOR EACH ROW EXECUTE FUNCTION check_cancel();

-- ⑦ 算定 -------------------------------------------------------------
-- 現在有効な請求(再請求されていれば最後の版)
CREATE VIEW latest_claim AS
SELECT c.* FROM claim c WHERE NOT EXISTS (SELECT 1 FROM claim n WHERE n.parent_id = c.claim_id);

-- 請求の明細を作り直す。順位の高いものから1件ずつ、既に認めたものと両立するかを確かめる
CREATE FUNCTION calculate_claim(p_claim_id bigint) RETURNS int LANGUAGE plpgsql AS $$
DECLARE
  c       claim;
  a       record;
  f       record;
  v_ok    int;
  v_used  int;
  v_rule  int;
  v_why   text;
  v_total int := 0;
BEGIN
  SELECT * INTO STRICT c FROM claim WHERE claim_id = p_claim_id;
  UPDATE patient SET revision = revision + 1 WHERE patient_id = c.patient_id;
  DELETE FROM claim_line WHERE claim_id = p_claim_id;

  FOR a IN
    SELECT x.act_id, x.item_code, x.performed_on, x.qty, v.points, v.standard_code, v.min_age, v.max_age,
           extract(year FROM age(x.performed_on, p.birth_date))::int AS patient_age
    FROM act x
    JOIN patient p USING (patient_id)
    JOIN coverage g ON g.coverage_id = c.coverage_id AND g.valid @> x.performed_on
    LEFT JOIN item_version v ON v.item_code = x.item_code AND v.valid @> x.performed_on
    WHERE x.patient_id = c.patient_id
      AND x.performed_on >= c.service_month AND x.performed_on < (c.service_month + interval '1 month')::date
      AND x.cancels IS NULL AND NOT EXISTS (SELECT 1 FROM act n WHERE n.cancels = x.act_id)
    ORDER BY v.priority, v.points DESC, x.performed_on, x.act_id
  LOOP
    v_ok := a.qty; v_why := NULL; v_rule := NULL;
    IF a.points IS NULL THEN
      v_ok := 0; v_why := '診療日に有効な点数がない';
    ELSIF a.standard_code IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM facility_standard s WHERE s.standard_code = a.standard_code AND s.valid @> a.performed_on) THEN
      v_ok := 0; v_why := '施設基準の届出がない';
    ELSIF a.patient_age < a.min_age OR a.patient_age > a.max_age THEN
      v_ok := 0; v_why := '対象年齢ではない';
    ELSE
      SELECT r.rule_id INTO v_rule
      FROM exclusive_rule r
      -- 同じ月に保険が変わると請求は分かれるが、背反は患者の1か月で見る
      JOIN latest_claim lc ON lc.patient_id = c.patient_id AND lc.service_month = c.service_month
      JOIN claim_line l ON l.claim_id = lc.claim_id AND l.claimed_qty > 0
      JOIN act y ON y.act_id = l.act_id
      WHERE r.valid @> a.performed_on
        AND ((r.item_a = a.item_code AND r.item_b = y.item_code) OR (r.item_b = a.item_code AND r.item_a = y.item_code))
        AND (r.scope = 'MONTH' OR y.performed_on = a.performed_on)
      ORDER BY r.rule_id LIMIT 1;
      IF FOUND THEN
        v_ok := 0; v_why := '併算定できない';
      ELSE
        FOR f IN SELECT * FROM frequency_rule WHERE item_code = a.item_code AND valid @> a.performed_on ORDER BY rule_id LOOP
          SELECT coalesce(sum(l.claimed_qty), 0) INTO v_used
          FROM claim_line l JOIN act y USING (act_id) JOIN latest_claim lc USING (claim_id)
          WHERE lc.patient_id = c.patient_id AND y.item_code = a.item_code
            AND CASE f.unit WHEN 'DAY'   THEN y.performed_on = a.performed_on
                            WHEN 'MONTH' THEN date_trunc('month', y.performed_on) = c.service_month
                            ELSE true END;
          IF v_ok > greatest(f.max_count - v_used, 0) THEN
            v_ok := greatest(f.max_count - v_used, 0); v_why := '算定回数の上限'; v_rule := f.rule_id;
          END IF;
        END LOOP;
      END IF;
    END IF;
    INSERT INTO claim_line VALUES (p_claim_id, a.act_id, coalesce(a.points, 0), v_ok, a.qty - v_ok, v_why, v_rule);
    v_total := v_total + v_ok * coalesce(a.points, 0);
  END LOOP;
  RETURN v_total;
END $$;

-- 初回の請求を作る。同じ月に保険が変わっていれば、保険ごとに1件ずつ作る
CREATE FUNCTION open_claim(p_patient bigint, p_coverage bigint, p_month date) RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE v_id bigint;
BEGIN
  INSERT INTO claim (patient_id, coverage_id, service_month) VALUES (p_patient, p_coverage, p_month) RETURNING claim_id INTO v_id;
  PERFORM calculate_claim(v_id);
  RETURN v_id;
END $$;

CREATE FUNCTION submit_claim(p_claim_id bigint, p_at timestamptz DEFAULT clock_timestamp()) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  -- 提出の直前に必ず計算し直す。作成後に実施の記録が増えていることがある
  PERFORM calculate_claim(p_claim_id);
  UPDATE claim SET submitted_at = p_at WHERE claim_id = p_claim_id;
END $$;

-- 返戻された請求の再請求。診療月は変わらないので、点数も診療した日のものになる
CREATE FUNCTION reopen_claim(p_claim_id bigint) RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE v_id bigint;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM review_result WHERE claim_id = p_claim_id AND outcome = 'RETURNED') THEN
    RAISE EXCEPTION '返戻されていない請求は再請求できない(査定への不服は再審査で扱う)';
  END IF;
  INSERT INTO claim (patient_id, coverage_id, service_month, parent_id)
  SELECT patient_id, coverage_id, service_month, claim_id FROM claim WHERE claim_id = p_claim_id RETURNING claim_id INTO v_id;
  PERFORM calculate_claim(v_id);
  RETURN v_id;
END $$;

-- ⑧ 金額 -------------------------------------------------------------
-- 1点 = 10円。保険 → 公費(優先順)の順に負担を決め、残りが患者負担。
-- 患者負担は5円未満を切り捨て、5円以上10円未満を10円に切り上げる(健康保険法75条)。日ごとではなく月で計算する簡略化をしている
CREATE FUNCTION split_charge(p_claim_id bigint, OUT total numeric, OUT insurer numeric, OUT subsidies numeric, OUT patient numeric)
LANGUAGE plpgsql STABLE AS $$
DECLARE s record; v_pct int; c claim;
BEGIN
  SELECT * INTO STRICT c FROM claim WHERE claim_id = p_claim_id;
  SELECT share_pct INTO v_pct FROM coverage WHERE coverage_id = c.coverage_id;
  SELECT coalesce(sum(points * claimed_qty), 0) * 10 INTO total FROM claim_line WHERE claim_id = p_claim_id;
  patient := round(total * v_pct / 100, 0);
  insurer := total - patient;
  FOR s IN SELECT * FROM subsidy WHERE patient_id = c.patient_id AND valid @> c.service_month ORDER BY priority LOOP
    patient := least(patient, s.monthly_cap);
  END LOOP;
  patient := round(patient, -1);
  subsidies := CASE WHEN EXISTS (SELECT 1 FROM subsidy WHERE patient_id = c.patient_id AND valid @> c.service_month)
                    THEN total - insurer - patient ELSE 0 END;
  -- 公費がなければ、端数は保険者の側で調整する
  insurer := total - subsidies - patient;
END $$;

-- 患者の月の負担額と、受け取った額との差を追記する
CREATE FUNCTION settle_copay(p_patient bigint, p_month date, p_at timestamptz DEFAULT clock_timestamp()) RETURNS numeric LANGUAGE plpgsql AS $$
DECLARE v_diff numeric;
BEGIN
  UPDATE patient SET revision = revision + 1 WHERE patient_id = p_patient;
  SELECT coalesce((SELECT sum((split_charge(claim_id)).patient) FROM latest_claim WHERE patient_id = p_patient AND service_month = p_month), 0)
       - coalesce((SELECT sum(amount) FROM copay_entry WHERE patient_id = p_patient AND service_month = p_month), 0) INTO v_diff;
  IF v_diff <> 0 THEN INSERT INTO copay_entry (patient_id, service_month, amount, recorded_at) VALUES (p_patient, p_month, v_diff, p_at); END IF;
  RETURN v_diff;
END $$;

-- ⑨ 点検 -------------------------------------------------------------
-- 請求の現在の状態と点数。状態の列は持たず、記録から導く
CREATE VIEW claim_status AS
SELECT c.claim_id, c.patient_id, c.service_month,
       CASE WHEN EXISTS (SELECT 1 FROM claim n WHERE n.parent_id = c.claim_id) THEN '再請求済'
            WHEN c.submitted_at IS NULL THEN '作成中'
            WHEN EXISTS (SELECT 1 FROM review_result r WHERE r.claim_id = c.claim_id AND r.outcome = 'RETURNED') THEN '返戻'
            ELSE '提出済' END AS status,
       (SELECT coalesce(sum(points * claimed_qty), 0) FROM claim_line l WHERE l.claim_id = c.claim_id) AS claimed_points,
       (SELECT coalesce(sum(points), 0) FROM review_result r WHERE r.claim_id = c.claim_id) AS adjusted_points
FROM claim c;

-- 適応の傷病名が登録されていない算定(査定されるおそれ)
CREATE VIEW missing_indication AS
SELECT l.claim_id, a.act_id, a.item_code, a.performed_on
FROM claim_line l JOIN act a USING (act_id)
WHERE l.claimed_qty > 0 AND EXISTS (SELECT 1 FROM indication i WHERE i.item_code = a.item_code)
  AND NOT EXISTS (SELECT 1 FROM indication i JOIN diagnosis d USING (disease_code)
                  WHERE i.item_code = a.item_code AND d.patient_id = a.patient_id AND d.term @> a.performed_on);
