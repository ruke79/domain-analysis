-- schema.sql を流した空のDBで実行する。期待と違えば例外で止まる
SET timezone = 'Asia/Tokyo';
\set QUIET on
INSERT INTO party (name_kanji, name_kana) VALUES ('見本 太郎','ミホン タロウ');
INSERT INTO agency (agency_code, name) VALUES ('A001','見本代理店');
INSERT INTO policy (policy_no, holder_id, agency_id, insurance_period, grade, accident_term)
VALUES ('P-0001', 1, 1, tstzrange('2026-04-01 16:00','2027-04-01 16:00'), 20, 0);

-- 新規
INSERT INTO policy_transaction (policy_id, txn_type, effective_at, recorded_at, reason, entered_by)
VALUES (1,'NEW','2026-04-01 16:00','2026-03-20 10:00','新規申込','agent01');
INSERT INTO policy_version (policy_id, valid_period, recorded_period, registration_no, driver_age_cond, usage_type,
                            vehicle_insured, vehicle_deductible, created_by_txn)
VALUES (1, tstzrange('2026-04-01 16:00','2027-04-01 16:00'), tstzrange('2026-03-20 10:00',NULL),
        '見本300あ1111', 26, 'LEISURE', 1500000, 50000, 1);
INSERT INTO premium_entry (txn_id, entry_type, amount, booking_month) VALUES (1,'INITIAL',60000,'2026-04-01');
INSERT INTO premium_receipt (policy_id, received_at, amount) VALUES (1,'2026-03-25 12:00',60000);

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
 ($$INSERT INTO policy_version (policy_id,valid_period,recorded_period,registration_no,driver_age_cond,usage_type,created_by_txn)
    VALUES (1,tstzrange('2026-09-01','2026-10-01'),tstzrange('2026-09-01',NULL),'x',0,'LEISURE',1)$$,'policy_version_no_overlap'),
 ($$UPDATE policy_version SET registration_no='x' WHERE version_id=1$$,'記録期間を閉じる以外'),
 ($$DELETE FROM policy_transaction$$,'追記のみ'),
 ($$SELECT endorse_policy(1,'ENDORSE','2026-06-01','{"driver_age_cond":0}','遡及','agent01',p_recorded_at=>'2026-09-01')$$,'承認者が必要'),
 ($$SELECT endorse_policy(1,'CORRECT','2026-06-01','{"driver_age_cond":0}','遡及','uw01','uw01',p_recorded_at=>'2026-09-01')$$,'policy_transaction_check'),
 ($$SELECT endorse_policy(1,'ENDORSE','2026-10-01','{"policy_id":9}','不正','agent01',p_recorded_at=>'2026-09-01')$$,'変更できない項目'),
 ($$INSERT INTO claim_payment (assessment_id,amount,paid_at,booking_month) VALUES (1,-1000,'2026-07-10','2026-06-01')$$,'締め済み')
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
\echo '=== すべて期待どおり'
