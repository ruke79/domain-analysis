package jp.example.seat.store;

import static jp.example.seat.store.SeatStore.ts;

import java.time.Instant;
import java.util.List;
import java.util.Optional;
import java.util.UUID;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

/** 決済の試行。状態を変える前に、必ず予約の行をロックする。 */
@Repository
public class PaymentStore {
    public record Attempt(UUID id, long reservationId, String paymentToken, int amount, String status) {}

    private static final String SELECT = "SELECT attempt_id, reservation_id, payment_token, amount, status FROM payment_attempt ";

    private final JdbcClient jdbc;

    public PaymentStore(JdbcClient jdbc) { this.jdbc = jdbc; }

    public Attempt insert(long reservationId, String paymentToken, int amount, Instant now) {
        UUID id = jdbc.sql("""
                INSERT INTO payment_attempt (reservation_id, payment_token, amount, status, created_at)
                VALUES (:reservation, :token, :amount, 'PENDING', :now) RETURNING attempt_id""")
            .param("reservation", reservationId).param("token", paymentToken).param("amount", amount).param("now", ts(now))
            .query(UUID.class).single();
        return new Attempt(id, reservationId, paymentToken, amount, "PENDING");
    }

    /** 結果の分からない試行か、済んだ試行。予約ごとに1つまで。 */
    public Optional<Attempt> live(long reservationId) {
        return jdbc.sql(SELECT + "WHERE reservation_id = :id AND status IN ('PENDING','CAPTURED')").param("id", reservationId)
            .query(PaymentStore::attempt).optional();
    }

    /** @return 変えられたら true。別の処理が先に変えていれば false */
    public boolean move(UUID attemptId, String from, String to) {
        return jdbc.sql("UPDATE payment_attempt SET status = :to WHERE attempt_id = :id AND status = :from")
            .param("id", attemptId).param("from", from).param("to", to).update() == 1;
    }

    /** 取消を伝えるべき試行と、結果が分からないまま仮押さえの期限が切れた試行。 */
    public List<Attempt> toCleanUp(Instant now, int limit) {
        return jdbc.sql(SELECT + """
                p WHERE status = 'CANCELLING' OR (status = 'PENDING' AND NOT EXISTS (
                  SELECT FROM seat_allocation a WHERE a.reservation_id = p.reservation_id AND a.released_at IS NULL AND a.hold_until > :now))
                ORDER BY tried_at NULLS FIRST, created_at LIMIT :limit""")
            .param("now", ts(now)).param("limit", limit).query(PaymentStore::attempt).list();
    }

    public void tried(UUID attemptId, Instant now) {
        jdbc.sql("UPDATE payment_attempt SET tried_at = :now WHERE attempt_id = :id").param("id", attemptId).param("now", ts(now)).update();
    }

    private static Attempt attempt(java.sql.ResultSet rs, int row) throws java.sql.SQLException {
        return new Attempt(rs.getObject("attempt_id", UUID.class), rs.getLong("reservation_id"), rs.getString("payment_token"),
            rs.getInt("amount"), rs.getString("status"));
    }
}
