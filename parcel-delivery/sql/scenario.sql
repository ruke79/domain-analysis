-- schema.sql を流した空のDBで実行する。期待と違えば例外で止まる
\set QUIET on
SET timezone = 'Asia/Tokyo';
CREATE FUNCTION pg_temp.must_fail(q text, expect text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  BEGIN EXECUTE q; EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%'||expect||'%' THEN RETURN 'OK  '||SQLERRM; END IF;
    RAISE EXCEPTION '想定外のエラー: %', SQLERRM;
  END;
  RAISE EXCEPTION '通ってしまった: %', q;
END $$;
INSERT INTO depot (name) VALUES ('東京ベース'),('大阪営業所'); INSERT INTO driver (name) VALUES ('配達 太郎'),('配達 花子'); INSERT INTO device (name) VALUES ('端末1'),('端末2');
INSERT INTO terms_version (valid, unattended_ok, max_compensation, notice_days) VALUES ('[2020-01-01,2027-04-01)',false,300000,14),('[2027-04-01,)',true,300000,14);
INSERT INTO parcel (tracking_no, contracted_on, declared_value) SELECT lpad(g::text,12,'0'), CASE WHEN g = 3 THEN '2027-04-01'::date ELSE '2027-03-31' END, 5000 FROM generate_series(1,5) g;
-- 検証のため、受信時刻の制約だけ外す(シナリオの日付が未来のため)
ALTER TABLE scan_event DROP CONSTRAINT not_future;

\echo '--- 1. 圏外の端末の記録が、配達完了より後に届いても、状態は戻らない'
SELECT receive_scans('[{"device_id":1,"device_seq":1,"tracking_no":"000000000001","kind":"ACCEPTED","depot_id":1,"occurred_at":"2027-04-01T10:00+09"},
 {"device_id":1,"device_seq":2,"tracking_no":"000000000001","kind":"DELIVERED","method":"IN_PERSON","driver_id":1,"occurred_at":"2027-04-02T15:00+09"}]') AS "新規";
SELECT receive_scans('[{"device_id":2,"device_seq":1,"tracking_no":"000000000001","kind":"OUT_FOR_DELIVERY","driver_id":1,"occurred_at":"2027-04-02T09:00+09"}]') AS "遅れて届いた分",
       receive_scans('[{"device_id":2,"device_seq":1,"tracking_no":"000000000001","kind":"OUT_FOR_DELIVERY","driver_id":1,"occurred_at":"2027-04-02T09:00+09"}]') AS "再送";
SELECT kind, occurred_at FROM parcel_status WHERE parcel_id = 1;
DO $$ BEGIN ASSERT (SELECT kind FROM parcel_status WHERE parcel_id=1) = 'DELIVERED' AND (SELECT count(*) FROM scan_event) = 3; END $$;

\echo '--- 2. 誤って完了にした配達は、取消の読み取りで戻す'
INSERT INTO scan_event VALUES (1,3,2,'DELIVERED','IN_PERSON',NULL,1,'2027-04-02 16:00'),(1,4,2,'CANCEL_DELIVERED',NULL,NULL,1,'2027-04-02 16:05'),(1,5,2,'ABSENT',NULL,NULL,1,'2027-04-02 16:06');
SELECT s.kind, count(*) FILTER (WHERE e.kind='ABSENT') AS "不在の回数" FROM parcel_status s JOIN scan_event e USING (parcel_id) WHERE parcel_id=2 GROUP BY 1;

\echo '--- 3. 置き配は引渡しか。約款は配達日ではなく契約日で決まる'
INSERT INTO delivery_instruction (parcel_id,method,given_by,receiver_agreed,place,given_at) VALUES (3,'UNATTENDED','RECEIVER',true,'玄関前','2027-04-02 08:00'),(4,'UNATTENDED','RECEIVER',true,'玄関前','2027-04-02 08:00');
INSERT INTO parcel (tracking_no, contracted_on, declared_value) VALUES ('000000000006','2027-04-01',5000);
INSERT INTO scan_event SELECT 1, 10+p, p, 'DELIVERED','UNATTENDED',NULL,1,'2027-04-03 12:00', now(), '玄関前' FROM unnest(ARRAY[3,4,6]) p;
SELECT p.parcel_id, p.contracted_on AS "契約日", h.instructed AS "指定", h.handed_over_at IS NOT NULL AS "引渡し", (file_claim(p.parcel_id,'LOST',5000,'2027-04-04')).payable AS "紛失の補償"
FROM handover h JOIN parcel p USING (parcel_id) WHERE h.method = 'UNATTENDED' ORDER BY 1;
DO $$ BEGIN ASSERT (SELECT array_agg(payable ORDER BY parcel_id) FROM damage_claim) = ARRAY[0,5000,5000]::numeric[]; END $$;

\echo '--- 4. き損の通知は引渡しから14日以内。限度額は30万円'
INSERT INTO scan_event VALUES (1,30,5,'DELIVERED','IN_PERSON',NULL,1,'2027-04-03 12:00');
SELECT kind, damage, payable, reason FROM file_claim(1,'DAMAGED',400000,'2027-04-16 23:00') UNION ALL SELECT kind, damage, payable, reason FROM file_claim(5,'DAMAGED',10000,'2027-04-18 00:30');
DO $$ BEGIN ASSERT (SELECT array_agg(payable ORDER BY parcel_id) FROM damage_claim WHERE kind='DAMAGED') = ARRAY[300000,0]::numeric[]; END $$;

\echo '--- 5. 乗務時間。翌日の早出が、前の日の拘束時間に加わる'
INSERT INTO duty (driver_id, span) VALUES (1,'[2027-04-05 08:00,2027-04-05 21:00)'),(1,'[2027-04-06 05:00,2027-04-06 15:00)'),(1,'[2027-04-07 08:00,2027-04-07 18:00)');
SELECT started_at, bound AS "拘束", rest AS "休息", over_15h, short_rest FROM duty_check ORDER BY 1;
DO $$ BEGIN ASSERT (SELECT (bound, rest, over_15h, short_rest) = ('16:00'::interval,'8:00'::interval,true,true) FROM duty_check WHERE duty_id=1); END $$;
INSERT INTO duty (driver_id, span) VALUES (2,'[2027-04-30 20:00,2027-05-01 06:00)');
SELECT month, bound FROM duty_month WHERE driver_id = 2 ORDER BY 1;

\echo '--- 6. 連続運転。10分に満たない中断は数えない'
INSERT INTO driving VALUES (1,'[2027-04-05 08:00,2027-04-05 10:00)'),(1,'[2027-04-05 10:09,2027-04-05 12:00)'),(1,'[2027-04-05 12:20,2027-04-05 13:00)'),(1,'[2027-04-05 13:10,2027-04-05 14:00)');
SELECT started_at, driven, driven > interval '4 hours' AS "4時間超" FROM continuous_driving(1,'2027-04-05','2027-04-06');
DO $$ BEGIN ASSERT (SELECT array_agg(driven ORDER BY started_at) FROM continuous_driving(1,'2027-04-05','2027-04-06')) = ARRAY['4:31','0:50']::interval[]; END $$;

\echo '--- 7. 指定と違う場所に置けば引渡しにならない。通知の漏れは別に拾う'
INSERT INTO parcel (tracking_no, contracted_on, declared_value) SELECT lpad(g::text,12,'0'), '2027-04-01', 5000 FROM generate_series(7,9) g;
INSERT INTO delivery_instruction (parcel_id,method,given_by,receiver_agreed,place,given_at)
VALUES (7,'UNATTENDED','RECEIVER',true,'玄関前','2027-04-02 08:00'),(8,'LOCKER','RECEIVER',true,NULL,'2027-04-02 08:00'),(9,'UNATTENDED','RECEIVER',true,'玄関前','2027-04-02 08:00');
SELECT receive_scans('[{"device_id":1,"device_seq":40,"tracking_no":"000000000007","kind":"DELIVERED","method":"UNATTENDED","place":"車庫","driver_id":1,"occurred_at":"2027-04-03T12:00+09"},
 {"device_id":1,"device_seq":41,"tracking_no":"000000000008","kind":"DELIVERED","method":"LOCKER","driver_id":1,"occurred_at":"2027-04-03T12:10+09"},
 {"device_id":1,"device_seq":42,"tracking_no":"000000000009","kind":"DELIVERED","method":"UNATTENDED","driver_id":1,"occurred_at":"2027-04-03T12:20+09"}]') \g /dev/null
SELECT parcel_id, method, instructed_place AS "指定の場所", place AS "置いた場所", handed_over_at IS NOT NULL AS "引渡し" FROM handover WHERE parcel_id IN (3,7,8,9) ORDER BY 1;
DO $$ BEGIN ASSERT (SELECT array_agg(handed_over_at IS NOT NULL ORDER BY parcel_id) FROM handover WHERE parcel_id IN (3,7,8,9)) = ARRAY[true,false,true,false]; END $$;
INSERT INTO delivery_notice (device_id, device_seq, channel, sent_at, succeeded) VALUES (1,13,'EMAIL','2027-04-03 12:01',false),(1,13,'PAPER','2027-04-03 12:02',true),(1,41,'EMAIL','2027-04-03 12:11',false);
SELECT parcel_id, method, failed AS "失敗した通知" FROM notice_missing;
DO $$ BEGIN ASSERT (SELECT array_agg(parcel_id) FROM notice_missing) = ARRAY[8]::bigint[]; END $$;

\echo '--- 8. 時計が20分遅れた端末の配達完了も、正しい順に並ぶ'
INSERT INTO parcel (tracking_no, contracted_on, declared_value) VALUES ('000000000777','2027-04-01',5000);
INSERT INTO device (name) VALUES ('正しい端末'),('20分遅れた端末');
SELECT receive_scans(jsonb_build_array(jsonb_build_object('device_id',(SELECT device_id FROM device WHERE name='正しい端末'),'device_seq',1,'tracking_no','000000000777','kind','OUT_FOR_DELIVERY','occurred_at','2027-04-05T10:00+09')),
                     '2027-04-05 10:00:01','2027-04-05 10:00:03') \g /dev/null
-- 実際は10:10の配達。端末の時計では 9:50
SELECT receive_scans(e,'2027-04-05 09:50:05','2027-04-05 10:10:07') AS "新規", receive_scans(e,'2027-04-05 09:58:00','2027-04-05 10:18:03') AS "再送"
FROM (SELECT jsonb_build_array(jsonb_build_object('device_id',device_id,'device_seq',1,'tracking_no','000000000777','kind','DELIVERED','method','IN_PERSON','occurred_at','2027-04-05T09:50+09')) AS e FROM device WHERE name='20分遅れた端末') x;
SELECT s.kind, s.occurred_at, e.clock_offset FROM parcel_status s JOIN scan_event e USING (device_id, device_seq) JOIN parcel p ON p.parcel_id = s.parcel_id WHERE p.tracking_no = '000000000777';
DO $$ BEGIN
  ASSERT (SELECT (s.kind, s.occurred_at) = ('DELIVERED', '2027-04-05 10:10:02+09'::timestamptz) FROM parcel_status s JOIN parcel USING (parcel_id) WHERE tracking_no = '000000000777');
END $$;

\echo '--- 9. 拒否されるべき操作'
SELECT pg_temp.must_fail(q,e) AS "結果" FROM (VALUES
 ($$SELECT receive_scans('[{"device_id":2,"device_seq":1,"tracking_no":"000000000002","kind":"ABSENT","occurred_at":"2027-04-02T09:00+09"}]')$$,'記録できない'),
 ($$SELECT receive_scans('[{"device_id":2,"device_seq":9,"tracking_no":"999999999999","kind":"ABSENT","occurred_at":"2027-04-02T09:00+09"}]')$$,'記録できない'),
 ($$INSERT INTO delivery_instruction (parcel_id,method,given_by,receiver_agreed,place,given_at) VALUES (2,'UNATTENDED','SENDER',false,'玄関前',now())$$,'delivery_instruction_check'),
 ($$INSERT INTO delivery_instruction (parcel_id,method,given_by,receiver_agreed,given_at) VALUES (2,'UNATTENDED','RECEIVER',true,now())$$,'unattended_place'),
 ($$INSERT INTO duty (driver_id,span) VALUES (1,'[2027-04-05 20:00,2027-04-05 22:00)')$$,'duty_no_overlap'),
 ($$INSERT INTO delivery_notice (device_id,device_seq,channel,sent_at,succeeded) VALUES (1,13,'EMAIL',now(),true)$$,'one_notice'),
 ($$TRUNCATE delivery_notice CASCADE$$,'追記のみ'),
 ($$DELETE FROM scan_event$$,'追記のみ'),
 ($$INSERT INTO parcel (tracking_no,contracted_on,declared_value) VALUES ('000000000099','2019-01-01',1)$$,'有効な約款がない')
) v(q,e);
DO $$ BEGIN ASSERT NOT EXISTS (SELECT FROM status_mismatch); END $$;
\echo '=== すべて期待どおり'
