package jp.example.seat.service;

import java.time.Instant;
import java.time.OffsetDateTime;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Component;

/**
 * 時刻は DB に聞く。アプリを複数台で動かすと時計がずれ、仮押さえの期限が台ごとに変わってしまうため。
 * now() はトランザクションの開始時刻なので、ロックを待った時間が入らない。clock_timestamp() を使う。
 */
@Component
public class DbTimeSource implements TimeSource {
    private final JdbcClient jdbc;

    public DbTimeSource(JdbcClient jdbc) { this.jdbc = jdbc; }

    @Override
    public Instant now() { return jdbc.sql("SELECT clock_timestamp()").query(OffsetDateTime.class).single().toInstant(); }
}
