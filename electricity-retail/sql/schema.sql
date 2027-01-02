-- 電力小売(30分値と料金計算)  PostgreSQL 16
-- 使い方: createdb power && psql -v ON_ERROR_STOP=1 -d power -f schema.sql
-- 日付は日本時間の日付。コマ番号は 1(0:00〜0:30)〜48(23:30〜24:00)
CREATE EXTENSION IF NOT EXISTS btree_gist;

-- ① 供給地点・料金プラン ---------------------------------------------
CREATE TABLE supply_point (
  point_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  point_no text NOT NULL UNIQUE CHECK (point_no ~ '^[0-9]{22}$')   -- 供給地点特定番号
);
CREATE TABLE plan (
  plan_id int GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  name    text NOT NULL,
  market  boolean NOT NULL                                         -- 市場連動か
);
CREATE TABLE plan_version (                                        -- 単価改定ごとの版
  plan_version_id int GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  plan_id  int NOT NULL REFERENCES plan,
  valid    daterange NOT NULL,                                     -- 使用日で適用
  base_fee numeric(10,2) NOT NULL CHECK (base_fee >= 0),           -- 1か月あたり
  EXCLUDE USING gist (plan_id WITH =, valid WITH &&)
);
-- 単価。段階制も時間帯別も、この1つの形で表す
CREATE TABLE price_band (
  plan_version_id int NOT NULL REFERENCES plan_version,
  slots  int4range NOT NULL CHECK (slots <@ int4range(1,49) AND NOT isempty(slots)),  -- 適用するコマ
  tier   numrange NOT NULL CHECK (lower(tier) >= 0),               -- 1か月の使用量の段階(kWh)
  price  numeric(8,2) NOT NULL,                                    -- 市場連動では、市場価格に上乗せする額
  EXCLUDE USING gist (plan_version_id WITH =, slots WITH &&, tier WITH &&)
);
CREATE TABLE market_price (                                        -- 市場価格。後から訂正されれば版を足す
  use_date date NOT NULL,
  received_at timestamptz NOT NULL,
  prices numeric(8,2)[] NOT NULL CHECK (cardinality(prices) = 48 AND array_position(prices, NULL) IS NULL),
  PRIMARY KEY (use_date, received_at)
);
-- 使用日ではなく「何月分の請求か」で決まる単価(再エネ賦課金、燃料費調整)
CREATE TABLE monthly_rate (
  kind   text NOT NULL CHECK (kind IN ('LEVY','FUEL')),
  months daterange NOT NULL,                                       -- 適用する請求月
  price  numeric(8,2) NOT NULL,
  EXCLUDE USING gist (kind WITH =, months WITH &&)
);

-- ② 契約と切替 -------------------------------------------------------
CREATE TABLE contract (
  contract_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  point_id    bigint NOT NULL REFERENCES supply_point,
  customer    text NOT NULL,
  plan_id     int NOT NULL REFERENCES plan,
  term        daterange NOT NULL CHECK (NOT isempty(term) AND NOT lower_inf(term)),
  revision    bigint NOT NULL DEFAULT 0,
  CONSTRAINT one_contract_per_point EXCLUDE USING gist (point_id WITH =, term WITH &&)
);
CREATE TABLE switch_request (                                      -- 他社からの切替の申込
  request_id  text PRIMARY KEY,
  point_id    bigint NOT NULL REFERENCES supply_point,
  customer    text NOT NULL,
  plan_id     int NOT NULL REFERENCES plan,
  start_on    date NOT NULL,
  status      text NOT NULL DEFAULT 'REQUESTED',
  contract_id bigint UNIQUE REFERENCES contract,
  CHECK ((status = 'ACTIVE') = (contract_id IS NOT NULL))
);
CREATE UNIQUE INDEX one_open_switch ON switch_request (point_id) WHERE status IN ('REQUESTED','MATCHING','METER_PENDING');
CREATE TABLE switch_transition (from_status text, to_status text, PRIMARY KEY (from_status, to_status));
INSERT INTO switch_transition VALUES
  ('REQUESTED','MATCHING'),('REQUESTED','CANCELLED'),
  ('MATCHING','METER_PENDING'),('MATCHING','ACTIVE'),('MATCHING','REJECTED'),('MATCHING','CANCELLED'),
  ('METER_PENDING','ACTIVE'),('METER_PENDING','CANCELLED');
CREATE FUNCTION check_switch() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF NEW.status <> 'REQUESTED' THEN RAISE EXCEPTION '最初の状態は REQUESTED'; END IF;
  ELSIF NEW.status <> OLD.status AND NOT EXISTS (SELECT 1 FROM switch_transition WHERE (from_status, to_status) = (OLD.status, NEW.status)) THEN
    RAISE EXCEPTION '% から % へは進めない', OLD.status, NEW.status;
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER check_switch BEFORE INSERT OR UPDATE ON switch_request FOR EACH ROW EXECUTE FUNCTION check_switch();

-- 切替の完了。申込の状態と契約の開始を、同時に確定する
CREATE FUNCTION activate_switch(p_request text) RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE r switch_request; v_id bigint;
BEGIN
  SELECT * INTO STRICT r FROM switch_request WHERE request_id = p_request FOR UPDATE;
  IF r.status = 'ACTIVE' THEN RETURN r.contract_id; END IF;         -- 完了通知の再送
  INSERT INTO contract (point_id, customer, plan_id, term) VALUES (r.point_id, r.customer, r.plan_id, daterange(r.start_on, NULL)) RETURNING contract_id INTO v_id;
  UPDATE switch_request SET status = 'ACTIVE', contract_id = v_id WHERE request_id = p_request;
  RETURN v_id;
END $$;

-- ③ 30分値 -----------------------------------------------------------
-- 1地点・1日を1行にし、48コマを配列で持つ。訂正は received_at の新しい行を足す
CREATE TABLE reading_day (
  point_id    bigint NOT NULL REFERENCES supply_point,
  use_date    date NOT NULL,
  kind        text NOT NULL CHECK (kind IN ('PRELIMINARY','CONFIRMED')),   -- 速報値 / 確定値
  received_at timestamptz NOT NULL,
  kwh         numeric(8,3)[] NOT NULL,
  PRIMARY KEY (point_id, use_date, kind, received_at),
  CONSTRAINT slots_48 CHECK (cardinality(kwh) = 48),
  CONSTRAINT confirmed_complete CHECK (kind = 'PRELIMINARY' OR array_position(kwh, NULL) IS NULL),  -- 確定値に欠測はない
  CONSTRAINT not_negative CHECK (0 <= ALL (kwh))
) PARTITION BY RANGE (use_date);
CREATE FUNCTION add_reading_partition(p_month date) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE format('CREATE TABLE IF NOT EXISTS reading_day_%s PARTITION OF reading_day FOR VALUES FROM (%L) TO (%L)',
                 to_char(p_month,'YYYYMM'), date_trunc('month', p_month)::date, (date_trunc('month', p_month) + interval '1 month')::date);
END $$;

-- ある時点で分かっていた確定値
CREATE FUNCTION confirmed_as_of(p_point bigint, p_period daterange, p_as_of timestamptz)
RETURNS TABLE (use_date date, kwh numeric(8,3)[]) LANGUAGE sql STABLE AS $$
  SELECT DISTINCT ON (r.use_date) r.use_date, r.kwh FROM reading_day r
  WHERE r.point_id = p_point AND r.use_date >= lower(p_period) AND r.use_date < upper(p_period)
    AND r.kind = 'CONFIRMED' AND r.received_at <= p_as_of
  ORDER BY r.use_date, r.received_at DESC
$$;

-- ④ 請求 -------------------------------------------------------------
CREATE TABLE billing_period (
  period_id   bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  contract_id bigint NOT NULL REFERENCES contract,
  bill_month  date NOT NULL CHECK (extract(day FROM bill_month) = 1),       -- 何月分か
  cycle       daterange NOT NULL,                                          -- 検針日から次の検針日の前日まで
  period      daterange NOT NULL CHECK (NOT isempty(period) AND period <@ cycle),  -- そのうち契約していた期間
  UNIQUE (contract_id, bill_month),
  CONSTRAINT period_no_overlap EXCLUDE USING gist (contract_id WITH =, period WITH &&)
);
CREATE TABLE bill (                                                -- 計算し直すたびに版を足す
  period_id bigint NOT NULL REFERENCES billing_period,
  version   int NOT NULL CHECK (version > 0),
  as_of     timestamptz NOT NULL,                                  -- この時点までに届いたデータで計算した
  total     numeric(10,0) NOT NULL,
  charge    numeric(10,0) NOT NULL,                                -- 今回請求する額(前の版との差額)
  inputs    timestamptz[] NOT NULL,                                -- 実際に使ったデータの版(bill_inputs)
  PRIMARY KEY (period_id, version)
);
CREATE TABLE bill_line (
  period_id bigint NOT NULL,
  version   int NOT NULL,
  line_no   int NOT NULL,
  kind      text NOT NULL CHECK (kind IN ('BASE','ENERGY','FUEL','LEVY')),
  detail    text NOT NULL,
  qty       numeric(12,3) NOT NULL,
  amount    numeric(12,2) NOT NULL,
  PRIMARY KEY (period_id, version, line_no),
  FOREIGN KEY (period_id, version) REFERENCES bill
);
CREATE FUNCTION reject_change() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN RAISE EXCEPTION '% は追記のみ', TG_TABLE_NAME; END $$;
CREATE TRIGGER append_only BEFORE UPDATE OR DELETE ON bill        FOR EACH ROW EXECUTE FUNCTION reject_change();
-- 行ごとのトリガーは TRUNCATE では動かない。表を空にする操作は別に止める
CREATE TRIGGER no_truncate BEFORE TRUNCATE ON bill FOR EACH STATEMENT EXECUTE FUNCTION reject_change();
CREATE TRIGGER append_only BEFORE UPDATE OR DELETE ON bill_line   FOR EACH ROW EXECUTE FUNCTION reject_change();
CREATE TRIGGER no_truncate BEFORE TRUNCATE ON bill_line FOR EACH STATEMENT EXECUTE FUNCTION reject_change();
CREATE TRIGGER append_only BEFORE UPDATE OR DELETE ON reading_day FOR EACH ROW EXECUTE FUNCTION reject_change();
CREATE TRIGGER no_truncate BEFORE TRUNCATE ON reading_day FOR EACH STATEMENT EXECUTE FUNCTION reject_change();

-- 料金の内訳。明細は1銭未満を四捨五入し、合計で1円未満を切り捨てる(桁の扱いは約款で確認が必要)
CREATE FUNCTION calc_lines(p_period_id bigint, p_as_of timestamptz)
RETURNS TABLE (kind text, detail text, qty numeric, amount numeric) LANGUAGE plpgsql STABLE AS $$
DECLARE
  b      record;
  v_days int;
  v_n    int;
  v_kwh  numeric;
BEGIN
  SELECT p.*, c.point_id, c.plan_id, l.market INTO STRICT b
  FROM billing_period p JOIN contract c USING (contract_id) JOIN plan l USING (plan_id) WHERE p.period_id = p_period_id;
  v_days := upper(b.cycle) - lower(b.cycle);

  SELECT count(*), sum(s.v) INTO v_n, v_kwh
  FROM (SELECT (SELECT sum(x) FROM unnest(r.kwh) x) AS v FROM confirmed_as_of(b.point_id, b.period, p_as_of) r) s;
  IF v_n <> upper(b.period) - lower(b.period) THEN
    RAISE EXCEPTION '確定値がそろっていない(%日分のうち%日分)', upper(b.period) - lower(b.period), v_n;
  END IF;
  IF (SELECT coalesce(sum(upper(v.valid * b.period) - lower(v.valid * b.period)), 0) FROM plan_version v WHERE v.plan_id = b.plan_id AND v.valid && b.period)
     <> upper(b.period) - lower(b.period) THEN
    RAISE EXCEPTION '単価が登録されていない日がある';
  END IF;
  IF b.market AND EXISTS (SELECT 1 FROM generate_series(lower(b.period), upper(b.period) - 1, interval '1 day') d
                          WHERE NOT EXISTS (SELECT 1 FROM market_price m WHERE m.use_date = d::date AND m.received_at <= p_as_of)) THEN
    RAISE EXCEPTION '市場価格がそろっていない';
  END IF;

  -- 基本料金: 単価の版ごとに日割り
  RETURN QUERY
  SELECT 'BASE', to_char(lower(s.seg),'MM/DD')||'から'||s.days||'日', s.days::numeric, round(s.base_fee * s.days / v_days, 2)
  FROM (SELECT v.base_fee, v.valid * b.period AS seg, upper(v.valid * b.period) - lower(v.valid * b.period) AS days
        FROM plan_version v WHERE v.plan_id = b.plan_id AND v.valid && b.period) s ORDER BY lower(s.seg);

  -- 電力量料金: 単価の版 × 時間帯ごとに集計し、段階の境目を日数で按分する。
  -- 途中で割ると端数が落ちて1銭ずれることがあるので、v_days 倍したまま計算し、最後に割る。
  -- 市場価格の分は段階によらず1回だけかかるので、最初の段階の明細に載せる
  RETURN QUERY
  WITH slot AS (
    SELECT r.use_date, u.no::int AS no, u.v FROM confirmed_as_of(b.point_id, b.period, p_as_of) r, unnest(r.kwh) WITH ORDINALITY u(v, no)
  ), usage AS (
    SELECT v.plan_version_id, t.slots, (upper(v.valid * b.period) - lower(v.valid * b.period))::numeric AS days,
           sum(s.v) AS kwh, sum(s.v * m.prices[s.no]) AS market_amount
    FROM plan_version v
    JOIN (SELECT DISTINCT pb.plan_version_id, pb.slots FROM price_band pb) t USING (plan_version_id)
    JOIN slot s ON v.valid @> s.use_date AND t.slots @> s.no
    LEFT JOIN LATERAL (SELECT mp.prices FROM market_price mp WHERE b.market AND mp.use_date = s.use_date AND mp.received_at <= p_as_of
                       ORDER BY mp.received_at DESC LIMIT 1) m ON true
    WHERE v.plan_id = b.plan_id AND v.valid && b.period
    GROUP BY 1, 2, 3
  ), band AS (
    SELECT u.plan_version_id, pb.slots, pb.tier, pb.price,
           CASE WHEN row_number() OVER (PARTITION BY u.plan_version_id, pb.slots ORDER BY pb.tier) = 1 THEN coalesce(u.market_amount, 0) ELSE 0 END AS market_amount,
           greatest(least(u.kwh * v_days, coalesce(upper(pb.tier) * u.days, u.kwh * v_days)) - lower(pb.tier) * u.days, 0) AS q
    FROM usage u JOIN price_band pb USING (plan_version_id, slots)
  )
  SELECT 'ENERGY', format('版%s コマ%s〜%s 段階%s〜 @%s', x.plan_version_id, lower(x.slots), upper(x.slots)-1, lower(x.tier), x.price), round(x.q / v_days, 3),
         round((x.q * x.price + x.market_amount * v_days) / v_days, 2)
  FROM band x WHERE x.q > 0 ORDER BY x.plan_version_id, x.slots, x.tier;

  -- 燃料費調整・再エネ賦課金: 使用日ではなく請求月の単価
  IF (SELECT count(*) FROM monthly_rate WHERE months @> b.bill_month) <> 2 THEN RAISE EXCEPTION '請求月の単価が登録されていない'; END IF;
  RETURN QUERY SELECT m.kind, '@'||m.price, v_kwh, CASE m.kind WHEN 'LEVY' THEN trunc(v_kwh * m.price) ELSE round(v_kwh * m.price, 2) END
  FROM monthly_rate m WHERE m.months @> b.bill_month ORDER BY m.kind;
END $$;

-- 計算に使う確定値(と市場価格)の版。日付の順に、届いた時刻を並べる
CREATE FUNCTION bill_inputs(p_period_id bigint, p_as_of timestamptz) RETURNS timestamptz[] LANGUAGE sql STABLE AS $$
  SELECT ARRAY(
    SELECT x.at FROM billing_period p JOIN contract c USING (contract_id) JOIN plan l USING (plan_id)
    CROSS JOIN LATERAL (
      (SELECT DISTINCT ON (r.use_date) 1 AS src, r.use_date, r.received_at AS at FROM reading_day r
       WHERE r.point_id = c.point_id AND r.use_date >= lower(p.period) AND r.use_date < upper(p.period) AND r.kind = 'CONFIRMED' AND r.received_at <= p_as_of
       ORDER BY r.use_date, r.received_at DESC)
      UNION ALL
      (SELECT DISTINCT ON (m.use_date) 2, m.use_date, m.received_at FROM market_price m
       WHERE l.market AND m.use_date >= lower(p.period) AND m.use_date < upper(p.period) AND m.received_at <= p_as_of
       ORDER BY m.use_date, m.received_at DESC)) x
    WHERE p.period_id = p_period_id ORDER BY x.src, x.use_date)
$$;

-- 請求した後に確定値か市場価格が訂正され、計算し直しが必要な期間。
-- 「as_of より後に届いたか」では比べない。計算中にまだ確定していなかった訂正は、届いた時刻が as_of より前でも
-- 計算に入っていないので、時刻の比較では永久に見つからない。実際に使った版と比べる
CREATE VIEW rebill_needed AS
SELECT b.period_id FROM (SELECT DISTINCT ON (period_id) period_id, inputs FROM bill ORDER BY period_id, version DESC) b
WHERE b.inputs IS DISTINCT FROM bill_inputs(b.period_id, 'infinity');

-- 請求の作成・再計算。使うデータも金額も前回と同じなら版を足さない。
-- データが変わっていれば金額が同じでも版を足す(足さないと、いつまでも再計算の対象に残る)
CREATE FUNCTION issue_bill(p_period_id bigint, p_as_of timestamptz) RETURNS numeric LANGUAGE plpgsql AS $$
DECLARE v_last bill; v_total numeric; v_ver int; v_lines jsonb; v_inputs timestamptz[];
BEGIN
  UPDATE contract SET revision = revision + 1 WHERE contract_id = (SELECT contract_id FROM billing_period WHERE period_id = p_period_id);
  SELECT * INTO v_last FROM bill WHERE period_id = p_period_id ORDER BY version DESC LIMIT 1;
  IF v_last.as_of > p_as_of THEN RAISE EXCEPTION '前回より古い時点では計算できない'; END IF;
  -- 合計・明細・使った版を1つの文で求める。文を分けると、間に確定した訂正で互いに食い違う
  SELECT floor(sum(l.amount)), jsonb_agg(to_jsonb(l) ORDER BY l.line_no), bill_inputs(p_period_id, p_as_of) INTO v_total, v_lines, v_inputs
  FROM calc_lines(p_period_id, p_as_of) WITH ORDINALITY l(kind, detail, qty, amount, line_no);
  IF v_last.total = v_total AND v_last.inputs = v_inputs THEN RETURN 0; END IF;
  v_ver := coalesce(v_last.version, 0) + 1;
  INSERT INTO bill (period_id, version, as_of, total, charge, inputs) VALUES (p_period_id, v_ver, p_as_of, v_total, v_total - coalesce(v_last.total, 0), v_inputs);
  INSERT INTO bill_line (period_id, version, line_no, kind, detail, qty, amount)
  SELECT p_period_id, v_ver, l.line_no, l.kind, l.detail, l.qty, l.amount FROM jsonb_to_recordset(v_lines) l(line_no int, kind text, detail text, qty numeric, amount numeric);
  RETURN v_total - coalesce(v_last.total, 0);
END $$;
