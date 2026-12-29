-- 測定用: 17駅・1,300席の列車。schema.sql を流した空のDBで実行する
INSERT INTO station SELECT g, 'S'||g FROM generate_series(1,17) g;
INSERT INTO train_run (train_name, service_date) SELECT 'B'||g, '2030-01-01' FROM generate_series(1,3) g;
INSERT INTO train_stop SELECT r, g, g, '2030-01-01 10:00+09'::timestamptz + g*interval '10 min' FROM generate_series(1,3) r, generate_series(1,17) g;
INSERT INTO run_seat SELECT r, to_char(g,'FM0000'), 'ORDINARY' FROM generate_series(1,3) r, generate_series(1,1300) g;
CREATE TABLE bench_retry (n int);
ANALYZE;
-- 1号: 本書の方式(SKIP LOCKED)  2号: 列車の行をロック  3号: ロックなし、排他制約と再試行だけ
CREATE FUNCTION bench_hold(p_mode int, p_from int, p_len int) RETURNS text LANGUAGE plpgsql AS $$
DECLARE v_res bigint; v_seat text; v_seg int4range := int4range(p_from, least(17, p_from + p_len)); n int := 0;
BEGIN
  IF p_mode = 2 THEN PERFORM 1 FROM train_run WHERE run_id = 2 FOR UPDATE; END IF;
  INSERT INTO reservation (request_id, status, created_at) VALUES (gen_random_uuid()::text, 'TICKETED', now()) RETURNING reservation_id INTO v_res;
  IF p_mode = 1 THEN RETURN allocate_seat(v_res, 1, v_seg, 'ORDINARY', NULL, now()); END IF;
  LOOP
    SELECT seat_no INTO v_seat FROM free_seats(p_mode, v_seg, 'ORDINARY', now()) ORDER BY waste, seat_no LIMIT 1;
    IF v_seat IS NULL THEN RETURN NULL; END IF;
    BEGIN
      INSERT INTO seat_allocation (reservation_id, run_id, seat_no, segment, allocated_at) VALUES (v_res, p_mode, v_seat, v_seg, now());
      IF n > 0 THEN INSERT INTO bench_retry VALUES (n); END IF;
      RETURN v_seat;
    EXCEPTION WHEN exclusion_violation THEN n := n + 1; END;
  END LOOP;
END $$;
