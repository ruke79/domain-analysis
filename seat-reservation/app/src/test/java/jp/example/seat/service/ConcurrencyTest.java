package jp.example.seat.service;

import static org.assertj.core.api.Assertions.assertThat;

import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import java.util.concurrent.Callable;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.ThreadLocalRandom;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.function.IntFunction;
import java.util.stream.Collectors;
import jp.example.seat.DbTest;
import jp.example.seat.domain.ReservationException;
import jp.example.seat.store.ReservationStore;
import jp.example.seat.store.SeatStore;
import org.junit.jupiter.api.RepeatedTest;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.support.TransactionTemplate;

/** 同時に実行しても、二重に売らず、売れる席を残さず、余計な失敗もしないこと。 */
class ConcurrencyTest extends DbTest {
    static final int THREADS = 24;
    @Autowired ReservationService service;
    @Autowired SeatStore seats;
    @Autowired ReservationStore reservations;
    @Autowired TimeSource time;
    @Autowired PlatformTransactionManager transactions;

    /** 全員が同時に始める。業務上の断りは結果として数え、それ以外の例外(デッドロックなど)はテストを失敗させる。 */
    static Map<String, Long> race(int tasks, IntFunction<Callable<String>> task) throws Exception {
        var start = new CountDownLatch(1);
        try (var pool = Executors.newFixedThreadPool(THREADS)) {
            List<Future<String>> all = new ArrayList<>();
            for (int i = 0; i < tasks; i++) {
                Callable<String> call = task.apply(i);
                all.add(pool.submit(() -> {
                    start.await();
                    try { return call.call(); } catch (ReservationException e) { return e.code.name(); }
                }));
            }
            start.countDown();
            List<String> results = new ArrayList<>();
            for (var f : all) results.add(f.get());
            return results.stream().collect(Collectors.groupingBy(s -> s, Collectors.counting()));
        }
    }

    @RepeatedTest(3)
    void 全区間の席はちょうど席の数だけ売れる() throws Exception {
        long run = train("2026-07-10T10:00+09:00", 6, 50, 0);
        var result = race(200, i -> () -> { service.hold("r" + i, ordinary(run, 1, 6)); return "売れた"; });
        assertThat(result).isEqualTo(Map.of("売れた", 50L, "SOLD_OUT", 150L));
        assertThat(overlaps()).isZero();
    }

    @Test
    void 無作為な区間の予約と取消と変更が重なっても壊れない() throws Exception {
        long a = train("2026-07-10T10:00+09:00", 10, 20, 0), b = train("2026-07-10T11:00+09:00", 10, 20, 0);
        var result = race(1500, i -> () -> {
            var random = ThreadLocalRandom.current();
            int from = random.nextInt(1, 10), to = random.nextInt(from + 1, 11);
            long id = service.hold("r" + i, ordinary(random.nextBoolean() ? a : b, from, to)).reservation().reservationId();
            if (random.nextInt(10) < 8) service.purchase(id);
            if (random.nextInt(10) < 4) service.change(id, ordinary(random.nextBoolean() ? a : b, from, to));
            if (random.nextInt(10) < 5) service.cancel(id);
            return "完了";
        });
        System.out.println("予約・購入・変更・取消の混在: " + result);
        assertThat(result.get("完了")).isGreaterThan(100);
        assertThat(result.keySet()).isSubsetOf("完了", "SOLD_OUT", "INVALID_STATE");     // INVALID_STATE は購入せずに変更したもの
        assertThat(overlaps()).isZero();
        // 有効な予約は席をちょうど1つ、取り消した予約は0
        assertThat(count("""
            SELECT count(*) FROM reservation r WHERE (r.status <> 'CANCELLED')::int <>
              (SELECT count(*) FROM seat_allocation a WHERE a.reservation_id = r.reservation_id AND a.released_at IS NULL)""")).isZero();
        // 発券中の予約の入出金の合計は、いまの券の料金と一致する
        assertThat(count("""
            SELECT count(*) FROM reservation r JOIN seat_allocation a USING (reservation_id) WHERE r.status = 'TICKETED' AND a.released_at IS NULL
              AND fare_of(a.allocation_id) <> (SELECT sum(amount) FROM payment_entry p WHERE p.reservation_id = r.reservation_id)""")).isZero();
    }

    @RepeatedTest(3)
    void 同じ依頼番号を同時に送っても席は1つ() throws Exception {
        long run = train("2026-07-10T10:00+09:00", 6, 50, 0);
        var result = race(THREADS, i -> () -> {
            var r = service.hold("same", ordinary(run, 1, 6));
            return (r.created() ? "新規 " : "再送 ") + r.reservation().seatNo();
        });
        assertThat(result).isEqualTo(Map.of("新規 O0001", 1L, "再送 O0001", THREADS - 1L));
        assertThat(count("SELECT count(*) FROM seat_allocation")).isEqualTo(1);
    }

    @RepeatedTest(3)
    void 同じ予約の購入と取消は1つずつ処理される() throws Exception {
        long run = train("2026-07-10T10:00+09:00", 6, 1, 0);
        long id = service.hold("a", ordinary(run, 1, 6)).reservation().reservationId();
        assertThat(race(THREADS, i -> () -> { service.purchase(id); return "購入"; })).containsEntry("購入", 1L);
        assertThat(race(THREADS, i -> () -> { service.cancel(id); return "取消"; })).containsEntry("取消", 1L);
        assertThat(count("SELECT count(*) FROM payment_entry")).isEqualTo(3);
    }

    @RepeatedTest(3)
    void 期限切れの席を同時に取り合っても1人だけが取れる() throws Exception {
        long run = train("2026-07-10T10:00+09:00", 6, 1, 0);
        service.hold("old", ordinary(run, 1, 6));
        at("2026-07-01T10:10+09:00");
        var result = race(THREADS, i -> () -> { service.hold("n" + i, ordinary(run, 1, 6)); return "売れた"; });
        assertThat(result).isEqualTo(Map.of("売れた", 1L, "SOLD_OUT", THREADS - 1L));
    }

    /**
     * 席を選んでからロックするまでの間に売れ、その券の変更がもう始まっている場合。
     * 変更は元の席を放した(未確定)まま席の行を待つ。こちらが行を持ったまま、その確定を待つとデッドロックになる。
     */
    @Test
    void 変更の途中の席を選んでも互いに待ち合わない() throws Exception {
        long run = train("2026-07-10T10:00+09:00", 6, 1, 0);
        long id = service.hold("a", ordinary(run, 1, 3)).reservation().reservationId();
        service.purchase(id);
        var locked = new CountDownLatch(1);
        var first = new AtomicBoolean(true);
        SeatPicker stale = (r, segment, seatClass, now, wait) -> {
            if (!first.getAndSet(false)) return seats.lockBestSeat(r, segment, seatClass, now, wait);
            String seat = jdbc.sql("SELECT seat_no FROM run_seat WHERE run_id = :run FOR UPDATE").param("run", r).query(String.class).single();
            locked.countDown();
            while (count("SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock'") == 0) Thread.onSpinWait();
            return Optional.of(seat);
        };
        var slow = new ReservationService(seats, reservations, new SeatAllocator(seats, stale, transactions), time);
        try (var pool = Executors.newFixedThreadPool(2)) {
            var hold = pool.submit(() -> {
                try {
                    return new TransactionTemplate(transactions).execute(s -> slow.hold("b", ordinary(run, 2, 4)).reservation().seatNo());
                } catch (ReservationException e) { return e.code.name(); }
            });
            locked.await();
            var change = pool.submit(() -> service.change(id, ordinary(run, 1, 6)).toStation());
            assertThat(hold.get()).isEqualTo("SOLD_OUT");
            assertThat(change.get()).isEqualTo(6);
        }
    }
}
