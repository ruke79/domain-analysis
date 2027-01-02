package jp.example.seat;

import java.time.Instant;
import java.time.OffsetDateTime;
import java.time.ZoneOffset;
import java.util.concurrent.atomic.AtomicReference;
import jp.example.seat.domain.SeatClass;
import jp.example.seat.service.ReservationService.TripRequest;
import jp.example.seat.service.TimeSource;
import org.junit.jupiter.api.BeforeEach;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.test.context.TestConfiguration;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Import;
import org.springframework.context.annotation.Primary;
import org.springframework.jdbc.core.simple.JdbcClient;

/** 実際の PostgreSQL を使うテストの土台。時刻は {@link #at} で決める。 */
@SpringBootTest
@Import(DbTest.FixedTime.class)
public abstract class DbTest {
    static final AtomicReference<Instant> NOW = new AtomicReference<>();

    @TestConfiguration
    static class FixedTime {
        @Bean @Primary TimeSource fixedTime() { return NOW::get; }
        @Bean TestGateway testGateway() { return new TestGateway(); }
    }

    @Autowired protected JdbcClient jdbc;

    @BeforeEach
    void emptyTables() {
        jdbc.sql("ALTER TABLE payment_entry DISABLE TRIGGER no_truncate").update();   // 後片付けのためだけに、追記のみの保護を外す
        jdbc.sql("TRUNCATE station, train_run, train_stop, run_seat, fare, reservation, seat_allocation, payment_entry, member RESTART IDENTITY CASCADE").update();
        jdbc.sql("ALTER TABLE payment_entry ENABLE TRIGGER no_truncate").update();
        jdbc.sql("INSERT INTO station SELECT g, '駅' || g FROM generate_series(1, 20) g").update();
        // 料金は 1駅間 800円 + 1,000円。GREEN は 2,000円増し
        jdbc.sql("""
            INSERT INTO fare SELECT a, b, c, '[2026-01-01,2031-01-01)', 1000 + 800 * (b - a) + CASE c WHEN 'GREEN' THEN 2000 ELSE 0 END
            FROM generate_series(1, 20) a, generate_series(1, 20) b, unnest(ARRAY['ORDINARY','GREEN']) c WHERE a < b""").update();
        at("2026-07-01T10:00+09:00");
    }

    protected static void at(String time) { at(OffsetDateTime.parse(time).toInstant()); }

    protected static void at(Instant time) { NOW.set(time); }

    protected static Instant now() { return NOW.get(); }

    /** 1駅ごとに30分進む列車を1本作る。 */
    protected long train(String departAt, int stops, int ordinary, int green) {
        OffsetDateTime depart = OffsetDateTime.parse(departAt);
        long run = jdbc.sql("INSERT INTO train_run (train_name, service_date) VALUES (gen_random_uuid()::text, :d) RETURNING run_id")
            .param("d", depart.toLocalDate()).query(Long.class).single();
        jdbc.sql("INSERT INTO train_stop SELECT :r, g, g, :t + (g - 1) * interval '30 min' FROM generate_series(1, :n) g")
            .param("r", run).param("t", depart.withOffsetSameInstant(ZoneOffset.UTC)).param("n", stops).update();
        jdbc.sql("INSERT INTO run_seat SELECT :r, 'O' || to_char(g, 'FM0000'), 'ORDINARY' FROM generate_series(1, :n) g").param("r", run).param("n", ordinary).update();
        jdbc.sql("INSERT INTO run_seat SELECT :r, 'G' || to_char(g, 'FM0000'), 'GREEN' FROM generate_series(1, :n) g").param("r", run).param("n", green).update();
        return run;
    }

    protected static TripRequest ordinary(long run, int from, int to) { return new TripRequest(run, from, to, SeatClass.ORDINARY); }

    protected int count(String sql) { return jdbc.sql(sql).query(Integer.class).single(); }

    /** 制約に頼らず、有効な割り当てどうしの重なりを数える。 */
    protected int overlaps() {
        return count("""
            SELECT count(*) FROM seat_allocation a JOIN seat_allocation b
              ON a.run_id = b.run_id AND a.seat_no = b.seat_no AND a.allocation_id < b.allocation_id AND a.segment && b.segment
            WHERE a.released_at IS NULL AND b.released_at IS NULL""");
    }
}
