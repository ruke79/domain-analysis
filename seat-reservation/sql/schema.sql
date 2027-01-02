-- 鉄道の座席予約(指定席)  PostgreSQL 16
-- 使い方: createdb seat && psql -v ON_ERROR_STOP=1 -d seat -f schema.sql
CREATE EXTENSION IF NOT EXISTS btree_gist;

-- ① 列車 -------------------------------------------------------------
CREATE TABLE station (
  station_id int PRIMARY KEY,
  name       text NOT NULL UNIQUE
);

-- 運行日ごとの列車1本
CREATE TABLE train_run (
  run_id       bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  train_name   text NOT NULL,
  service_date date NOT NULL,
  UNIQUE (train_name, service_date)
);

CREATE TABLE train_stop (
  run_id     bigint NOT NULL REFERENCES train_run,
  seq        int    NOT NULL CHECK (seq >= 1),      -- 停車順
  station_id int    NOT NULL REFERENCES station,
  depart_at  timestamptz NOT NULL,                  -- 終着駅は到着時刻
  PRIMARY KEY (run_id, seq),
  UNIQUE (run_id, station_id)
);

-- その列車で売れる座席。販売の単位であり、ロックの単位でもある
CREATE TABLE run_seat (
  run_id     bigint NOT NULL REFERENCES train_run,
  seat_no    text   NOT NULL,                       -- 例 07-12E
  seat_class text   NOT NULL CHECK (seat_class IN ('ORDINARY','GREEN')),
  blocked    boolean NOT NULL DEFAULT false,        -- 販売止め(調整席など)
  PRIMARY KEY (run_id, seat_no)
);

CREATE TABLE fare (
  from_station int NOT NULL REFERENCES station,
  to_station   int NOT NULL REFERENCES station,
  seat_class   text NOT NULL,
  valid        daterange NOT NULL,
  amount       numeric(8,0) NOT NULL CHECK (amount > 0),
  EXCLUDE USING gist (from_station WITH =, to_station WITH =, seat_class WITH =, valid WITH &&)
);

-- ② 予約 -------------------------------------------------------------
CREATE TABLE reservation (
  reservation_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  request_id     text NOT NULL UNIQUE,              -- 端末が付ける番号。再送で二重に押さえない
  status         text NOT NULL CHECK (status IN ('HELD','TICKETED','CANCELLED')),
  created_at     timestamptz NOT NULL
);

-- 座席の割り当て。区間は停車順の半開区間 [乗車駅, 降車駅)
CREATE TABLE seat_allocation (
  allocation_id  bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  reservation_id bigint NOT NULL REFERENCES reservation,
  run_id         bigint NOT NULL,
  seat_no        text   NOT NULL,
  segment        int4range NOT NULL CHECK (NOT isempty(segment) AND lower(segment) >= 1),
  allocated_at   timestamptz NOT NULL,
  hold_until     timestamptz,                       -- NULL = 発券済み
  released_at    timestamptz,                       -- NULL = 有効
  release_reason text CHECK (release_reason IN ('EXPIRED','CANCELLED','CHANGED')),
  FOREIGN KEY (run_id, seat_no) REFERENCES run_seat,
  FOREIGN KEY (run_id) REFERENCES train_run,
  CHECK ((released_at IS NULL) = (release_reason IS NULL)),
  -- 同じ座席の、重なる区間を二度売らない
  CONSTRAINT seat_no_double_booking
    EXCLUDE USING gist (run_id WITH =, seat_no WITH =, segment WITH &&) WHERE (released_at IS NULL)
);
CREATE INDEX ON seat_allocation (reservation_id);

-- 入出金。追記のみ
CREATE TABLE payment_entry (
  entry_id       bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  reservation_id bigint NOT NULL REFERENCES reservation,
  entry_type     text NOT NULL CHECK (entry_type IN ('SALE','REFUND','FEE')),
  amount         numeric(8,0) NOT NULL,             -- 受取が正、返金が負
  recorded_at    timestamptz NOT NULL,
  CHECK ((entry_type = 'REFUND') = (amount < 0))
);

CREATE FUNCTION reject_change() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN RAISE EXCEPTION '% は追記のみ', TG_TABLE_NAME; END $$;
CREATE TRIGGER append_only BEFORE UPDATE OR DELETE ON payment_entry FOR EACH ROW EXECUTE FUNCTION reject_change();
-- 行ごとのトリガーは TRUNCATE では動かない。表を空にする操作は別に止める
CREATE TRIGGER no_truncate BEFORE TRUNCATE ON payment_entry FOR EACH STATEMENT EXECUTE FUNCTION reject_change();

-- ③ 座席の選び方 -----------------------------------------------------
-- その区間を売れる座席と、売ったときに両側へ残る空き区間の数(小さいほど虫食いになりにくい)。
-- 期限の切れた仮押さえは、空きとして扱う
CREATE FUNCTION free_seats(p_run bigint, p_segment int4range, p_class text, p_now timestamptz)
RETURNS TABLE (seat_no text, waste int) LANGUAGE sql STABLE AS $$
  SELECT s.seat_no,
         lower(p_segment) - coalesce(max(upper(a.segment)) FILTER (WHERE upper(a.segment) <= lower(p_segment)), 1)
       + coalesce(min(lower(a.segment)) FILTER (WHERE lower(a.segment) >= upper(p_segment)), last.seq) - upper(p_segment)
  FROM run_seat s
  CROSS JOIN (SELECT max(seq) AS seq FROM train_stop WHERE run_id = p_run) last
  LEFT JOIN seat_allocation a ON a.run_id = s.run_id AND a.seat_no = s.seat_no
        AND a.released_at IS NULL AND (a.hold_until IS NULL OR a.hold_until > p_now)
  WHERE s.run_id = p_run AND s.seat_class = p_class AND NOT s.blocked
  GROUP BY s.seat_no, last.seq
  HAVING NOT coalesce(bool_or(a.segment && p_segment), false)
$$;

-- 座席を1つ押さえる。満席なら NULL
CREATE FUNCTION allocate_seat(p_reservation bigint, p_run bigint, p_segment int4range, p_class text,
                              p_hold_until timestamptz, p_now timestamptz) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
  v_seat text;
  v_wait boolean := false;
  v_retry int := 0;
BEGIN
  LOOP
    -- 席のロックから記録までを1つのブロックにする。例外で抜けると、この中で取った席のロックも放れる。
    -- 売れていた席のロックを持ったまま次の席を待つと、満席に近いときに互いに待ち合ってデッドロックになる
    BEGIN
      -- 他の人が処理中の座席は飛ばす。飛ばした結果なくなったら、待つ方法でもう一度だけ探す
      IF v_wait THEN
        SELECT s.seat_no INTO v_seat FROM run_seat s JOIN free_seats(p_run, p_segment, p_class, p_now) f USING (seat_no)
         WHERE s.run_id = p_run ORDER BY f.waste, s.seat_no LIMIT 1 FOR UPDATE OF s;
      ELSE
        SELECT s.seat_no INTO v_seat FROM run_seat s JOIN free_seats(p_run, p_segment, p_class, p_now) f USING (seat_no)
         WHERE s.run_id = p_run ORDER BY f.waste, s.seat_no LIMIT 1 FOR UPDATE OF s SKIP LOCKED;
      END IF;
      IF v_seat IS NULL THEN
        IF v_wait THEN RETURN NULL; END IF;
        v_wait := true;
        CONTINUE;
      END IF;

      UPDATE seat_allocation SET released_at = p_now, release_reason = 'EXPIRED'
       WHERE run_id = p_run AND seat_no = v_seat AND released_at IS NULL AND hold_until <= p_now AND segment && p_segment;
      -- 探した後に売れていないかを、ロックを取った後の記録で見直す。見ずに入れると、排他制約の検査が
      -- 変更の途中の(放したが未確定の)行の確定を待ち、その変更がこの席のロックを待っているとデッドロックになる
      IF EXISTS (SELECT 1 FROM seat_allocation WHERE run_id = p_run AND seat_no = v_seat AND released_at IS NULL AND segment && p_segment) THEN
        RAISE exclusion_violation;
      END IF;
      INSERT INTO seat_allocation (reservation_id, run_id, seat_no, segment, allocated_at, hold_until)
      VALUES (p_reservation, p_run, v_seat, p_segment, p_now, p_hold_until);
      RETURN v_seat;
    EXCEPTION WHEN exclusion_violation THEN
      -- 探してからロックするまでの間に売れた。新しいスナップショットで探し直す
      -- REPEATABLE READ では何度探しても同じ結果になるので、回数で打ち切る
      v_retry := v_retry + 1;
      IF v_retry >= 50 THEN RAISE EXCEPTION '座席の競合が続いた' USING ERRCODE = '40001'; END IF;
    END;
  END LOOP;
END $$;

CREATE FUNCTION segment_of(p_run bigint, p_from int, p_to int) RETURNS int4range LANGUAGE plpgsql STABLE AS $$
DECLARE a int; b int;
BEGIN
  SELECT seq INTO a FROM train_stop WHERE run_id = p_run AND station_id = p_from;
  SELECT seq INTO b FROM train_stop WHERE run_id = p_run AND station_id = p_to;
  IF a IS NULL OR b IS NULL OR a >= b THEN RAISE EXCEPTION 'この列車では乗れない区間'; END IF;
  RETURN int4range(a, b);
END $$;

-- 発売開始: 始発駅を出発する日の1か月前の10時。前月に同じ日がなければ、当月1日
CREATE FUNCTION on_sale_at(p_service_date date) RETURNS timestamptz LANGUAGE sql STABLE AS $$
  SELECT ((CASE WHEN extract(day FROM p_service_date - interval '1 month') = extract(day FROM p_service_date)
                THEN (p_service_date - interval '1 month')::date
                ELSE date_trunc('month', p_service_date::timestamp)::date END) + time '10:00') AT TIME ZONE 'Asia/Tokyo'
$$;

-- その区間をいま売れるか。予約と変更の両方で確かめる
CREATE FUNCTION check_sellable(p_run bigint, p_segment int4range, p_now timestamptz) RETURNS void LANGUAGE plpgsql STABLE AS $$
BEGIN
  IF (SELECT depart_at FROM train_stop WHERE run_id = p_run AND seq = lower(p_segment)) <= p_now THEN
    RAISE EXCEPTION '発車後は予約できない';
  END IF;
  IF p_now < (SELECT on_sale_at(service_date) FROM train_run WHERE run_id = p_run) THEN
    RAISE EXCEPTION '発売開始前';
  END IF;
END $$;

-- ④ 予約の操作 -------------------------------------------------------
-- p_now は検証で時刻を再現するための引数。本番では渡さない
CREATE FUNCTION hold_seat(p_request_id text, p_run bigint, p_from int, p_to int, p_class text,
                          p_now timestamptz DEFAULT clock_timestamp(), p_minutes int DEFAULT 10,
                          OUT reservation_id bigint, OUT seat_no text) LANGUAGE plpgsql AS $$
#variable_conflict use_column
DECLARE
  v_seg int4range := segment_of(p_run, p_from, p_to);
BEGIN
  PERFORM check_sellable(p_run, v_seg, p_now);
  INSERT INTO reservation AS r (request_id, status, created_at) VALUES (p_request_id, 'HELD', p_now)
  ON CONFLICT (request_id) DO NOTHING RETURNING r.reservation_id INTO hold_seat.reservation_id;
  IF hold_seat.reservation_id IS NULL THEN   -- 再送。最初の結果を返す
    SELECT r.reservation_id, a.seat_no INTO hold_seat.reservation_id, hold_seat.seat_no
      FROM reservation r JOIN seat_allocation a USING (reservation_id)
     WHERE r.request_id = p_request_id ORDER BY a.allocation_id LIMIT 1;
    RETURN;
  END IF;
  hold_seat.seat_no := allocate_seat(hold_seat.reservation_id, p_run, v_seg, p_class, p_now + make_interval(mins => p_minutes), p_now);
  IF hold_seat.seat_no IS NULL THEN RAISE EXCEPTION '満席' USING ERRCODE = 'P0002'; END IF;
END $$;

CREATE FUNCTION fare_of(p_allocation bigint) RETURNS numeric LANGUAGE sql STABLE AS $$
  SELECT f.amount FROM seat_allocation a
  JOIN run_seat s USING (run_id, seat_no) JOIN train_run r USING (run_id)
  JOIN train_stop x ON x.run_id = a.run_id AND x.seq = lower(a.segment)
  JOIN train_stop y ON y.run_id = a.run_id AND y.seq = upper(a.segment)
  JOIN fare f ON f.from_station = x.station_id AND f.to_station = y.station_id
             AND f.seat_class = s.seat_class AND f.valid @> r.service_date
  WHERE a.allocation_id = p_allocation
$$;

CREATE FUNCTION purchase(p_reservation bigint, p_now timestamptz DEFAULT clock_timestamp()) RETURNS numeric LANGUAGE plpgsql AS $$
DECLARE v_status text; v_alloc bigint; v_fare numeric;
BEGIN
  SELECT status INTO STRICT v_status FROM reservation WHERE reservation_id = p_reservation FOR UPDATE;
  IF v_status <> 'HELD' THEN RAISE EXCEPTION '購入できる状態ではない: %', v_status; END IF;
  -- 期限が切れても、まだ誰にも取られていなければ released_at は NULL のまま。必ず時刻で判定する
  UPDATE seat_allocation SET hold_until = NULL
   WHERE reservation_id = p_reservation AND released_at IS NULL AND hold_until > p_now RETURNING allocation_id INTO v_alloc;
  IF NOT FOUND THEN RAISE EXCEPTION '仮押さえの期限切れ'; END IF;
  v_fare := fare_of(v_alloc);
  IF v_fare IS NULL THEN RAISE EXCEPTION '料金が登録されていない'; END IF;
  UPDATE reservation SET status = 'TICKETED' WHERE reservation_id = p_reservation;
  INSERT INTO payment_entry (reservation_id, entry_type, amount, recorded_at) VALUES (p_reservation, 'SALE', v_fare, p_now);
  RETURN v_fare;
END $$;

-- 払戻手数料: 出発日の2日前まで340円、それ以後は出発時刻まで3割(最低340円)。10円未満の扱いは要確認
CREATE FUNCTION refund_fee(p_amount numeric, p_depart timestamptz, p_at timestamptz) RETURNS numeric LANGUAGE sql STABLE AS $$
  SELECT CASE WHEN p_at >= p_depart THEN p_amount
              WHEN (p_at AT TIME ZONE 'Asia/Tokyo')::date <= (p_depart AT TIME ZONE 'Asia/Tokyo')::date - 2 THEN least(340, p_amount)
              ELSE least(p_amount, greatest(340, floor(p_amount * 0.3 / 10) * 10)) END
$$;

-- 払戻し。変更済みの券は、変更前の券に対する変更時刻の手数料と比べて高い方を取る
CREATE FUNCTION cancel_reservation(p_reservation bigint, p_now timestamptz DEFAULT clock_timestamp()) RETURNS numeric LANGUAGE plpgsql AS $$
DECLARE v_status text; v_fee numeric; v_fare numeric;
BEGIN
  SELECT status INTO STRICT v_status FROM reservation WHERE reservation_id = p_reservation FOR UPDATE;
  IF v_status = 'CANCELLED' THEN RAISE EXCEPTION '取消済み'; END IF;
  IF v_status = 'TICKETED' THEN
    SELECT max(refund_fee(fare_of(a.allocation_id), s.depart_at, coalesce(a.released_at, p_now))),
           max(fare_of(a.allocation_id)) FILTER (WHERE a.released_at IS NULL)
      INTO v_fee, v_fare
      FROM seat_allocation a JOIN train_stop s ON s.run_id = a.run_id AND s.seq = lower(a.segment)
     WHERE a.reservation_id = p_reservation;
    v_fee := least(v_fee, v_fare);
    INSERT INTO payment_entry (reservation_id, entry_type, amount, recorded_at)
    VALUES (p_reservation, 'REFUND', -v_fare, p_now), (p_reservation, 'FEE', v_fee, p_now);
  END IF;
  UPDATE seat_allocation SET released_at = p_now, release_reason = 'CANCELLED'
   WHERE reservation_id = p_reservation AND released_at IS NULL;
  UPDATE reservation SET status = 'CANCELLED' WHERE reservation_id = p_reservation;
  RETURN v_fee;
END $$;

-- 発券済みの券の変更(1回まで)。先に元の席を放すので、同じ席の区間延長もできる。
-- 新しい席が取れなければ例外で全体が戻り、元の席は失われない
CREATE FUNCTION change_reservation(p_reservation bigint, p_run bigint, p_from int, p_to int, p_class text,
                                   p_now timestamptz DEFAULT clock_timestamp()) RETURNS text LANGUAGE plpgsql AS $$
DECLARE v_status text; v_old bigint; v_diff numeric; v_seat text; v_new bigint; v_seg int4range := segment_of(p_run, p_from, p_to);
BEGIN
  SELECT status INTO STRICT v_status FROM reservation WHERE reservation_id = p_reservation FOR UPDATE;
  IF v_status <> 'TICKETED' THEN RAISE EXCEPTION '変更できる状態ではない: %', v_status; END IF;
  IF EXISTS (SELECT 1 FROM seat_allocation WHERE reservation_id = p_reservation AND release_reason = 'CHANGED') THEN
    RAISE EXCEPTION '変更は1回まで';
  END IF;
  UPDATE seat_allocation a SET released_at = p_now, release_reason = 'CHANGED'
   WHERE a.reservation_id = p_reservation AND a.released_at IS NULL
     AND (SELECT depart_at FROM train_stop s WHERE s.run_id = a.run_id AND s.seq = lower(a.segment)) > p_now
  RETURNING allocation_id INTO v_old;
  IF NOT FOUND THEN RAISE EXCEPTION '発車後は変更できない'; END IF;
  PERFORM check_sellable(p_run, v_seg, p_now);     -- 変更先も、発車前で発売中の列車に限る
  v_seat := allocate_seat(p_reservation, p_run, v_seg, p_class, NULL, p_now);
  IF v_seat IS NULL THEN RAISE EXCEPTION '満席' USING ERRCODE = 'P0002'; END IF;
  SELECT allocation_id INTO v_new FROM seat_allocation WHERE reservation_id = p_reservation AND released_at IS NULL;
  v_diff := fare_of(v_new) - fare_of(v_old);
  IF v_diff IS NULL THEN RAISE EXCEPTION '料金が登録されていない'; END IF;
  IF v_diff <> 0 THEN
    INSERT INTO payment_entry (reservation_id, entry_type, amount, recorded_at)
    VALUES (p_reservation, CASE WHEN v_diff > 0 THEN 'SALE' ELSE 'REFUND' END, v_diff, p_now);
  END IF;
  RETURN v_seat;
END $$;
