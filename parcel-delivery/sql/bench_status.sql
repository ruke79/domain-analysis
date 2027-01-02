-- 現在の状態の求め方: 写し(parcel_status) と 毎回 scan_event から求める方法。20万個 × 5回 = 100万件
-- 使い方: schema.sql を流した空のDBで psql -f bench_status.sql
\set QUIET on
SET max_parallel_workers_per_gather = 0;
INSERT INTO terms_version (valid,unattended_ok,max_compensation,notice_days) VALUES ('[2020-01-01,)',true,300000,14);
INSERT INTO device (name) SELECT 'd'||g FROM generate_series(1,100) g;
INSERT INTO driver (name) SELECT 'r'||g FROM generate_series(1,1000) g;
ALTER TABLE parcel DISABLE TRIGGER set_terms;
INSERT INTO parcel (tracking_no,contracted_on,terms_id,declared_value) SELECT lpad(g::text,12,'0'),'2026-01-01',1,0 FROM generate_series(1,200000) g;
CREATE TEMP TABLE ev AS SELECT 1+(g%100) AS device_id, g::bigint AS device_seq, 1+(p%200000)::bigint AS parcel_id, k, p%1000+1 AS driver_id,
  '2026-01-01'::timestamptz + k*interval '6 hours' + (p%3600)*interval '1 second' AS at, random() AS o
  FROM (SELECT row_number() OVER () AS g, p, k FROM generate_series(1,200000) p, generate_series(0,4) k) x;
\timing on
\echo '取り込み(届く順は無作為)'
INSERT INTO scan_event (device_id,device_seq,parcel_id,kind,method,driver_id,occurred_at)
SELECT device_id, device_seq, parcel_id, (ARRAY['ACCEPTED','DEPARTED','ARRIVED','OUT_FOR_DELIVERY','DELIVERED'])[k+1], CASE WHEN k=4 AND parcel_id%10<>0 THEN 'IN_PERSON' END, driver_id, at
FROM (SELECT * FROM ev WHERE NOT (k=4 AND parcel_id%10=0) ORDER BY o) x;
\timing off
VACUUM ANALYZE scan_event; VACUUM ANALYZE parcel_status;
SELECT count(*) AS mismatch FROM status_mismatch;
SELECT n_tup_upd, n_tup_hot_upd FROM pg_stat_user_tables WHERE relname='parcel_status';
SELECT pg_size_pretty(pg_total_relation_size('scan_event')) AS events, pg_size_pretty(pg_total_relation_size('parcel_status')) AS status;
\echo '1個の状態'
EXPLAIN (ANALYZE,BUFFERS,COSTS OFF,TIMING OFF) SELECT * FROM parcel_status WHERE parcel_id = 777;
EXPLAIN (ANALYZE,BUFFERS,COSTS OFF,TIMING OFF) SELECT * FROM scan_event WHERE parcel_id = 777 ORDER BY occurred_at DESC LIMIT 1;
\echo '持ち出し中の荷物の数(全体)'
EXPLAIN (ANALYZE,BUFFERS,COSTS OFF,TIMING OFF) SELECT count(*) FROM parcel_status WHERE kind='OUT_FOR_DELIVERY';
EXPLAIN (ANALYZE,BUFFERS,COSTS OFF,TIMING OFF) SELECT count(*) FROM (SELECT DISTINCT ON (parcel_id) kind FROM scan_event ORDER BY parcel_id, occurred_at DESC, device_id DESC, device_seq DESC) x WHERE kind='OUT_FOR_DELIVERY';
\echo '写しを保つ費用: トリガーなしの取り込み'
ALTER TABLE scan_event DISABLE TRIGGER no_truncate; TRUNCATE scan_event, parcel_status; ALTER TABLE scan_event ENABLE TRIGGER no_truncate; ALTER TABLE scan_event DISABLE TRIGGER project_status;
\timing on
INSERT INTO scan_event (device_id,device_seq,parcel_id,kind,method,driver_id,occurred_at)
SELECT device_id, device_seq, parcel_id, (ARRAY['ACCEPTED','DEPARTED','ARRIVED','OUT_FOR_DELIVERY','DELIVERED'])[k+1], CASE WHEN k=4 AND parcel_id%10<>0 THEN 'IN_PERSON' END, driver_id, at
FROM (SELECT * FROM ev WHERE NOT (k=4 AND parcel_id%10=0) ORDER BY o) x;
