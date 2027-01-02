package jp.example.seat.store;

import java.util.Optional;
import java.util.UUID;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

/** 予約の持ち主と、外に見せる番号。 */
@Repository
public class OwnerStore {
    private final JdbcClient jdbc;

    public OwnerStore(JdbcClient jdbc) { this.jdbc = jdbc; }

    public void insert(long reservationId, long memberId) {
        jdbc.sql("INSERT INTO reservation_owner (reservation_id, member_id) VALUES (:id, :member)")
            .param("id", reservationId).param("member", memberId).update();
    }

    public UUID publicIdOf(long reservationId) {
        return jdbc.sql("SELECT public_id FROM reservation_owner WHERE reservation_id = :id").param("id", reservationId).query(UUID.class).single();
    }

    public Optional<Long> find(long memberId, UUID publicId) {
        return jdbc.sql("SELECT reservation_id FROM reservation_owner WHERE public_id = :id AND member_id = :member")
            .param("id", publicId).param("member", memberId).query(Long.class).optional();
    }
}
