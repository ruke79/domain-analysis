package jp.example.seat.store;

import java.sql.ResultSet;
import java.sql.SQLException;
import java.time.Instant;
import java.time.LocalDate;
import java.time.OffsetDateTime;
import java.time.ZoneOffset;
import java.util.Optional;
import jp.example.seat.domain.SeatClass;
import jp.example.seat.domain.Segment;
import jp.example.seat.domain.Trip;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

/** 列車と座席。範囲型、SKIP LOCKED、排他制約を使うので、JPA ではなく SQL をそのまま書く。 */
@Repository
public class SeatStore {
    private final JdbcClient jdbc;

    public SeatStore(JdbcClient jdbc) { this.jdbc = jdbc; }

    static OffsetDateTime ts(Instant t) { return t == null ? null : t.atOffset(ZoneOffset.UTC); }

    static Instant instant(ResultSet rs, String column) throws SQLException {
        OffsetDateTime t = rs.getObject(column, OffsetDateTime.class);
        return t == null ? null : t.toInstant();
    }

    /** 列車がないか、逆向きや停まらない駅なら空。 */
    public Optional<Trip> findTrip(long runId, int fromStation, int toStation) {
        return jdbc.sql("""
                SELECT a.seq AS from_seq, b.seq AS to_seq, a.depart_at, r.service_date
                FROM train_run r
                JOIN train_stop a ON a.run_id = r.run_id AND a.station_id = :from
                JOIN train_stop b ON b.run_id = r.run_id AND b.station_id = :to
                WHERE r.run_id = :run AND a.seq < b.seq""")
            .param("run", runId).param("from", fromStation).param("to", toStation)
            .query((rs, i) -> new Trip(runId, new Segment(rs.getInt("from_seq"), rs.getInt("to_seq")),
                instant(rs, "depart_at"), rs.getObject("service_date", LocalDate.class)))
            .optional();
    }

    public int countFree(Trip trip, SeatClass seatClass, Instant now) {
        return bind(jdbc.sql("SELECT count(*) FROM free_seats(:run, int4range(:from, :to), :class, :now)"), trip.runId(), trip.segment(), seatClass, now)
            .query(Integer.class).single();
    }

    /**
     * 残る空き区間が最も短い席を選び、その席の行をロックする。
     *
     * @param wait false なら他の人が処理中の席を飛ばす。true なら処理が終わるのを待つ
     */
    public Optional<String> lockBestSeat(long runId, Segment segment, SeatClass seatClass, Instant now, boolean wait) {
        return bind(jdbc.sql("""
                SELECT s.seat_no FROM run_seat s JOIN free_seats(:run, int4range(:from, :to), :class, :now) f USING (seat_no)
                WHERE s.run_id = :run ORDER BY f.waste, s.seat_no LIMIT 1
                FOR UPDATE OF s""" + (wait ? "" : " SKIP LOCKED")), runId, segment, seatClass, now)
            .query(String.class).optional();
    }

    private static JdbcClient.StatementSpec bind(JdbcClient.StatementSpec sql, long runId, Segment segment, SeatClass seatClass, Instant now) {
        return sql.param("run", runId).param("from", segment.from()).param("to", segment.to())
            .param("class", seatClass.name()).param("now", ts(now));
    }

    /** 期限の切れた仮押さえを放す。 */
    public void releaseExpired(long runId, String seatNo, Segment segment, Instant now) {
        jdbc.sql("""
                UPDATE seat_allocation SET released_at = :now, release_reason = 'EXPIRED'
                WHERE run_id = :run AND seat_no = :seat AND released_at IS NULL AND hold_until <= :now AND segment && int4range(:from, :to)""")
            .param("run", runId).param("seat", seatNo).param("from", segment.from()).param("to", segment.to()).param("now", ts(now))
            .update();
    }

    /**
     * 割り当てを記録する。重なる区間が既に売れていれば false。
     * 先に NOT EXISTS で見る。見ずに入れると、排他制約の検査が変更の途中の(放したが未確定の)行の確定を待ち、
     * その変更がこの席のロックを待っているとデッドロックになる。ON CONFLICT は、ロックを取らない方式でも二重に売らないために残す。
     */
    public boolean insertAllocation(long reservationId, long runId, String seatNo, Segment segment, Instant now, Instant holdUntil) {
        return jdbc.sql("""
                INSERT INTO seat_allocation (reservation_id, run_id, seat_no, segment, allocated_at, hold_until)
                SELECT :reservation, :run, :seat, int4range(:from, :to), :now, :until
                WHERE NOT EXISTS (SELECT 1 FROM seat_allocation WHERE run_id = :run AND seat_no = :seat
                                  AND released_at IS NULL AND segment && int4range(:from, :to))
                ON CONFLICT ON CONSTRAINT seat_no_double_booking DO NOTHING""")
            .param("reservation", reservationId).param("run", runId).param("seat", seatNo)
            .param("from", segment.from()).param("to", segment.to())
            .param("now", ts(now)).param("until", ts(holdUntil), java.sql.Types.TIMESTAMP_WITH_TIMEZONE)
            .update() == 1;
    }
}
