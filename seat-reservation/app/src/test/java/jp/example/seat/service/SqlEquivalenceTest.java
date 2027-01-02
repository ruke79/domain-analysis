package jp.example.seat.service;

import static org.assertj.core.api.Assertions.assertThat;

import java.time.Duration;
import java.time.Instant;
import java.time.LocalDate;
import java.time.OffsetDateTime;
import java.time.ZoneOffset;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.Random;
import java.util.TreeMap;
import java.util.function.Supplier;
import jp.example.seat.DbTest;
import jp.example.seat.domain.ErrorCode;
import jp.example.seat.domain.RefundPolicy;
import jp.example.seat.domain.ReservationException;
import jp.example.seat.domain.SalesCalendar;
import jp.example.seat.domain.SeatClass;
import jp.example.seat.service.ReservationService.TripRequest;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.dao.DataAccessException;

/** Java の実装と、設計文書の SQL 関数(../sql/schema.sql)が同じ結果になるかを確かめる。 */
class SqlEquivalenceTest extends DbTest {
    @Autowired ReservationService service;

    static OffsetDateTime ts(Instant t) { return t.atOffset(ZoneOffset.UTC); }

    @Test
    void 発売開始日() {
        Map<LocalDate, Instant> sql = new HashMap<>();
        jdbc.sql("SELECT d::date AS d, on_sale_at(d::date) AS t FROM generate_series('2026-01-01'::date, '2033-12-31', '1 day') d")
            .query(rs -> { sql.put(rs.getObject("d", LocalDate.class), rs.getObject("t", OffsetDateTime.class).toInstant()); });
        assertThat(sql).hasSize(2922);
        sql.forEach((day, onSale) -> assertThat(SalesCalendar.onSaleAt(day)).as("%s", day).isEqualTo(onSale));
    }

    @Test
    void 払戻手数料() {
        Random random = new Random(1);
        Instant depart = Instant.parse("2026-07-10T01:00:00Z");
        for (int i = 0; i < 3000; i++) {
            int fare = random.nextInt(1, 30000);
            Instant at = depart.minusSeconds(random.nextInt(-3600, 4 * 86400));
            int sql = jdbc.sql("SELECT refund_fee(:fare, :depart, :at)").param("fare", fare).param("depart", ts(depart)).param("at", ts(at))
                .query(Integer.class).single();
            assertThat(RefundPolicy.fee(fare, depart, at)).as("%d円 %s", fare, at).isEqualTo(sql);
        }
    }

    /** 同じダイヤの列車を2組用意し、同じ操作を片方は SQL 関数、もう片方は Java で行う。1手ごとの結果と、最後の状態を比べる。 */
    @Test
    void 無作為な操作の列() {
        Random random = new Random(1);
        Map<String, Integer> outcomes = new HashMap<>();
        for (int round = 0; round < 40; round++) {
            emptyTablesAgain();
            String[] departures = {"2026-07-10T10:00+09:00", "2026-07-10T15:00+09:00", "2026-08-05T10:00+09:00"};
            List<Long> sqlRuns = new ArrayList<>(), javaRuns = new ArrayList<>();
            for (String d : departures) sqlRuns.add(train(d, 6, 3, 1));
            for (String d : departures) javaRuns.add(train(d, 6, 3, 1));
            List<Long> sqlIds = new ArrayList<>(), javaIds = new ArrayList<>();
            at(new String[] {"2026-07-05T09:00+09:00", "2026-07-09T22:00+09:00", "2026-07-10T09:00+09:00"}[round % 3]);

            for (int step = 0; step < 60; step++) {
                at(now().plus(Duration.ofSeconds(random.nextInt(random.nextInt(20) == 0 ? 20000 : 120))));
                int run = random.nextInt(10) == 0 ? 2 : random.nextInt(2);
                int from = random.nextInt(1, 6), to = random.nextInt(20) == 0 ? from : random.nextInt(from + 1, 7);
                SeatClass seatClass = random.nextInt(5) == 0 ? SeatClass.GREEN : SeatClass.ORDINARY;
                int op = sqlIds.isEmpty() ? 0 : random.nextInt(10);
                int target = sqlIds.isEmpty() ? 0 : Math.max(0, sqlIds.size() - 1 - random.nextInt(4));
                String key = round + "-" + step, sql, java;
                if (op < 3) {
                    sql = outcome(() -> jdbc.sql("SELECT reservation_id, seat_no FROM hold_seat(:key, :run, :from, :to, :class, :now)")
                        .param("key", "sql-" + key).param("run", sqlRuns.get(run)).param("from", from).param("to", to).param("class", seatClass.name()).param("now", ts(now()))
                        .query((rs, i) -> { sqlIds.add(rs.getLong(1)); return "席 " + rs.getString(2); }).single());
                    java = outcome(() -> {
                        var view = service.hold("java-" + key, new TripRequest(javaRuns.get(run), from, to, seatClass)).reservation();
                        javaIds.add(view.reservationId());
                        return "席 " + view.seatNo();
                    });
                } else if (op < 6) {
                    sql = outcome(() -> "料金 " + call("SELECT purchase(:id, :now)", sqlIds.get(target)));
                    java = outcome(() -> "料金 " + service.purchase(javaIds.get(target)));
                } else if (op < 9) {
                    sql = outcome(() -> "変更 " + jdbc.sql("SELECT change_reservation(:id, :run, :from, :to, :class, :now)")
                        .param("id", sqlIds.get(target)).param("run", sqlRuns.get(run)).param("from", from).param("to", to).param("class", seatClass.name()).param("now", ts(now()))
                        .query(String.class).single());
                    java = outcome(() -> "変更 " + service.change(javaIds.get(target), new TripRequest(javaRuns.get(run), from, to, seatClass)).seatNo());
                } else {
                    sql = outcome(() -> "手数料 " + call("SELECT coalesce(cancel_reservation(:id, :now), 0)", sqlIds.get(target)));
                    java = outcome(() -> "手数料 " + service.cancel(javaIds.get(target)).fee());
                }
                assertThat(java).as("%d回目の%d手 op=%d %s", round, step, op, now()).isEqualTo(sql);
                outcomes.merge(sql.startsWith("断る") ? sql : sql.split(" ")[0], 1, Integer::sum);
            }
            assertThat(state(javaIds, javaRuns)).isEqualTo(state(sqlIds, sqlRuns));
            assertThat(overlaps()).isZero();
        }
        System.out.println("操作の結果の内訳: " + new TreeMap<>(outcomes));
        // 偏った試験になっていないか。どの断り方も1回は通っていること
        for (ErrorCode c : List.of(ErrorCode.INVALID_SEGMENT, ErrorCode.NOT_ON_SALE, ErrorCode.DEPARTED, ErrorCode.SOLD_OUT,
                ErrorCode.HOLD_EXPIRED, ErrorCode.INVALID_STATE, ErrorCode.ALREADY_CHANGED)) assertThat(outcomes).containsKey("断る " + c);
    }

    private void emptyTablesAgain() {
        jdbc.sql("ALTER TABLE payment_entry DISABLE TRIGGER no_truncate").update();   // 後片付けのためだけに、追記のみの保護を外す
        jdbc.sql("TRUNCATE train_run, train_stop, run_seat, reservation, seat_allocation, payment_entry RESTART IDENTITY CASCADE").update();
        jdbc.sql("ALTER TABLE payment_entry ENABLE TRIGGER no_truncate").update();
    }

    private int call(String sql, long id) {
        return jdbc.sql(sql).param("id", id).param("now", ts(now())).query(Integer.class).single();
    }

    private static String outcome(Supplier<String> call) {
        try {
            return call.get();
        } catch (ReservationException e) {
            return "断る " + e.code;
        } catch (DataAccessException e) {
            String m = e.getMessage();
            for (var known : Map.of("乗れない区間", ErrorCode.INVALID_SEGMENT, "発売開始前", ErrorCode.NOT_ON_SALE, "発車後は", ErrorCode.DEPARTED,
                    "満席", ErrorCode.SOLD_OUT, "期限切れ", ErrorCode.HOLD_EXPIRED, "状態ではない", ErrorCode.INVALID_STATE,
                    "取消済み", ErrorCode.INVALID_STATE, "変更は1回まで", ErrorCode.ALREADY_CHANGED).entrySet()) {
                if (m.contains(known.getKey())) return "断る " + known.getValue();
            }
            throw e;
        }
    }

    /** 予約ごとの状態、割り当て、入出金。番号の違いは何番目かに直して比べる。 */
    private List<String> state(List<Long> ids, List<Long> runs) {
        List<String> all = new ArrayList<>();
        for (long id : ids) {
            all.add(jdbc.sql("""
                    SELECT concat_ws(' | ', r.status,
                      (SELECT string_agg(concat_ws(',', array_position(:runs::bigint[], a.run_id), a.seat_no, a.segment, a.allocated_at,
                                                   coalesce(a.hold_until::text, '-'), coalesce(a.released_at::text, '-'), a.release_reason), ' ' ORDER BY a.allocation_id)
                         FROM seat_allocation a WHERE a.reservation_id = r.reservation_id),
                      (SELECT string_agg(concat_ws(',', p.entry_type, p.amount, p.recorded_at), ' ' ORDER BY p.entry_id)
                         FROM payment_entry p WHERE p.reservation_id = r.reservation_id))
                    FROM reservation r WHERE r.reservation_id = :id""")
                .param("runs", runs.toString().replace('[', '{').replace(']', '}')).param("id", id).query(String.class).single());
        }
        return all;
    }
}
