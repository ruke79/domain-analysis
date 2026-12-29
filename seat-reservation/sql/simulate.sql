-- 座席の選び方による売れ方の違い。psql -v policy=best|first|random で実行する
-- 100席・17駅。平均6.0区間の申込を500件、10通りの乱数で試す
INSERT INTO station SELECT g, 'S'||g FROM generate_series(1,17) g;
SET sim.policy = :'policy';
CREATE TEMP TABLE result (seed int, accepted int, sold int, first_ng int, split_ng int);
DO $$
DECLARE pol text := current_setting('sim.policy'); sd int; i int; r bigint; f int; t int; seg int4range; st text;
        acc int; sold int; ng int; split int; reqs int4range[]; res bigint;
BEGIN
  FOR sd IN 1..10 LOOP
    PERFORM setseed(sd / 100.0); reqs := '{}';
    WHILE cardinality(reqs) < 500 LOOP
      f := 1 + floor(random()*17); t := 1 + floor(random()*17);
      IF f <> t THEN reqs := reqs || int4range(least(f,t), greatest(f,t)); END IF;
    END LOOP;
    INSERT INTO train_run (train_name, service_date) VALUES (pol||sd, '2030-01-01') RETURNING run_id INTO r;
    INSERT INTO train_stop SELECT r, g, g, now() FROM generate_series(1,17) g;
    INSERT INTO run_seat SELECT r, to_char(g,'FM000'), 'ORDINARY' FROM generate_series(1,100) g;
    INSERT INTO reservation (request_id, status, created_at) VALUES (pol||sd, 'TICKETED', now()) RETURNING reservation_id INTO res;
    acc := 0; sold := 0; ng := NULL; split := 0;
    FOR i IN 1..500 LOOP
      seg := reqs[i];
      SELECT seat_no INTO st FROM free_seats(r, seg, 'ORDINARY', now())
       ORDER BY CASE pol WHEN 'best' THEN waste WHEN 'random' THEN random() ELSE 0 END, seat_no LIMIT 1;
      IF st IS NOT NULL THEN
        INSERT INTO seat_allocation (reservation_id, run_id, seat_no, segment, allocated_at) VALUES (res, r, st, seg, now());
        acc := acc + 1; sold := sold + upper(seg) - lower(seg);
      ELSE
        ng := coalesce(ng, i);
        IF (SELECT bool_and((SELECT count(*) FROM seat_allocation a WHERE a.run_id = r AND a.segment @> g) < 100)
            FROM generate_series(lower(seg), upper(seg) - 1) g) THEN split := split + 1; END IF;
      END IF;
    END LOOP;
    INSERT INTO result VALUES (sd, acc, sold, ng, split);
  END LOOP;
END $$;
SELECT :'policy' AS policy, round(avg(accepted),1) AS accepted, round(avg(sold)/16.0,1) AS "使用率%", round(avg(first_ng),1) AS "最初の満席", round(avg(split_ng),1) AS "各区間に空席があるのに断った件数" FROM result;
