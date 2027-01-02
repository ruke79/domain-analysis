-- schema.sql を流した空のDBで実行する。期待と違えば例外で止まる。コード・点数・ルールはすべて架空
\set QUIET on
CREATE FUNCTION pg_temp.must_fail(q text, expect text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  BEGIN EXECUTE q; EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%'||expect||'%' THEN RETURN 'OK  '||SQLERRM; END IF;
    RAISE EXCEPTION '想定外のエラー: %', SQLERRM;
  END;
  RAISE EXCEPTION '通ってしまった: %', q;
END $$;
INSERT INTO item VALUES ('S01','SI','見本診察料'),('S02','SI','見本管理料'),('S03','SI','見本指導料'),('S04','SI','見本検査'),
  ('S05','SI','見本高度検査'),('S06','SI','見本小児加算'),('S07','SI','見本初回導入'),('M01','IY','見本薬');
-- 2026-06-01 に改定
INSERT INTO item_version (item_code, valid, points, priority) VALUES
  ('S01','[2024-06-01,2026-06-01)',290,10),('S01','[2026-06-01,)',300,10),
  ('S02','[2024-06-01,)',225,20),('S03','[2024-06-01,)',250,30),('S04','[2024-06-01,)',100,100),('S07','[2024-06-01,)',500,100),
  ('M01','[2024-06-01,2026-04-01)',12,100),('M01','[2026-04-01,)',11,100);
INSERT INTO item_version (item_code, valid, points, standard_code) VALUES ('S05','[2024-06-01,)',800,'STD-A');
INSERT INTO item_version (item_code, valid, points, max_age) VALUES ('S06','[2024-06-01,)',75,5);
INSERT INTO facility_standard VALUES ('STD-A','[2026-06-01,)');
INSERT INTO exclusive_rule (item_a,item_b,scope,valid) VALUES ('S02','S03','MONTH','[2024-06-01,)');
INSERT INTO frequency_rule (item_code,unit,max_count,valid) VALUES ('S04','MONTH',2,'[2024-06-01,)'),('S02','MONTH',1,'[2024-06-01,)'),('S07','LIFETIME',1,'[2024-06-01,)');
INSERT INTO indication VALUES ('S04','D100');
INSERT INTO patient (birth_date) VALUES ('1980-01-01'),('2022-03-01');
INSERT INTO coverage (patient_id,insurer_no,share_pct,valid) VALUES (1,'I-1',30,'[2024-01-01,)'),(2,'I-1',20,'[2024-01-01,)');
INSERT INTO diagnosis VALUES (1,'D100','[2026-05-10,)');

\echo '--- 1. 実施したことと、算定できることは違う'
INSERT INTO act (patient_id,performed_on,item_code,qty) VALUES
  (1,'2026-05-10','S01',1),(1,'2026-05-10','S03',1),(1,'2026-05-10','S04',1),(1,'2026-05-20','S01',1),(1,'2026-05-20','S02',1),
  (1,'2026-05-20','S04',2),(1,'2026-05-20','S05',1),(1,'2026-05-20','S06',1),(1,'2026-05-20','S07',1),(1,'2026-05-20','M01',14);
SELECT open_claim(1,1,'2026-05-01') AS c1 \gset
SELECT a.performed_on, i.name, l.points, l.claimed_qty AS "算定", l.dropped_qty AS "除外", l.reason
FROM claim_line l JOIN act a USING (act_id) JOIN item i USING (item_code) ORDER BY a.act_id;
DO $$ BEGIN ASSERT (SELECT claimed_points FROM claim_status) = 290*2 + 225 + 100*2 + 500 + 11*14; END $$;

\echo '--- 2. 改定後に再請求しても、診療した日の点数で計算される'
SELECT submit_claim(:c1,'2026-06-08') \g /dev/null
INSERT INTO review_result (claim_id,outcome,points,reason,notified_on) VALUES (:c1,'RETURNED',0,'資格の誤り','2026-07-05');
SELECT reopen_claim(:c1) AS c2 \gset
SELECT submit_claim(:c2,'2026-08-08') \g /dev/null
SELECT claim_id, status, claimed_points FROM claim_status ORDER BY 1;
DO $$ BEGIN ASSERT (SELECT count(DISTINCT claimed_points) FROM claim_status) = 1; END $$;

\echo '--- 3. 一生に1回の項目は、返戻された請求を数えず、有効な請求だけを数える'
INSERT INTO act (patient_id,performed_on,item_code,qty) VALUES (1,'2026-06-10','S01',1),(1,'2026-06-10','S05',1),(1,'2026-06-10','S07',1);
SELECT open_claim(1,1,'2026-06-01') AS c3 \gset
SELECT i.name, l.points, l.claimed_qty AS "算定", l.reason FROM claim_line l JOIN act a USING (act_id) JOIN item i USING (item_code) WHERE claim_id = :c3 ORDER BY act_id;
DO $$ BEGIN ASSERT (SELECT claimed_points FROM claim_status WHERE service_month='2026-06-01') = 1100; END $$;

\echo '--- 4. 査定と再審査。提出した請求は変えず、増減を追記する'
INSERT INTO review_result (claim_id,act_id,outcome,points,reason,notified_on) VALUES (:c2,6,'REDUCED',-100,'過剰','2026-09-05'),(:c2,6,'RESTORED',100,'再審査','2026-11-05');
INSERT INTO review_result (claim_id,act_id,outcome,points,reason,notified_on) VALUES (:c2,9,'REDUCED',-500,'適応外','2026-09-05');
SELECT claim_id, status, claimed_points AS "請求", adjusted_points AS "増減", claimed_points + adjusted_points AS "確定" FROM claim_status ORDER BY 1;

\echo '--- 5. 傷病名の漏れは、算定を止めずに知らせる'
INSERT INTO act (patient_id,performed_on,item_code,qty) VALUES (2,'2026-06-15','S01',1),(2,'2026-06-15','S04',1),(2,'2026-06-15','S06',1);
SELECT open_claim(2,2,'2026-06-01') AS c4 \gset
SELECT * FROM missing_indication;
DO $$ BEGIN ASSERT (SELECT count(*) FROM missing_indication) = 1; END $$;

\echo '--- 6. 負担の内訳(4,750円)。公費の上限で患者負担が決まる'
SELECT * FROM split_charge(:c4);
SELECT settle_copay(2,'2026-06-01') AS "窓口で受領";
INSERT INTO subsidy VALUES (2,1,'P-1',600,'[2026-06-01,)'),(2,2,'P-2',200,'[2026-06-01,)');
SELECT * FROM split_charge(:c4);
SELECT settle_copay(2,'2026-06-01') AS "公費が後から分かった", settle_copay(2,'2026-06-01') AS "もう一度実行";
DO $$ BEGIN ASSERT (SELECT array_agg(amount ORDER BY entry_id) FROM copay_entry) = ARRAY[950,-750]::numeric[]; END $$;

\echo '--- 7. 月の途中で保険が変わっても、同じ月の背反は請求をまたいで見る'
INSERT INTO patient (birth_date) VALUES ('1980-01-01');
INSERT INTO coverage (patient_id,insurer_no,share_pct,valid) VALUES (3,'I-1',30,'[2024-01-01,2026-07-16)'),(3,'I-2',30,'[2026-07-16,)');
INSERT INTO act (patient_id,performed_on,item_code,qty) VALUES (3,'2026-07-05','S02',1),(3,'2026-07-20','S03',1),(3,'2026-07-20','S01',1);
SELECT open_claim(3,coverage_id,'2026-07-01') FROM coverage WHERE patient_id = 3 ORDER BY coverage_id \g /dev/null
SELECT g.insurer_no, a.performed_on, a.item_code, l.claimed_qty AS "算定", l.reason FROM claim_line l JOIN claim USING (claim_id) JOIN coverage g USING (coverage_id) JOIN act a USING (act_id)
WHERE a.patient_id = 3 ORDER BY a.act_id;
DO $$ BEGIN ASSERT (SELECT array_agg(claimed_qty ORDER BY act_id) FROM claim_line JOIN act USING (act_id) WHERE patient_id = 3) = ARRAY[1,0,1]; END $$;

\echo '--- 8. 同じ査定の通知を二度取り込んでも、減点は1回'
INSERT INTO review_result (claim_id,act_id,outcome,points,reason,notified_on) VALUES (:c2,9,'REDUCED',-500,'適応外','2026-09-05') ON CONFLICT DO NOTHING;
DO $$ BEGIN ASSERT (SELECT adjusted_points FROM claim_status WHERE claim_id = 2) = -500; END $$;

\echo '--- 9. 拒否されるべき操作'
SELECT pg_temp.must_fail(q,e) AS "結果" FROM (VALUES
 ($$SELECT calculate_claim(1)$$,'提出済み'),
 ($$UPDATE claim SET service_month='2026-07-01' WHERE claim_id=1$$,'提出済み'),
 ($$SELECT open_claim(1,1,'2026-05-01')$$,'claim_first_only'),
 ($$SELECT reopen_claim(2)$$,'返戻されていない'),
 ($$INSERT INTO item_version (item_code,valid,points) VALUES ('S01','[2026-05-01,2026-07-01)',1)$$,'item_version_no_overlap'),
 ($$INSERT INTO exclusive_rule (item_a,item_b,scope,valid) VALUES ('S03','S02','MONTH','[2024-06-01,)')$$,'exclusive_rule_check'),
 ($$TRUNCATE review_result CASCADE$$,'追記のみ'),
 ($$DELETE FROM act$$,'追記のみ'),
 ($$INSERT INTO act (patient_id,performed_on,item_code,qty,cancels) VALUES (1,'2026-05-10','S01',2,1)$$,'同じ内容')
) v(q,e);
\echo '=== すべて期待どおり'
