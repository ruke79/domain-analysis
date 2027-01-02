-- schema.sql を流した空のDBで実行する。期待と違えば例外で止まる
\set QUIET on
CREATE FUNCTION pg_temp.must_fail(q text, expect text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  BEGIN EXECUTE q; EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%'||expect||'%' THEN RETURN 'OK  '||SQLERRM; END IF;
    RAISE EXCEPTION '想定外のエラー: %', SQLERRM;
  END;
  RAISE EXCEPTION '通ってしまった: %', q;
END $$;
INSERT INTO client (name) VALUES ('見本製作所');
INSERT INTO workplace (client_id, name) VALUES (1,'本社'),(1,'工場');
INSERT INTO org_unit (workplace_id, name) VALUES (1,'経理課'),(1,'総務課'),(2,'検査課');
INSERT INTO worker (name, birth_date) VALUES ('派遣 一郎','1990-05-01'),('派遣 二子','1964-07-01'),('派遣 三郎','1985-01-01');
INSERT INTO employment (worker_id, term, indefinite) VALUES
  (1,'[2020-01-01,2035-01-01)',false),(2,'[2020-01-01,2035-01-01)',false),
  (3,'[2020-01-01,2025-01-01)',false),(3,'[2025-01-01,)',true);

\echo '--- 1. 抵触日は3年目の最終日の翌日。空白が3か月以内なら続きとみなす'
SELECT t AS "派遣した期間", l.started_on AS "起算日", l.limit_date AS "抵触日"
FROM (VALUES (ARRAY['[2023-01-01,2023-07-01)']::daterange[]),
             (ARRAY['[2023-01-01,2023-04-01)','[2023-07-01,2023-10-01)']::daterange[]),
             (ARRAY['[2023-01-01,2023-04-01)','[2023-07-02,2023-10-01)']::daterange[])) v(t), LATERAL limit_streaks(t) l;
DO $$ BEGIN
  ASSERT (SELECT limit_date FROM limit_streaks(ARRAY['[2023-01-01,2023-07-01)']::daterange[])) = '2026-01-01';
  ASSERT (SELECT count(*) FROM limit_streaks(ARRAY['[2023-01-01,2023-04-01)','[2023-07-01,2023-10-01)']::daterange[])) = 1;
  ASSERT (SELECT count(*) FROM limit_streaks(ARRAY['[2023-01-01,2023-04-01)','[2023-07-02,2023-10-01)']::daterange[])) = 2;
END $$;

\echo '--- 2. 通知の前には契約できない。自社の開始日ではなく、通知された抵触日で決まる'
SELECT pg_temp.must_fail($$SELECT conclude_contract('K-1',1,'2026-01-01','2024-03-02','2024-03-01')$$,'通知を受けていない');
-- 本社は他社から 2023-01-01 に受け入れを始めていた
SELECT conclude_contract('K-2',1,'2026-01-01','2024-03-01','2024-03-10') AS c1, conclude_contract('K-3',2,'2027-04-01','2024-03-01','2024-03-10') AS c2 \gset
SELECT assign_worker(1,1,1,'[2024-04-01,2026-01-01)',2500,1700) AS "派遣1";
SELECT pg_temp.must_fail($$SELECT assign_worker(1,1,1,'[2026-01-01,2026-04-01)',2500,1700)$$,'事業所単位の抵触日 2026-01-01');

\echo '--- 3. 意見聴取で事業所単位は延びるが、個人単位は延びない'
SELECT pg_temp.must_fail(q,e) FROM (VALUES
 ($$INSERT INTO opinion_hearing (workplace_id,current_limit,new_limit,heard_on,opinion_from,objected) VALUES (1,'2026-01-01','2029-01-01','2025-12-02','UNION',false)$$,'hearing_deadline'),
 ($$INSERT INTO opinion_hearing (workplace_id,current_limit,new_limit,heard_on,opinion_from,objected) VALUES (1,'2026-01-01','2029-01-02','2025-11-01','UNION',false)$$,'extension_max')) v(q,e);
INSERT INTO opinion_hearing (workplace_id,current_limit,new_limit,heard_on,opinion_from,objected,explained_on)
VALUES (1,'2026-01-01','2029-01-01','2025-12-01','UNION',true,'2025-12-20');
SELECT conclude_contract('K-4',1,'2029-01-01','2025-12-21','2025-12-22') AS c3 \gset
SELECT last_workable_day(1,1,'2026-01-01') AS "経理課で働ける最終日", last_workable_day(1,2,'2027-04-01') AS "総務課へ移った場合";
SELECT pg_temp.must_fail($$SELECT assign_worker(3,1,1,'[2026-01-01,2027-04-02)',2500,1700)$$,'個人単位の抵触日 2027-04-01');
SELECT assign_worker(3,1,1,'[2026-01-01,2027-04-01)',2600,1750) AS "抵触日の前日まで", assign_worker(3,1,2,'[2027-04-01,2028-04-01)',2600,1750) AS "別の課";
DO $$ BEGIN ASSERT last_workable_day(1,1,'2026-01-01') = '2027-03-31' AND last_workable_day(1,2,'2027-04-01') = '2028-12-31'; END $$;

\echo '--- 4. 人による例外は、途中から効くことがある'
-- 二子は 2024-07-01 に60歳。三郎は 2025-01-01 から無期雇用
SELECT assign_worker(2,2,3,'[2024-04-01,2030-04-01)',2400,1600) AS "60歳をまたぐ6年", assign_worker(2,3,3,'[2024-04-01,2030-04-01)',2400,1600) AS "無期転換をまたぐ6年";
SELECT w.name, counted_terms(a) AS "制限の対象になる期間" FROM assignment a JOIN worker w USING (worker_id) WHERE org_unit_id = 3 ORDER BY 1;
DO $$ BEGIN
  ASSERT (SELECT counted_terms(a) FROM assignment a WHERE worker_id=2) = '{[2024-04-01,2024-07-01)}';
  ASSERT (SELECT counted_terms(a) FROM assignment a WHERE worker_id=3) = '{[2024-04-01,2025-01-01)}';
  ASSERT NOT EXISTS (SELECT FROM limit_violation);
END $$;

\echo '--- 5. 契約の後で前提が崩れたら、点検に挙がる'
BEGIN;
UPDATE employment SET indefinite = false WHERE worker_id = 3;
SELECT * FROM limit_violation ORDER BY 1;
DO $$ BEGIN ASSERT (SELECT count(*) FROM limit_violation) = 2; END $$;
ROLLBACK;

\echo '--- 6. 月次の請求とマージン率'
INSERT INTO work_record SELECT 1, d, 480, '派遣先 責任者' FROM generate_series('2024-04-01'::date,'2024-04-30','1 day') d WHERE extract(isodow FROM d) < 6;
SELECT month, minutes/60 AS "時間", billed AS "派遣料金", paid AS "賃金", round(100.0*(billed-paid)/billed,1) AS "マージン率%" FROM monthly_billing;
DO $$ BEGIN ASSERT (SELECT (billed,paid) = (440000,299200) FROM monthly_billing); END $$;

\echo '--- 7. 契約の依頼を送り直しても、契約も通知も増えない'
SELECT conclude_contract('K-4',1,'2029-01-01','2025-12-21','2025-12-22') = :c3 AS "同じ契約";
DO $$ BEGIN ASSERT (SELECT count(*) FROM individual_contract) = 3 AND (SELECT count(*) FROM limit_notice) = 3; END $$;

\echo '--- 8. 拒否されるべき操作'
SELECT pg_temp.must_fail(q,e) AS "結果" FROM (VALUES
 ($$SELECT conclude_contract('K-4',1,'2029-01-02','2025-12-21','2025-12-22')$$,'individual_contract_contract_no_key'),
 ($$SELECT assign_worker(3,1,1,'[2026-02-01,2026-03-01)',2500,1700)$$,'assignment_no_overlap'),
 ($$SELECT assign_worker(2,1,3,'[2034-12-01,2035-02-01)',2500,1700)$$,'雇用契約の期間外'),
 ($$SELECT assign_worker(2,1,3,'[2024-04-01,2024-05-01)',2500,1700,'PROJECT',NULL)$$,'assignment_check'),
 ($$SELECT assign_worker(2,1,1,'[2024-04-01,2024-05-01)',2500,1700)$$,'契約した事業所の'),
 ($$INSERT INTO work_record VALUES (1,'2026-01-01',480,'x')$$,'派遣期間外')
) v(q,e);
\echo '=== すべて期待どおり'
