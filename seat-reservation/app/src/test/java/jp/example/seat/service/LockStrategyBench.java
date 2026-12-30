package jp.example.seat.service;

import java.util.LinkedHashMap;
import java.util.Map;
import java.util.UUID;
import java.util.concurrent.Executors;
import java.util.concurrent.ThreadLocalRandom;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;
import jp.example.seat.DbTest;
import jp.example.seat.domain.ReservationException;
import jp.example.seat.store.ReservationStore;
import jp.example.seat.store.SeatStore;
import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.dao.PessimisticLockingFailureException;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.support.TransactionTemplate;

/** 1列車(17駅・1,300席)に16スレッドで8秒間、仮押さえを続ける。../sql/bench.pgbench と同じ条件。 */
@Tag("bench")
class LockStrategyBench extends DbTest {
    static final int THREADS = 16, SECONDS = 8;
    @Autowired SeatStore seats;
    @Autowired ReservationStore reservations;
    @Autowired TimeSource time;
    @Autowired PlatformTransactionManager transactions;

    @Test
    void compare() throws Exception {
        String best = """
            SELECT seat_no FROM free_seats(:run, int4range(:from, :to), :class, :now) ORDER BY waste, seat_no LIMIT 1""";
        SeatPicker noLock = (run, segment, seatClass, now, wait) -> jdbc.sql(best).param("run", run).param("from", segment.from()).param("to", segment.to())
            .param("class", seatClass.name()).param("now", now.atOffset(java.time.ZoneOffset.UTC)).query(String.class).optional();
        Map<String, SeatPicker> strategies = new LinkedHashMap<>();
        strategies.put("ロックなし(排他制約だけ)", noLock);
        strategies.put("列車の行を FOR UPDATE", (run, segment, seatClass, now, wait) -> {
            jdbc.sql("SELECT run_id FROM train_run WHERE run_id = :run FOR UPDATE").param("run", run).query(Long.class).single();
            return noLock.pick(run, segment, seatClass, now, wait);
        });
        strategies.put("席の行を SKIP LOCKED(採用)", seats::lockBestSeat);

        // JIT と接続プールを温めてから測る
        measure(seats::lockBestSeat, 3);
        strategies.forEach((name, picker) -> {
            try { System.out.println(name + ": " + measure(picker, SECONDS)); } catch (InterruptedException e) { throw new IllegalStateException(e); }
        });
    }

    private String measure(SeatPicker picker, int seconds) throws InterruptedException {
        long run = train("2026-07-10T10:00+09:00", 17, 1300, 0);
        jdbc.sql("ANALYZE").update();
        var service = new ReservationService(seats, reservations, new SeatAllocator(seats, picker, transactions), time);
        var tx = new TransactionTemplate(transactions);
        AtomicInteger ok = new AtomicInteger(), soldOut = new AtomicInteger(), failed = new AtomicInteger();
        long end = System.nanoTime() + TimeUnit.SECONDS.toNanos(seconds);
        try (var pool = Executors.newFixedThreadPool(THREADS)) {
            for (int t = 0; t < THREADS; t++) pool.submit(() -> {
                var random = ThreadLocalRandom.current();
                while (System.nanoTime() < end) {
                    int from = random.nextInt(1, 16), to = Math.min(17, from + random.nextInt(1, 9));
                    try {
                        tx.execute(s -> service.hold(UUID.randomUUID().toString(), ordinary(run, from, to)));
                        ok.incrementAndGet();
                    } catch (ReservationException e) {
                        soldOut.incrementAndGet();
                    } catch (PessimisticLockingFailureException e) {
                        failed.incrementAndGet();
                    }
                }
            });
        }
        return "%d件/秒、満席 %d件、デッドロックと時間切れ %d件、二重販売 %d件".formatted(ok.get() / seconds, soldOut.get(), failed.get(), overlaps());
    }
}
