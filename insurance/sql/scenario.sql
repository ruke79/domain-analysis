-- schema.sql を流した空のDBで実行する。期待と違えば例外で止まる
\set rates sample_rates.sql
SET timezone = 'Asia/Tokyo';
\set QUIET on
INSERT INTO party (name_kanji, name_kana) VALUES ('見本 太郎','ミホン タロウ');
INSERT INTO agency (agency_code, name) VALUES ('A001','見本代理店');
\ir :rates
SELECT issue_policy('P-0001', 1, 1, '2026-04-01 16:00', 20, 0, 'MONTHLY', 1,
  '{"registration_no":"見本300あ1111","driver_age_cond":26,"usage_type":"LEISURE","vehicle_insured":1500000,"vehicle_deductible":50000}',
  'agent01', p_recorded_at => '2026-03-20 10:00') \g /dev/null
INSERT INTO premium_receipt (policy_id, received_at, amount) VALUES (1,'2026-03-25 12:00',52000);

-- 6/10 に納車、6/18 に事故、6/25 に車両入替を記録(効力は 6/10 へ遡る)
INSERT INTO accident (accident_no, policy_id, occurred_at, reported_at)
VALUES ('C-0001',1,'2026-06-18 08:30','2026-06-19 09:00');
SELECT endorse_policy(1,'ENDORSE','2026-06-10 00:00','{"registration_no":"見本300あ2222","vehicle_insured":2500000}',
                      '車両入替','agent01','uw01', p_recorded_at => '2026-06-25 14:00') \g /dev/null

\echo '--- 1. 同じ事故日でも、いつの記録で見るかで契約車両が変わる'
SELECT k AS "記録時点", registration_no, vehicle_insured
FROM (VALUES ('2026-06-22 00:00'::timestamptz),('2026-06-30 00:00')) q(k),
     LATERAL policy_as_of(1,'2026-06-18 08:30',k);
DO $$ BEGIN
  ASSERT (SELECT registration_no FROM policy_as_of(1,'2026-06-18 08:30','2026-06-22')) = '見本300あ1111';
  ASSERT (SELECT registration_no FROM policy_as_of(1,'2026-06-18 08:30','2026-06-30')) = '見本300あ2222';
  ASSERT (SELECT registration_no FROM policy_as_of(1,'2026-06-05','2026-06-30')) = '見本300あ1111';
END $$;

\echo '--- 2. 後続の異動がある状態で遡及訂正しても、後続の異動は消えない'
SELECT endorse_policy(1,'ENDORSE','2026-08-01 00:00','{"driver_age_cond":35}','年齢条件変更','agent01',
                      p_recorded_at => '2026-07-20 10:00') \g /dev/null
SELECT endorse_policy(1,'CORRECT','2026-07-01 00:00','{"usage_type":"COMMUTE"}','使用目的の訂正','agent01','uw01',
                      p_recorded_at => '2026-08-05 10:00') \g /dev/null
SELECT lower(valid_period)::date AS "有効から", upper(valid_period)::date AS "有効まで",
       registration_no, driver_age_cond, usage_type
FROM policy_version WHERE policy_id = 1 AND upper_inf(recorded_period) ORDER BY 1;
DO $$ BEGIN
  ASSERT (SELECT (driver_age_cond, usage_type) = (26,'COMMUTE') FROM policy_as_of(1,'2026-07-15','2026-09-01'));
  ASSERT (SELECT (driver_age_cond, usage_type) = (35,'COMMUTE') FROM policy_as_of(1,'2026-08-15','2026-09-01'));
  -- 現在の記録は保険期間を隙間なく覆う
  ASSERT (SELECT range_agg(valid_period) = tstzmultirange((SELECT insurance_period FROM policy WHERE policy_id=1))
          FROM policy_version WHERE policy_id=1 AND upper_inf(recorded_period));
END $$;

\echo '--- 3. 事故後に記録され、効力が事故前へ遡る処理'
SELECT accident_no, occurred_at::date, effective_at::date, recorded_at::date, reason, approved_by FROM after_loss_review;
DO $$ BEGIN ASSERT (SELECT count(*) FROM after_loss_review) = 1; END $$;

\echo '--- 4. 旧い記録で査定した支払は、再確認の対象に挙がる'
INSERT INTO claim (accident_id, coverage_code, claimant_id, docs_completed_at, due_date)
VALUES (1,'VEHICLE',1,'2026-06-20 10:00','2026-07-19');
INSERT INTO reserve_movement (claim_id, delta, reason, moved_at, booking_month) VALUES (1,300000,'OPEN','2026-06-19 09:30','2026-06-01');
INSERT INTO assessment (claim_id, applied_version_id, known_at, decision, amount, assessed_by, approved_by)
SELECT 1, version_id, '2026-06-22','PAY',250000,'adj01','adj09' FROM policy_as_of(1,'2026-06-18 08:30','2026-06-22');
INSERT INTO claim_payment (assessment_id, amount, paid_at, booking_month) VALUES (1,250000,'2026-06-23 10:00','2026-06-01');
INSERT INTO reserve_movement (claim_id, delta, reason, moved_at, booking_month) VALUES
  (1,-250000,'PAID','2026-06-23 10:00','2026-06-01'), (1,-50000,'CLOSE','2026-06-23 10:05','2026-06-01');
SELECT * FROM assessment_to_recheck;
DO $$ BEGIN
  ASSERT (SELECT count(*) FROM assessment_to_recheck) = 1;
  ASSERT (SELECT balance FROM outstanding_reserve WHERE claim_id=1) = 0;
END $$;

\echo '--- 5. 拒否されるべき操作'
CREATE FUNCTION pg_temp.must_fail(q text, expect text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  BEGIN EXECUTE q; EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%'||expect||'%' THEN RETURN 'OK  '||SQLERRM; END IF;
    RAISE EXCEPTION '想定外のエラー: %', SQLERRM;
  END;
  RAISE EXCEPTION '通ってしまった: %', q;
END $$;
INSERT INTO closing_period VALUES ('2026-06-01','2026-07-05 20:00');
SELECT pg_temp.must_fail(q,e) AS "結果" FROM (VALUES
 ($$INSERT INTO policy_version (policy_id,valid_period,recorded_period,registration_no,driver_age_cond,usage_type,annual_premium,created_by_txn)
    VALUES (1,tstzrange('2026-09-01','2026-10-01'),tstzrange('2026-09-01',NULL),'x',0,'LEISURE',0,1)$$,'policy_version_no_overlap'),
 ($$UPDATE policy_version SET registration_no='x' WHERE version_id=1$$,'記録期間を閉じる以外'),
 ($$DELETE FROM policy_transaction$$,'追記のみ'),
 ($$SELECT endorse_policy(1,'ENDORSE','2026-06-01','{"driver_age_cond":0}','遡及','agent01',p_recorded_at=>'2026-09-01')$$,'承認者が必要'),
 ($$SELECT endorse_policy(1,'CORRECT','2026-06-01','{"driver_age_cond":0}','遡及','uw01','uw01',p_recorded_at=>'2026-09-01')$$,'policy_transaction_check'),
 ($$SELECT endorse_policy(1,'ENDORSE','2026-10-01','{"policy_id":9}','不正','agent01',p_recorded_at=>'2026-09-01')$$,'変更できない項目'),
 ($$INSERT INTO claim_payment (assessment_id,amount,paid_at,booking_month) VALUES (1,-1000,'2026-07-10','2026-06-01')$$,'締め済み'),
 ($$SELECT endorse_policy(1,'ENDORSE','2026-10-01','{"driver_age_cond":99}','不正','agent01',p_recorded_at=>'2026-09-01')$$,'料率表に該当がない'),
 ($$INSERT INTO premium_rule VALUES ('BAD','MONTHLY','DAILY',10)$$,'premium_rule_check'),
 ($$INSERT INTO short_rate VALUES (NULL,2,0.100)$$,'short_rate_check')
) v(q,e);

\echo '--- 6. 解約すると、解約日以後は有効な版がなくなる(解約前は残る)'
SELECT endorse_policy(1,'CANCEL','2026-12-01 16:00','{}','解約','agent01',p_recorded_at=>'2026-11-20 10:00') \g /dev/null
DO $$ BEGIN
  ASSERT NOT EXISTS (SELECT FROM policy_as_of(1,'2026-12-10','2026-12-20'));
  ASSERT EXISTS (SELECT FROM policy_as_of(1,'2026-11-30','2026-12-20'));
  ASSERT EXISTS (SELECT FROM policy_as_of(1,'2026-12-10','2026-11-01'));
END $$;

\echo '--- 7. 等級: 20等級・3等級ダウン1件の後、無事故が続いた場合'
WITH RECURSIVE y AS (
  SELECT 0 AS n, 20 AS grade, 0 AS term
  UNION ALL
  SELECT n+1, g.grade, g.accident_term FROM y, LATERAL next_grade(y.grade, y.term, CASE WHEN n=0 THEN 1 ELSE 0 END, 0) g WHERE n < 4
) SELECT n AS "年", grade AS "等級", term AS "事故有係数適用期間" FROM y;
DO $$ BEGIN
  ASSERT (SELECT (grade,accident_term) = (17,3) FROM next_grade(20,0,1,0));
  ASSERT (SELECT (grade,accident_term) = (20,0) FROM next_grade(20,0,0,0));
  ASSERT (SELECT (grade,accident_term) = (1,6) FROM next_grade(4,6,2,0));
END $$;

\echo '--- 8. 契約1の計上履歴(月割)'
SELECT t.recorded_at::date AS "記録日", t.effective_at::date AS "効力発生日", t.reason AS "処理",
       e.entry_type, e.amount, to_char(e.booking_month,'YYYY-MM') AS "計上月"
FROM premium_entry e JOIN policy_transaction t USING (txn_id) WHERE t.policy_id = 1 ORDER BY e.entry_id;
DO $$ BEGIN
  ASSERT (SELECT array_agg(amount ORDER BY entry_id) FROM premium_entry) = ARRAY[52000,6000,-4000,4100,-19800]::numeric[];
END $$;

\echo '--- 9. 同じ契約・同じ解約でも、精算規則で返還額が変わる(年間保険料 100,000円)'
SELECT issue_policy('R-'||r||'-'||n, 1, 1, '2026-04-01 16:00', 20, 0, r, 2,
  '{"registration_no":"x","driver_age_cond":26,"usage_type":"LEISURE"}','agent01', p_recorded_at => '2026-03-20')
FROM (VALUES ('DAILY'),('MONTHLY'),('SHORT')) a(r), generate_series(1,3) n \g /dev/null
SELECT endorse_policy(policy_id,'CANCEL', (ARRAY['2026-04-06 16:00','2026-09-15 16:00','2027-03-31 16:00']::timestamptz[])[right(policy_no,1)::int],
  '{}','解約','agent01', p_recorded_at => '2026-04-02') FROM policy WHERE policy_no LIKE 'R-%' \g /dev/null
SELECT rule_code AS "規則",
       max(-amount) FILTER (WHERE effective_at::date = '2026-04-06') AS "4/6 解約(5日)",
       max(-amount) FILTER (WHERE effective_at::date = '2026-09-15') AS "9/15 解約(5か月と14日)",
       max(-amount) FILTER (WHERE effective_at::date = '2027-03-31') AS "3/31 解約(満期前日)"
FROM policy JOIN policy_transaction USING (policy_id) LEFT JOIN premium_entry USING (txn_id)
WHERE policy_no LIKE 'R-%' AND txn_type = 'CANCEL' GROUP BY 1 ORDER BY 1;
DO $$ BEGIN
  -- 公開されている計算例: 年間10万円、5か月超6か月以内の解約は短期率70%で返還3万円
  ASSERT (SELECT amount FROM premium_entry JOIN policy_transaction USING (txn_id) JOIN policy USING (policy_id)
          WHERE policy_no = 'R-SHORT-2' AND txn_type = 'CANCEL') = -30000;
END $$;

\echo '--- 10. 締めた月に記録した遡及は、次の開いている月へ計上される'
SELECT issue_policy('P-0010',1,1,'2026-04-01 16:00',20,0,'MONTHLY',1,
  '{"registration_no":"y","driver_age_cond":26,"usage_type":"LEISURE"}','agent01', p_recorded_at => '2026-03-20') AS pid \gset
SELECT endorse_policy(:pid,'CORRECT','2026-05-01','{"usage_type":"COMMUTE"}','使用目的の訂正','agent01','uw01', p_recorded_at => '2026-06-30 23:00') AS txn \gset
SELECT to_char(booking_month,'YYYY-MM') = '2026-07' AS "7月に計上" FROM premium_entry WHERE txn_id = :txn;
SELECT 1/(CASE WHEN (SELECT booking_month FROM premium_entry WHERE txn_id = :txn) = '2026-07-01' THEN 1 ELSE 0 END) \g /dev/null

DO $$ BEGIN ASSERT NOT EXISTS (SELECT FROM premium_mismatch); END $$;
\echo '=== すべて期待どおり'
