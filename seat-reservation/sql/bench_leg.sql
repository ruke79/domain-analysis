-- 測定用: 区間を1行にまとめる方式(range)と、駅間ごとに1行を持つ方式(leg)の比較。bench_setup.sql の後に実行する
CREATE TABLE seat_leg (
  run_id bigint, seat_no text, leg int, reservation_id bigint, version int NOT NULL DEFAULT 0,
  PRIMARY KEY (run_id, seat_no, leg)
) WITH (fillfactor = 80);
CREATE TABLE seat_range (
  run_id bigint, seat_no text, segment int4range, reservation_id bigint,
  EXCLUDE USING gist (run_id WITH =, seat_no WITH =, segment WITH &&)
);
INSERT INTO seat_leg SELECT r, to_char(s,'FM0000'), l FROM generate_series(1,20) r, generate_series(1,1300) s, generate_series(1,16) l;
VACUUM ANALYZE seat_leg;
-- 指定した席の指定した区間を取りにいき、取れたら true。mode: 1=排他制約 2=駅間の行を順にロック 3=楽観的ロック
CREATE FUNCTION try_book(p_mode int, p_seat text, p_from int, p_to int, p_res bigint) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE n int; v int[]; l int[];
BEGIN
  IF p_mode = 1 THEN
    INSERT INTO seat_range VALUES (1, p_seat, int4range(p_from, p_to), p_res);
    RETURN true;
  ELSIF p_mode = 2 THEN
    PERFORM 1 FROM seat_leg WHERE run_id = 1 AND seat_no = p_seat AND leg >= p_from AND leg < p_to ORDER BY leg FOR UPDATE;
    IF EXISTS (SELECT 1 FROM seat_leg WHERE run_id = 1 AND seat_no = p_seat AND leg >= p_from AND leg < p_to AND reservation_id IS NOT NULL) THEN RETURN false; END IF;
    UPDATE seat_leg SET reservation_id = p_res WHERE run_id = 1 AND seat_no = p_seat AND leg >= p_from AND leg < p_to;
    RETURN true;
  ELSE
    SELECT array_agg(leg ORDER BY leg), array_agg(version ORDER BY leg) INTO l, v FROM seat_leg
     WHERE run_id = 1 AND seat_no = p_seat AND leg >= p_from AND leg < p_to AND reservation_id IS NULL;
    IF coalesce(cardinality(l), 0) < p_to - p_from THEN RETURN false; END IF;
    UPDATE seat_leg t SET reservation_id = p_res, version = t.version + 1 FROM unnest(l, v) x(leg, version)
     WHERE t.run_id = 1 AND t.seat_no = p_seat AND t.leg = x.leg AND t.version = x.version AND t.reservation_id IS NULL;
    GET DIAGNOSTICS n = ROW_COUNT;
    IF n < p_to - p_from THEN RAISE EXCEPTION '競合' USING ERRCODE = '23P01'; END IF;
    RETURN true;
  END IF;
END $$;
CREATE TABLE bench_result (mode int, outcome text);
-- 1回 = 取りにいく → 取れたら次のトランザクションで放す
CREATE PROCEDURE book_and_release(p_mode int, p_seat text, p_from int, p_to int) LANGUAGE plpgsql AS $$
DECLARE ok text; id bigint := (random()*1e15)::bigint;
BEGIN
  BEGIN
    ok := CASE WHEN try_book(p_mode, p_seat, p_from, p_to, id) THEN 'booked' ELSE 'taken' END;
  EXCEPTION WHEN exclusion_violation THEN ok := CASE WHEN p_mode = 1 THEN 'taken' ELSE 'retry' END;
            WHEN deadlock_detected THEN ok := 'deadlock';
  END;
  INSERT INTO bench_result VALUES (p_mode, ok);
  COMMIT;
  IF ok = 'booked' THEN
    IF p_mode = 1 THEN DELETE FROM seat_range WHERE run_id = 1::bigint AND seat_no = p_seat AND segment = int4range(p_from, p_to) AND reservation_id = id;
    ELSE UPDATE seat_leg SET reservation_id = NULL WHERE run_id = 1 AND seat_no = p_seat AND leg >= p_from AND leg < p_to AND reservation_id = id; END IF;
    COMMIT;
  END IF;
END $$;
