-- 30分値の持ち方の比較: 1コマ1行 と 1日1行の配列。1,000地点 × 60日 = 288万コマ
-- 使い方: 空のDBで psql -f bench_storage.sql
\set QUIET on
SET max_parallel_workers_per_gather = 0;
CREATE TABLE r_row (point_id bigint, slot_at timestamptz, received_at timestamptz, kwh numeric(8,3));
CREATE TABLE r_day (point_id bigint, use_date date, received_at timestamptz, kwh numeric(8,3)[]);
SELECT setseed(0.5) \g /dev/null
INSERT INTO r_day SELECT p, d::date, d + interval '1 day', a.v FROM generate_series('2026-04-01'::date,'2026-05-30','1 day') d, generate_series(1,1000) p, LATERAL (SELECT array_agg((random()+p*0+n*0)::numeric(8,3)) AS v FROM generate_series(1,48) n) a;
INSERT INTO r_row SELECT point_id, use_date + (no-1)*interval '30 minutes', received_at, v FROM r_day, unnest(kwh) WITH ORDINALITY u(v,no);
ALTER TABLE r_row ADD PRIMARY KEY (point_id, slot_at, received_at);
ALTER TABLE r_day ADD PRIMARY KEY (point_id, use_date, received_at);
VACUUM ANALYZE r_row; VACUUM ANALYZE r_day;
SELECT c AS tbl, pg_size_pretty(pg_relation_size(c::regclass)) AS heap, pg_size_pretty(pg_indexes_size(c::regclass)) AS idx, pg_size_pretty(pg_total_relation_size(c::regclass)) AS total FROM (VALUES ('r_row'),('r_day')) v(c);
\echo '1地点の1か月(1,440コマ)を合計'
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, TIMING OFF) SELECT sum(kwh) FROM r_row WHERE point_id=500::bigint AND slot_at >= '2026-04-11' AND slot_at < '2026-05-11';
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, TIMING OFF) SELECT sum(v) FROM r_day, unnest(kwh) v WHERE point_id=500::bigint AND use_date >= '2026-04-11' AND use_date < '2026-05-11';
\echo '全地点の1日を、コマごとに合計'
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, TIMING OFF) SELECT slot_at, sum(kwh) FROM r_row WHERE slot_at >= '2026-05-10' AND slot_at < '2026-05-11' GROUP BY 1;
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, TIMING OFF) SELECT no, sum(v) FROM r_day, unnest(kwh) WITH ORDINALITY u(v,no) WHERE use_date = '2026-05-10' GROUP BY 1;
\echo 'BRIN: 時刻順に届いた場合と、2% が30日遅れて届いた場合'
CREATE INDEX row_brin ON r_row USING brin (slot_at) WITH (pages_per_range=32);
CREATE TABLE r_late AS SELECT * FROM r_row ORDER BY slot_at + CASE WHEN hashint8(point_id*100000+extract(epoch FROM slot_at)::bigint/1800) % 50 = 0 THEN interval '30 days' ELSE interval '0' END, point_id;
CREATE INDEX late_brin ON r_late USING brin (slot_at) WITH (pages_per_range=32);
CREATE INDEX late_multi ON r_late USING brin (slot_at timestamptz_minmax_multi_ops) WITH (pages_per_range=32);
CREATE INDEX late_btree ON r_late (slot_at);
VACUUM ANALYZE r_late;
SELECT relname, pg_size_pretty(pg_relation_size(oid)) FROM pg_class WHERE relname IN ('row_brin','late_brin','late_multi','late_btree') ORDER BY 1;
SET enable_seqscan = off;
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, TIMING OFF) SELECT sum(kwh) FROM r_row WHERE slot_at >= '2026-05-10' AND slot_at < '2026-05-11';
BEGIN; DROP INDEX late_btree, late_multi;
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, TIMING OFF) SELECT sum(kwh) FROM r_late WHERE slot_at >= '2026-05-10' AND slot_at < '2026-05-11'; ROLLBACK;
BEGIN; DROP INDEX late_btree, late_brin;
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, TIMING OFF) SELECT sum(kwh) FROM r_late WHERE slot_at >= '2026-05-10' AND slot_at < '2026-05-11'; ROLLBACK;
BEGIN; DROP INDEX late_brin, late_multi;
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, TIMING OFF) SELECT sum(kwh) FROM r_late WHERE slot_at >= '2026-05-10' AND slot_at < '2026-05-11'; ROLLBACK;
