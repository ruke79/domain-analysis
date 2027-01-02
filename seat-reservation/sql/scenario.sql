-- schema.sql を流した空のDBで実行する。期待と違えば例外で止まる。料金は架空
SET timezone = 'Asia/Tokyo';
\set QUIET on
INSERT INTO station VALUES (1,'東京'),(2,'品川'),(3,'新横浜'),(4,'名古屋'),(5,'京都'),(6,'新大阪');
INSERT INTO train_run (train_name, service_date) VALUES ('のぞみ見本1号','2026-07-10'),('のぞみ見本2号','2026-07-10'),('のぞみ見本3号','2026-07-10');
INSERT INTO train_stop SELECT r, s, s, ('2026-07-10 10:00'::timestamptz + (r-1)*interval '1 hour') + (ARRAY[0,7,18,100,135,150])[s]*interval '1 min'
FROM generate_series(1,3) r, generate_series(1,6) s;
INSERT INTO run_seat SELECT r, '07-0'||n||'E', 'ORDINARY' FROM generate_series(1,3) r, generate_series(1,2) n;
INSERT INTO fare SELECT a, b, 'ORDINARY', '[2026-01-01,2027-01-01)', 1000 + 800*(b-a) FROM generate_series(1,6) a, generate_series(1,6) b WHERE a < b;

CREATE FUNCTION pg_temp.must_fail(q text, expect text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  BEGIN EXECUTE q; EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%'||expect||'%' THEN RETURN 'OK  '||SQLERRM; END IF;
    RAISE EXCEPTION '想定外のエラー: %', SQLERRM;
  END;
  RAISE EXCEPTION '通ってしまった: %', q;
END $$;

\echo '--- 1. 東京→名古屋を売った席を、名古屋→新大阪で売れる'
SELECT * FROM hold_seat('q1',1,1,4,'ORDINARY','2026-07-01 10:00');
SELECT * FROM hold_seat('q2',1,4,6,'ORDINARY','2026-07-01 10:01');
SELECT * FROM hold_seat('q3',1,3,5,'ORDINARY','2026-07-01 10:02');
DO $$ BEGIN
  ASSERT (SELECT array_agg(seat_no ORDER BY allocation_id) FROM seat_allocation WHERE run_id = 1) = ARRAY['07-01E','07-01E','07-02E'];
END $$;
SELECT purchase(1,'2026-07-01 10:05') AS "購入1", purchase(2,'2026-07-01 10:05') AS "購入2", purchase(3,'2026-07-01 10:05') AS "購入3";

\echo '--- 2. 取消が重なると、どの区間にも空席があるのに通しでは売れなくなる'
SELECT hold_seat('w'||i,3,f,t,'ORDINARY','2026-07-01 10:00') FROM (VALUES (1,1,3),(2,1,3),(3,3,6),(4,3,6)) v(i,f,t) \g /dev/null
SELECT cancel_reservation(reservation_id,'2026-07-01 10:01') FROM reservation WHERE request_id IN ('w1','w4') \g /dev/null
SELECT g AS "区間", (SELECT count(*) FROM free_seats(3,int4range(g,g+1),'ORDINARY','2026-07-01 10:02')) AS "空席" FROM generate_series(1,5) g;
SELECT pg_temp.must_fail($$SELECT hold_seat('w5',3,1,6,'ORDINARY','2026-07-01 10:02')$$,'満席');
DO $$ BEGIN ASSERT (SELECT bool_and((SELECT count(*) FROM free_seats(3,int4range(g,g+1),'ORDINARY','2026-07-01 10:02'))=1) FROM generate_series(1,5) g); END $$;

\echo '--- 3. 仮押さえの期限切れは空きに戻り、元の人は購入できない'
SELECT * FROM hold_seat('q6',1,1,3,'ORDINARY','2026-07-01 11:00');
SELECT * FROM hold_seat('q7',1,1,3,'ORDINARY','2026-07-01 11:20');
SELECT pg_temp.must_fail(format('SELECT purchase(%s,%L)', reservation_id, '2026-07-01 11:21'),'期限切れ') FROM reservation WHERE request_id='q6';
SELECT * FROM hold_seat('q8',2,1,2,'ORDINARY','2026-07-01 11:00') \g /dev/null
SELECT pg_temp.must_fail(format('SELECT purchase(%s,%L)', reservation_id, '2026-07-01 11:21'),'期限切れ') FROM reservation WHERE request_id='q8';

\echo '--- 4. 再送しても、同じ予約が返る'
SELECT * FROM hold_seat('q7',1,1,3,'ORDINARY','2026-07-01 11:20:05');
DO $$ BEGIN ASSERT (SELECT count(*) FROM seat_allocation a JOIN reservation USING (reservation_id) WHERE request_id='q7') = 1; END $$;

\echo '--- 5. 変更: 満席なら元の席を失わない。空いていれば差額だけ精算'
SELECT pg_temp.must_fail($$SELECT change_reservation(1,1,1,6,'ORDINARY','2026-07-02 09:00')$$,'満席');
DO $$ BEGIN ASSERT (SELECT count(*) FROM seat_allocation WHERE reservation_id=1 AND released_at IS NULL) = 1; END $$;
SELECT change_reservation(1,2,1,6,'ORDINARY','2026-07-09 09:00') AS "2号の席";
SELECT pg_temp.must_fail($$SELECT change_reservation(1,2,1,4,'ORDINARY','2026-07-09 09:10')$$,'1回まで');

\echo '--- 6. 払戻し'
SELECT cancel_reservation(2,'2026-07-08 23:00') AS "2日前まで", cancel_reservation(3,'2026-07-09 00:10') AS "前日",
       cancel_reservation(1,'2026-07-09 10:00') AS "前日に変更した券";
SELECT reservation_id, string_agg(entry_type||' '||amount, ' / ' ORDER BY entry_id) AS "入出金", sum(amount) AS "会社に残る額"
FROM payment_entry GROUP BY 1 ORDER BY 1;
DO $$ BEGIN
  ASSERT (SELECT array_agg(s ORDER BY r) FROM (SELECT reservation_id r, sum(amount) s FROM payment_entry GROUP BY 1) q) = ARRAY[1500,340,780]::numeric[];
END $$;

\echo '--- 6-2. 変更先も、発車前で発売中の列車に限る'
INSERT INTO train_run (train_name, service_date) VALUES ('のぞみ見本4号','2026-09-10');
INSERT INTO train_stop SELECT 4, s, s, '2026-09-10 10:00'::timestamptz + s*interval '1 min' FROM generate_series(1,6) s;
INSERT INTO run_seat VALUES (4,'07-01E','ORDINARY');
SELECT purchase((hold_seat('q9',2,2,3,'ORDINARY','2026-07-10 10:30')).reservation_id,'2026-07-10 10:30') AS "2号を購入";
SELECT pg_temp.must_fail(format('SELECT change_reservation(%s,%s,1,2,%L,%L)', reservation_id, r, 'ORDINARY', '2026-07-10 10:30'), e)
FROM reservation, (VALUES (1,'発車後は予約できない'),(4,'発売開始前')) v(r,e) WHERE request_id = 'q9';

\echo '--- 7. 拒否されるべき操作'
SELECT pg_temp.must_fail(q,e) AS "結果" FROM (VALUES
 ($$INSERT INTO seat_allocation (reservation_id,run_id,seat_no,segment,allocated_at) VALUES (1,1,'07-01E','[2,4)',now()),(1,1,'07-01E','[3,5)',now())$$,'seat_no_double_booking'),
 ($$SELECT hold_seat('z1',1,6,1,'ORDINARY','2026-07-01')$$,'乗れない区間'),
 ($$SELECT hold_seat('z2',1,1,2,'ORDINARY','2026-07-10 10:00')$$,'発車後'),
 ($$SELECT hold_seat('z3',1,1,2,'ORDINARY','2026-06-10 09:59')$$,'発売開始前'),
 ($$SELECT cancel_reservation(2,'2026-07-09')$$,'取消済み'),
 ($$TRUNCATE payment_entry CASCADE$$,'追記のみ'),
 ($$DELETE FROM payment_entry$$,'追記のみ')
) v(q,e);
\echo '--- 8. 発売開始日'
SELECT d AS "出発日", on_sale_at(d) AS "発売開始" FROM unnest(ARRAY['2026-07-10','2026-03-29','2026-03-31','2028-03-29','2028-03-30','2026-05-31']::date[]) d;
DO $$ BEGIN
  ASSERT on_sale_at('2026-03-31') = '2026-03-01 10:00+09' AND on_sale_at('2028-03-29') = '2028-02-29 10:00+09'
     AND on_sale_at('2028-03-30') = '2028-03-01 10:00+09' AND on_sale_at('2026-01-15') = '2025-12-15 10:00+09';
END $$;
\echo '=== すべて期待どおり'
