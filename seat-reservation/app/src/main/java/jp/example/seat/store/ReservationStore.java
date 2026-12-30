package jp.example.seat.store;

import static jp.example.seat.store.SeatStore.instant;
import static jp.example.seat.store.SeatStore.ts;

import java.time.Instant;
import java.util.List;
import java.util.Optional;
import jp.example.seat.domain.Allocation;
import jp.example.seat.domain.SeatClass;
import jp.example.seat.domain.Segment;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

/** 予約、割り当ての更新、入出金。 */
@Repository
public class ReservationStore {
    private final JdbcClient jdbc;

    public ReservationStore(JdbcClient jdbc) { this.jdbc = jdbc; }

    /** 予約を作る。同じ依頼番号が既にあれば空(処理中なら、その結果が決まるまで待つ)。 */
    public Optional<Long> insert(String requestId) {
        return jdbc.sql("""
                INSERT INTO reservation (request_id, status, created_at) VALUES (:id, 'HELD', clock_timestamp())
                ON CONFLICT (request_id) DO NOTHING RETURNING reservation_id""")
            .param("id", requestId).query(Long.class).optional();
    }

    public long idOf(String requestId) {
        return jdbc.sql("SELECT reservation_id FROM reservation WHERE request_id = :id").param("id", requestId).query(Long.class).single();
    }

    public Optional<String> status(long id) { return status(id, ""); }

    /** 予約の行をロックして状態を返す。同じ予約への操作は、ここで1つずつになる。 */
    public Optional<String> lockStatus(long id) { return status(id, " FOR UPDATE"); }

    private Optional<String> status(long id, String lock) {
        return jdbc.sql("SELECT status FROM reservation WHERE reservation_id = :id" + lock).param("id", id).query(String.class).optional();
    }

    public void setStatus(long id, String status) {
        jdbc.sql("UPDATE reservation SET status = :status WHERE reservation_id = :id").param("status", status).param("id", id).update();
    }

    /** 古い順。最後が最新の割り当て。 */
    public List<Allocation> allocations(long reservationId) {
        return jdbc.sql("""
                SELECT a.allocation_id, a.run_id, a.seat_no, s.seat_class, lower(a.segment) AS from_seq, upper(a.segment) AS to_seq,
                       x.station_id AS from_station, y.station_id AS to_station, x.depart_at,
                       fare_of(a.allocation_id) AS fare, a.hold_until, a.released_at, a.release_reason
                FROM seat_allocation a
                JOIN run_seat s USING (run_id, seat_no)
                JOIN train_stop x ON x.run_id = a.run_id AND x.seq = lower(a.segment)
                JOIN train_stop y ON y.run_id = a.run_id AND y.seq = upper(a.segment)
                WHERE a.reservation_id = :id ORDER BY a.allocation_id""")
            .param("id", reservationId)
            .query((rs, i) -> new Allocation(rs.getLong("allocation_id"), rs.getLong("run_id"), rs.getString("seat_no"),
                SeatClass.valueOf(rs.getString("seat_class")), new Segment(rs.getInt("from_seq"), rs.getInt("to_seq")),
                rs.getInt("from_station"), rs.getInt("to_station"), instant(rs, "depart_at"),
                rs.getObject("fare") == null ? null : rs.getBigDecimal("fare").intValueExact(),
                instant(rs, "hold_until"), instant(rs, "released_at"), rs.getString("release_reason")))
            .list();
    }

    /**
     * 仮押さえを確定する。期限切れなら false。
     * 期限が切れても、まだ誰にも取られていなければ released_at は NULL のままなので、必ず時刻で判定する。
     */
    public boolean confirmHold(long reservationId, Instant now) {
        return jdbc.sql("""
                UPDATE seat_allocation SET hold_until = NULL
                WHERE reservation_id = :id AND released_at IS NULL AND hold_until > :now""")
            .param("id", reservationId).param("now", ts(now)).update() == 1;
    }

    public void release(long reservationId, String reason, Instant now) {
        jdbc.sql("""
                UPDATE seat_allocation SET released_at = :now, release_reason = :reason
                WHERE reservation_id = :id AND released_at IS NULL""")
            .param("id", reservationId).param("reason", reason).param("now", ts(now)).update();
    }

    public void addPayment(long reservationId, String type, int amount, Instant now) {
        jdbc.sql("INSERT INTO payment_entry (reservation_id, entry_type, amount, recorded_at) VALUES (:id, :type, :amount, :now)")
            .param("id", reservationId).param("type", type).param("amount", amount).param("now", ts(now)).update();
    }
}
