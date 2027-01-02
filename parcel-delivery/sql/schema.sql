-- 宅配(荷物の追跡・配達・補償・乗務時間)  PostgreSQL 16
-- 使い方: createdb parcel && psql -v ON_ERROR_STOP=1 -d parcel -f schema.sql
CREATE EXTENSION IF NOT EXISTS btree_gist;

-- ① 拠点・人・端末 ---------------------------------------------------
CREATE TABLE depot  (depot_id int GENERATED ALWAYS AS IDENTITY PRIMARY KEY, name text NOT NULL);
CREATE TABLE driver (driver_id int GENERATED ALWAYS AS IDENTITY PRIMARY KEY, name text NOT NULL);
CREATE TABLE device (
  device_id    int GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  name         text NOT NULL,
  clock_offset interval NOT NULL DEFAULT '0'       -- 端末の時計に足すと正しい時刻になる差。遅れていれば正
);

-- ② 約款と運送契約 ---------------------------------------------------
CREATE TABLE terms_version (                       -- 約款の版。契約した日で決まる
  terms_id        int GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  valid           daterange NOT NULL,
  unattended_ok   boolean NOT NULL,                -- 置き配・宅配ボックスを引渡しと認めるか
  max_compensation numeric(9,0) NOT NULL,          -- 賠償の限度額
  notice_days     int NOT NULL,                    -- き損などの通知期限(引渡しから)
  EXCLUDE USING gist (valid WITH &&)
);
CREATE TABLE parcel (
  parcel_id     bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  tracking_no   text NOT NULL UNIQUE CHECK (tracking_no ~ '^[0-9]{12}$'),
  contracted_on date NOT NULL,
  terms_id      int NOT NULL REFERENCES terms_version,
  declared_value numeric(9,0) NOT NULL CHECK (declared_value >= 0)
);
CREATE FUNCTION set_terms() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  SELECT terms_id INTO NEW.terms_id FROM terms_version WHERE valid @> NEW.contracted_on;
  IF NOT FOUND THEN RAISE EXCEPTION '契約日に有効な約款がない'; END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER set_terms BEFORE INSERT OR UPDATE OF contracted_on, terms_id ON parcel FOR EACH ROW EXECUTE FUNCTION set_terms();

-- 受取方法の指定。追記のみで、最後のものが有効
CREATE TABLE delivery_instruction (
  instruction_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  parcel_id   bigint NOT NULL REFERENCES parcel,
  method      text NOT NULL CHECK (method IN ('IN_PERSON','UNATTENDED','LOCKER')),   -- 対面 / 置き配 / 宅配ボックス
  given_by    text NOT NULL CHECK (given_by IN ('RECEIVER','SENDER')),
  receiver_agreed boolean NOT NULL,                -- 荷送人の指定なら、荷受人との合意が要る
  place       text,                                -- 置き場所。荷受人が決める(約款11条2項)
  given_at    timestamptz NOT NULL,
  CHECK (method = 'IN_PERSON' OR given_by = 'RECEIVER' OR receiver_agreed),
  CONSTRAINT unattended_place CHECK (method <> 'UNATTENDED' OR length(trim(coalesce(place, ''))) > 0)
);
CREATE INDEX ON delivery_instruction (parcel_id, given_at);

-- ③ 追跡 -------------------------------------------------------------
-- 端末の読み取り。電波の届かない場所では、後からまとめて届く
CREATE TABLE scan_event (
  device_id   int NOT NULL REFERENCES device,
  device_seq  bigint NOT NULL,                     -- 端末が振る連番。再送の判定に使う
  parcel_id   bigint NOT NULL REFERENCES parcel,
  kind        text NOT NULL CHECK (kind IN ('ACCEPTED','ARRIVED','DEPARTED','OUT_FOR_DELIVERY','ABSENT','DELIVERED','RETURNED','CANCEL_DELIVERED')),
  method      text CHECK (method IN ('IN_PERSON','UNATTENDED','LOCKER')),
  depot_id    int REFERENCES depot,
  driver_id   int REFERENCES driver,
  occurred_at timestamptz NOT NULL,                -- 読み取った時刻(時計の差を補正済み)
  received_at timestamptz NOT NULL DEFAULT clock_timestamp(),   -- サーバーに届いた時刻
  place       text,                                -- 置き配で実際に置いた場所
  clock_offset interval NOT NULL DEFAULT '0',      -- 補正に使った差。端末の元の時刻は occurred_at - clock_offset
  PRIMARY KEY (device_id, device_seq),
  CHECK (place IS NULL OR method = 'UNATTENDED'),
  CHECK ((kind = 'DELIVERED') = (method IS NOT NULL)),
  CONSTRAINT not_future CHECK (occurred_at <= received_at + interval '5 minutes')  -- 端末の時計のずれ
);
CREATE INDEX scan_by_parcel ON scan_event (parcel_id, occurred_at);

-- 現在の状態。scan_event から作り直せる写し
CREATE TABLE parcel_status (
  parcel_id   bigint PRIMARY KEY REFERENCES parcel,
  kind        text NOT NULL,
  method      text,
  depot_id    int,
  driver_id   int,
  occurred_at timestamptz NOT NULL,
  device_id   int NOT NULL,
  device_seq  bigint NOT NULL
) WITH (fillfactor = 80);

CREATE FUNCTION reject_change() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN RAISE EXCEPTION '% は追記のみ', TG_TABLE_NAME; END $$;
CREATE TRIGGER append_only BEFORE UPDATE OR DELETE ON scan_event FOR EACH ROW EXECUTE FUNCTION reject_change();
-- 行ごとのトリガーは TRUNCATE では動かない。表を空にする操作は別に止める
CREATE TRIGGER no_truncate BEFORE TRUNCATE ON scan_event FOR EACH STATEMENT EXECUTE FUNCTION reject_change();
CREATE TRIGGER append_only BEFORE UPDATE OR DELETE ON delivery_instruction FOR EACH ROW EXECUTE FUNCTION reject_change();
CREATE TRIGGER no_truncate BEFORE TRUNCATE ON delivery_instruction FOR EACH STATEMENT EXECUTE FUNCTION reject_change();

-- 発生が後の読み取りだけが状態を進める。同時刻は端末番号・連番で決着させ、届いた順に左右されないようにする
CREATE FUNCTION project_status() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO parcel_status AS s VALUES (NEW.parcel_id, NEW.kind, NEW.method, NEW.depot_id, NEW.driver_id, NEW.occurred_at, NEW.device_id, NEW.device_seq)
  ON CONFLICT (parcel_id) DO UPDATE
    SET kind = excluded.kind, method = excluded.method, depot_id = excluded.depot_id, driver_id = excluded.driver_id,
        occurred_at = excluded.occurred_at, device_id = excluded.device_id, device_seq = excluded.device_seq
    WHERE (excluded.occurred_at, excluded.device_id, excluded.device_seq) > (s.occurred_at, s.device_id, s.device_seq);
  RETURN NULL;
END $$;
CREATE TRIGGER project_status AFTER INSERT ON scan_event FOR EACH ROW EXECUTE FUNCTION project_status();

-- 端末からの一括受信。戻り値は新しく記録した件数。
-- p_sent_at は、送信した瞬間の端末の時計。届いた時刻との差で、読み取り時刻を補正する。
-- 同じ連番で中身が違えば、端末の初期化などの異常なので止める。荷物の順に入れてデッドロックを避ける
CREATE FUNCTION receive_scans(p_events jsonb, p_sent_at timestamptz DEFAULT NULL, p_received_at timestamptz DEFAULT clock_timestamp())
RETURNS int LANGUAGE plpgsql AS $$
DECLARE v_n int; v_devices int[]; v_offset interval := '0'; v_known interval;
BEGIN
  IF p_sent_at IS NOT NULL THEN
    SELECT array_agg(DISTINCT (e->>'device_id')::int) INTO v_devices FROM jsonb_array_elements(p_events) e;
    IF cardinality(v_devices) <> 1 THEN RAISE EXCEPTION '時計の補正は端末ごとに送る'; END IF;
    SELECT clock_offset INTO STRICT v_known FROM device WHERE device_id = v_devices[1] FOR NO KEY UPDATE;
    v_offset := p_received_at - p_sent_at;
    -- 通信の遅れのぶれ(数秒)で補正値を動かすと、同じ端末の読み取りの前後が入れ替わる。1分以上変わったときだけ改める
    IF greatest(v_offset - v_known, v_known - v_offset) < interval '1 minute' THEN
      v_offset := v_known;
    ELSE
      UPDATE device SET clock_offset = v_offset WHERE device_id = v_devices[1];
    END IF;
  END IF;
  INSERT INTO scan_event (device_id, device_seq, parcel_id, kind, method, depot_id, driver_id, occurred_at, received_at, place, clock_offset)
  SELECT e.device_id, e.device_seq, p.parcel_id, e.kind, e.method, e.depot_id, e.driver_id, e.occurred_at + v_offset, p_received_at, e.place, v_offset
  FROM jsonb_to_recordset(p_events) e(device_id int, device_seq bigint, tracking_no text, kind text, method text, depot_id int, driver_id int, occurred_at timestamptz, place text)
  JOIN parcel p USING (tracking_no) ORDER BY p.parcel_id, e.occurred_at
  ON CONFLICT (device_id, device_seq) DO NOTHING;
  GET DIAGNOSTICS v_n = ROW_COUNT;
  -- 再送は、補正する前の時刻で比べる。送り直すまでに補正値が変わっていることがある
  IF EXISTS (SELECT 1 FROM jsonb_to_recordset(p_events) e(device_id int, device_seq bigint, tracking_no text, kind text, occurred_at timestamptz)
             LEFT JOIN parcel p USING (tracking_no)
             LEFT JOIN scan_event s ON s.device_id = e.device_id AND s.device_seq = e.device_seq
             WHERE (s.parcel_id, s.kind, s.occurred_at - s.clock_offset) IS DISTINCT FROM (p.parcel_id, e.kind, e.occurred_at)) THEN
    RAISE EXCEPTION '記録できない読み取りがある(未登録の送り状番号、または同じ連番で内容が違う)';
  END IF;
  RETURN v_n;
END $$;

-- 写しと読み取りの記録との食い違い(常に0行のはず)
CREATE VIEW status_mismatch AS
SELECT parcel_id FROM (
  SELECT DISTINCT ON (parcel_id) parcel_id, device_id, device_seq FROM scan_event ORDER BY parcel_id, occurred_at DESC, device_id DESC, device_seq DESC) e
FULL JOIN parcel_status s USING (parcel_id)
WHERE (e.device_id, e.device_seq) IS DISTINCT FROM (s.device_id, s.device_seq);

-- ④ 引渡しと補償 -----------------------------------------------------
-- 法的な引渡しの時点。「配達完了の読み取り」と同じとは限らない。
-- 置き配は、方法だけでなく、置いた場所も指定と同じでなければ引渡しにならない(約款11条2項)
CREATE VIEW handover AS
SELECT p.parcel_id, s.occurred_at AS scanned_at, s.method, e.place, t.unattended_ok, i.method AS instructed, i.place AS instructed_place,
       s.device_id, s.device_seq,
       CASE WHEN s.method = 'IN_PERSON' OR (t.unattended_ok AND i.method = s.method AND (s.method = 'LOCKER' OR e.place = i.place)) THEN s.occurred_at END AS handed_over_at
FROM parcel p JOIN terms_version t USING (terms_id)
JOIN parcel_status s ON s.parcel_id = p.parcel_id AND s.kind = 'DELIVERED'
JOIN scan_event e ON e.device_id = s.device_id AND e.device_seq = s.device_seq
LEFT JOIN LATERAL (SELECT method, place FROM delivery_instruction d WHERE d.parcel_id = p.parcel_id AND d.given_at <= s.occurred_at
                   ORDER BY given_at DESC, instruction_id DESC LIMIT 1) i ON true;

-- 置き配・宅配ボックスで配達したことの通知(約款11条2項)。配達完了の読み取りごとに記録し、失敗も残す
CREATE TABLE delivery_notice (
  notice_id   bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  device_id   int NOT NULL,
  device_seq  bigint NOT NULL,
  channel     text NOT NULL CHECK (channel IN ('PAPER','EMAIL','APP')),
  sent_at     timestamptz NOT NULL,
  succeeded   boolean NOT NULL,
  FOREIGN KEY (device_id, device_seq) REFERENCES scan_event
);
CREATE UNIQUE INDEX one_notice ON delivery_notice (device_id, device_seq) WHERE succeeded;   -- 成功は1回だけ
CREATE INDEX ON delivery_notice (device_id, device_seq);
CREATE TRIGGER append_only BEFORE UPDATE OR DELETE ON delivery_notice FOR EACH ROW EXECUTE FUNCTION reject_change();
CREATE TRIGGER no_truncate BEFORE TRUNCATE ON delivery_notice FOR EACH STATEMENT EXECUTE FUNCTION reject_change();

-- 通知がまだ届いていない配達。通知は事業者の義務だが、約款は引渡しの条件とは書いていないので、引渡しの判定とは分ける
CREATE VIEW notice_missing AS
SELECT h.parcel_id, h.method, h.handed_over_at, (SELECT count(*) FROM delivery_notice n WHERE n.device_id = h.device_id AND n.device_seq = h.device_seq) AS failed
FROM handover h
WHERE h.method <> 'IN_PERSON' AND h.handed_over_at IS NOT NULL
  AND NOT EXISTS (SELECT FROM delivery_notice n WHERE n.device_id = h.device_id AND n.device_seq = h.device_seq AND n.succeeded);

CREATE TABLE damage_claim (
  claim_id    bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  parcel_id   bigint NOT NULL UNIQUE REFERENCES parcel,
  kind        text NOT NULL CHECK (kind IN ('LOST','DAMAGED')),
  damage      numeric(9,0) NOT NULL CHECK (damage > 0),
  notified_at timestamptz NOT NULL,
  payable     numeric(9,0) NOT NULL,
  reason      text NOT NULL
);
-- 補償額の判定。事業者の過失の有無などの判断は含まない
CREATE FUNCTION file_claim(p_parcel bigint, p_kind text, p_damage numeric, p_notified_at timestamptz) RETURNS damage_claim LANGUAGE plpgsql AS $$
DECLARE t terms_version; p parcel; v_at timestamptz; v_pay numeric; v_why text; r damage_claim;
BEGIN
  SELECT * INTO STRICT p FROM parcel WHERE parcel_id = p_parcel;
  SELECT * INTO STRICT t FROM terms_version WHERE terms_id = p.terms_id;
  SELECT handed_over_at INTO v_at FROM handover WHERE parcel_id = p_parcel;
  v_pay := least(p_damage, t.max_compensation);
  IF p_kind = 'LOST' AND v_at IS NOT NULL THEN
    v_pay := 0; v_why := '引渡しの後に失われた';
  ELSIF p_kind = 'DAMAGED' AND v_at IS NOT NULL AND (p_notified_at AT TIME ZONE 'Asia/Tokyo')::date > (v_at AT TIME ZONE 'Asia/Tokyo')::date + t.notice_days THEN
    v_pay := 0; v_why := '通知の期限を過ぎた';
  ELSE
    v_why := CASE WHEN v_at IS NULL THEN '引渡しの前' ELSE '期限内の通知' END;
  END IF;
  INSERT INTO damage_claim (parcel_id, kind, damage, notified_at, payable, reason) VALUES (p_parcel, p_kind, p_damage, p_notified_at, v_pay, v_why) RETURNING * INTO r;
  RETURN r;
END $$;

-- ⑤ 乗務時間 ---------------------------------------------------------
CREATE TABLE duty (                                -- 拘束時間(始業から終業まで)
  duty_id   bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  driver_id int NOT NULL REFERENCES driver,
  span      tstzrange NOT NULL CHECK (NOT isempty(span) AND NOT lower_inf(span) AND NOT upper_inf(span)),
  CONSTRAINT duty_no_overlap EXCLUDE USING gist (driver_id WITH =, span WITH &&)
);
CREATE TABLE driving (                             -- 運転していた時間
  driver_id int NOT NULL REFERENCES driver,
  span      tstzrange NOT NULL CHECK (NOT isempty(span) AND NOT lower_inf(span) AND NOT upper_inf(span)),
  EXCLUDE USING gist (driver_id WITH =, span WITH &&)
);

-- 1日(始業から24時間)の拘束時間と、次の始業までの休息。
-- 次の始業が24時間以内なら、その分も前の1日に重ねて数える
CREATE VIEW duty_check AS
WITH d AS (
  SELECT duty_id, driver_id, lower(span) AS s, upper(span) AS e, lead(lower(span)) OVER (PARTITION BY driver_id ORDER BY lower(span)) AS next_s FROM duty
), h AS (
  SELECT d.*, next_s - e AS rest,
         (SELECT sum(upper(x.span * day.r) - lower(x.span * day.r)) FROM duty x, (SELECT tstzrange(d.s, d.s + interval '24 hours') AS r) day
          WHERE x.driver_id = d.driver_id AND x.span && day.r) AS bound
  FROM d
)
SELECT duty_id, driver_id, s AS started_at, bound, rest,
       bound > interval '15 hours' AS over_15h, bound > interval '14 hours' AS over_14h, coalesce(rest < interval '9 hours', false) AS short_rest
FROM h;
CREATE VIEW duty_month AS                          -- 1か月の拘束時間。月をまたぐ勤務は月ごとに分ける
SELECT driver_id, m::date AS month, sum(upper(span * r) - lower(span * r)) AS bound, sum(upper(span * r) - lower(span * r)) > interval '284 hours' AS over_284h
FROM duty, generate_series(date_trunc('month', lower(span) AT TIME ZONE 'Asia/Tokyo'), date_trunc('month', upper(span) AT TIME ZONE 'Asia/Tokyo'), interval '1 month') m,
     LATERAL (SELECT tstzrange(m AT TIME ZONE 'Asia/Tokyo', (m + interval '1 month') AT TIME ZONE 'Asia/Tokyo') AS r) x
WHERE span && r GROUP BY 1, 2;

-- 連続運転。10分以上の中断を合計し、30分に達したら数え直す
CREATE FUNCTION continuous_driving(p_driver int, p_from timestamptz, p_to timestamptz) RETURNS TABLE (started_at timestamptz, driven interval) LANGUAGE plpgsql STABLE AS $$
DECLARE r record; v_prev timestamptz; v_break interval := '0';
BEGIN
  driven := '0';
  FOR r IN SELECT lower(span) AS s, upper(span) AS e FROM driving WHERE driver_id = p_driver AND span && tstzrange(p_from, p_to) ORDER BY 1 LOOP
    IF v_prev IS NOT NULL AND r.s - v_prev >= interval '10 minutes' THEN v_break := v_break + (r.s - v_prev); END IF;
    IF v_prev IS NOT NULL AND v_break >= interval '30 minutes' THEN
      RETURN NEXT; started_at := NULL; driven := '0'; v_break := '0';
    END IF;
    started_at := coalesce(started_at, r.s); driven := driven + (r.e - r.s); v_prev := r.e;
  END LOOP;
  IF started_at IS NOT NULL THEN RETURN NEXT; END IF;
END $$;
