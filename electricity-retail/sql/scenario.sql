-- schema.sql を流した空のDBで実行する。期待と違えば例外で止まる。料金プランは架空
\set QUIET on
CREATE FUNCTION pg_temp.must_fail(q text, expect text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  BEGIN EXECUTE q; EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%'||expect||'%' THEN RETURN 'OK  '||SQLERRM; END IF;
    RAISE EXCEPTION '想定外のエラー: %', SQLERRM;
  END;
  RAISE EXCEPTION '通ってしまった: %', q;
END $$;
SELECT add_reading_partition(d::date) FROM generate_series('2026-03-01'::date,'2026-07-01','1 month') d \g /dev/null
INSERT INTO supply_point (point_no) VALUES ('0300000000000000000001'),('0300000000000000000002'),('0300000000000000000003');
INSERT INTO plan (name, market) VALUES ('段階制',false),('夜間割引',false),('市場連動',true);
-- 段階制は 2026-04-21 に単価改定
INSERT INTO plan_version (plan_id, valid, base_fee) VALUES (1,'[2025-01-01,2026-04-21)',900),(1,'[2026-04-21,)',960),(2,'[2025-01-01,)',1200),(3,'[2025-01-01,)',600);
INSERT INTO price_band VALUES
  (1,'[1,49)','[0,120)',30),(1,'[1,49)','[120,300)',36),(1,'[1,49)','[300,)',40),
  (2,'[1,49)','[0,120)',31),(2,'[1,49)','[120,300)',38),(2,'[1,49)','[300,)',42),
  (3,'[1,15)','[0,)',20),(3,'[15,49)','[0,)',40),(4,'[1,49)','[0,)',8);
INSERT INTO market_price SELECT d, '2026-03-01', array_fill(10::numeric, ARRAY[36]) || array_fill(25::numeric, ARRAY[12]) FROM generate_series('2026-04-11'::date,'2026-05-10','1 day') d;
INSERT INTO monthly_rate VALUES ('LEVY','[2025-05-01,2026-05-01)',3.98),('LEVY','[2026-05-01,2027-05-01)',4.18),('FUEL','[2026-01-01,2027-01-01)',-1.50);

\echo '--- 1. 切替の申込。完了通知が二度届いても、契約は1件'
INSERT INTO switch_request (request_id, point_id, customer, plan_id, start_on) VALUES ('SW-1',1,'見本 花子',1,'2026-04-11');
SELECT pg_temp.must_fail($$UPDATE switch_request SET status='METER_PENDING' WHERE request_id='SW-1'$$,'REQUESTED から METER_PENDING');
SELECT pg_temp.must_fail($$INSERT INTO switch_request (request_id, point_id, customer, plan_id, start_on) VALUES ('SW-2',1,'x',1,'2026-04-11')$$,'one_open_switch');
UPDATE switch_request SET status='MATCHING' WHERE request_id='SW-1';
SELECT activate_switch('SW-1') AS "契約", activate_switch('SW-1') AS "再送";
INSERT INTO contract (point_id,customer,plan_id,term) VALUES (2,'見本 二郎',2,'[2026-04-11,)'),(3,'見本 三郎',3,'[2026-04-11,)');

\echo '--- 2. 確定値がそろうまで請求しない。速報値では計算しない'
INSERT INTO billing_period (contract_id,bill_month,cycle,period) SELECT c,'2026-05-01','[2026-04-11,2026-05-11)','[2026-04-11,2026-05-11)' FROM generate_series(1,3) c;
INSERT INTO reading_day SELECT p, d, 'PRELIMINARY', d + interval '1 day', array_fill(0.25::numeric, ARRAY[48]) FROM generate_series(1,3) p, generate_series('2026-04-11'::date,'2026-05-10','1 day') d;
SELECT pg_temp.must_fail($$SELECT issue_bill(1,'2026-05-12')$$,'確定値がそろっていない(30日分のうち0日分)');
INSERT INTO reading_day SELECT p, d, 'CONFIRMED', d + interval '2 days', array_fill(0.25::numeric, ARRAY[48]) FROM generate_series(1,3) p, generate_series('2026-04-11'::date,'2026-05-10','1 day') d;

\echo '--- 3. 360kWh を、期間の途中の単価改定と、請求月の賦課金で計算する'
SELECT issue_bill(1,'2026-05-13') AS "段階制", issue_bill(2,'2026-05-13') AS "夜間割引", issue_bill(3,'2026-05-13') AS "市場連動";
SELECT kind, detail, qty, amount FROM bill_line WHERE period_id = 1 ORDER BY line_no;
-- 前半10日(120kWh, 段階の境目は 40/100)、後半20日(240kWh, 80/200)
DO $$ BEGIN
  ASSERT (SELECT total FROM bill WHERE period_id=1) = floor(300+640 + (40*30+60*36+20*40) + (80*31+120*38+40*42) - 540 + trunc(360*4.18));
  ASSERT (SELECT total FROM bill WHERE period_id=2) = floor(1200 + 105*20 + 255*40 - 540 + trunc(360*4.18));
  ASSERT (SELECT total FROM bill WHERE period_id=3) = floor(600 + 30*0.25*(36*18 + 12*33) - 540 + trunc(360*4.18));
END $$;

\echo '--- 4. 確定値の訂正。差額だけを請求し、前の計算も再現できる'
INSERT INTO reading_day VALUES (1,'2026-04-15','CONFIRMED','2026-05-20',array_fill(0.05::numeric, ARRAY[48]));
SELECT * FROM rebill_needed;
SELECT issue_bill(1,'2026-05-21') AS "差額", issue_bill(1,'2026-05-22') AS "もう一度";
SELECT version, as_of::date, total, charge FROM bill WHERE period_id = 1 ORDER BY 1;
DO $$ BEGIN
  ASSERT (SELECT sum(charge) FROM bill WHERE period_id=1) = (SELECT total FROM bill WHERE period_id=1 AND version=2);
  ASSERT (SELECT floor(sum(amount)) FROM calc_lines(1,'2026-05-13')) = (SELECT total FROM bill WHERE period_id=1 AND version=1);
  ASSERT NOT EXISTS (SELECT FROM rebill_needed);
END $$;

-- 夜間から夜間への付け替えは金額が変わらない。0円の版を足して、対象から外す
INSERT INTO reading_day VALUES (2,'2026-04-15','CONFIRMED','2026-05-20',ARRAY[0.5,0]::numeric[] || array_fill(0.25::numeric, ARRAY[46]));
SELECT issue_bill(2,'2026-05-21') AS "金額の変わらない訂正";
DO $$ BEGIN ASSERT NOT EXISTS (SELECT FROM rebill_needed) AND (SELECT count(*) FROM bill WHERE period_id=2) = 2; END $$;

\echo '--- 5. 市場価格の訂正。市場連動の契約だけが再計算の対象になる'
INSERT INTO market_price VALUES ('2026-04-15','2026-05-25',array_fill(50::numeric, ARRAY[48]));
SELECT * FROM rebill_needed;
DO $$ BEGIN ASSERT (SELECT array_agg(period_id) FROM rebill_needed) = ARRAY[3]::bigint[]; END $$;
-- 訂正が届く前の時点で何度計算しても、版は増えない
SELECT issue_bill(3,'2026-05-24') AS "訂正の前の時点", issue_bill(3,'2026-05-24') AS "もう一度", issue_bill(3,'2026-05-26') AS "差額";
-- 0.25kWh × (36コマ × 40円 + 12コマ × 25円) = 435円
DO $$ BEGIN ASSERT (SELECT array_agg(charge ORDER BY version) FROM bill WHERE period_id=3) = ARRAY[9394,435]::numeric[] AND NOT EXISTS (SELECT FROM rebill_needed); END $$;

\echo '--- 6. 拒否されるべき操作'
SELECT pg_temp.must_fail(q,e) AS "結果" FROM (VALUES
 ($$INSERT INTO contract (point_id,customer,plan_id,term) VALUES (1,'x',1,'[2026-06-01,)')$$,'one_contract_per_point'),
 ($$UPDATE switch_request SET status='CANCELLED' WHERE request_id='SW-1'$$,'ACTIVE から CANCELLED'),
 ($$INSERT INTO billing_period (contract_id,bill_month,cycle,period) VALUES (1,'2026-06-01','[2026-05-10,2026-06-10)','[2026-05-10,2026-06-10)')$$,'period_no_overlap'),
 ($$INSERT INTO reading_day VALUES (1,'2026-04-15','CONFIRMED','2026-06-01',array_fill(1::numeric,ARRAY[47]))$$,'slots_48'),
 ($$INSERT INTO reading_day VALUES (1,'2026-04-15','CONFIRMED','2026-06-01',array_fill(1::numeric,ARRAY[47])||NULL::numeric)$$,'confirmed_complete'),
 ($$TRUNCATE bill_line CASCADE$$,'追記のみ'),
 ($$UPDATE reading_day SET kwh = array_fill(0::numeric,ARRAY[48])$$,'追記のみ'),
 ($$SELECT issue_bill(1,'2026-05-01')$$,'前回より古い'),
 ($$INSERT INTO supply_point (point_no) VALUES ('123')$$,'supply_point_point_no_check')
) v(q,e);
\echo '=== すべて期待どおり'
