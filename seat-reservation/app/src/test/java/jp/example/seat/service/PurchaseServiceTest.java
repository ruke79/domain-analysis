package jp.example.seat.service;

import static jp.example.seat.service.ReservationServiceTest.rejected;
import static org.assertj.core.api.Assertions.assertThat;

import java.util.Map;
import java.util.concurrent.ThreadLocalRandom;
import jp.example.seat.DbTest;
import jp.example.seat.TestGateway;
import jp.example.seat.domain.ErrorCode;
import jp.example.seat.domain.ReservationException;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.RepeatedTest;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;

/** 決済の途中で何が起きても、請求と発券が食い違わないこと。 */
class PurchaseServiceTest extends DbTest {
    @Autowired ReservationService service;
    @Autowired PurchaseService purchases;
    @Autowired TestGateway gateway;
    long run, id;

    @BeforeEach
    void holdOne() {
        gateway.reset();
        run = train("2026-07-10T10:00+09:00", 6, 1, 0);
        id = service.hold("a", ordinary(run, 1, 6)).reservation().reservationId();
    }

    String attempts() { return jdbc.sql("SELECT string_agg(status, ',' ORDER BY created_at, status) FROM payment_attempt").query(String.class).single(); }

    int sales() { return count("SELECT coalesce(sum(amount), 0) FROM payment_entry"); }

    @Test
    void 同じ購入を送り直しても請求は1回() {
        assertThat(purchases.purchase(id, "tok")).isEqualTo(5000);
        assertThat(purchases.purchase(id, "tok")).isEqualTo(5000);
        assertThat(gateway.charges).hasValue(1);
        assertThat(sales()).isEqualTo(5000);
        service.cancel(id);
        rejected(ErrorCode.INVALID_STATE, () -> purchases.purchase(id, "tok"));
    }

    @Test
    void 断られたら発券せず別の支払方法で買える() {
        gateway.decline = true;
        rejected(ErrorCode.PAYMENT_DECLINED, () -> purchases.purchase(id, "bad"));
        assertThat(service.get(id).status()).isEqualTo("HELD");
        gateway.decline = false;
        assertThat(purchases.purchase(id, "good")).isEqualTo(5000);
        assertThat(attempts()).isEqualTo("CAPTURED,DECLINED");
    }

    @Test
    void 応答が届かなくても送り直せば二重に請求せず発券する() {
        gateway.loseResponse = true;
        rejected(ErrorCode.PAYMENT_UNKNOWN, () -> purchases.purchase(id, "tok"));
        purchases.cleanUp();                                   // 期限内なら、後始末は手を出さない
        assertThat(attempts()).isEqualTo("PENDING");
        gateway.loseResponse = false;
        assertThat(purchases.purchase(id, "tok")).isEqualTo(5000);
        assertThat(gateway.charges).hasValue(1);
    }

    @Test
    void 決済の途中で期限が切れて席を取られたら請求を取り消す() {
        gateway.whileCharging = () -> {
            gateway.whileCharging = () -> {};
            at("2026-07-01T10:10+09:00");
            long next = service.hold("b", ordinary(run, 1, 6)).reservation().reservationId();
            assertThat(purchases.purchase(next, "tok")).isEqualTo(5000);      // 決済を待つ間、席も予約もロックしていない
        };
        rejected(ErrorCode.HOLD_EXPIRED, () -> purchases.purchase(id, "tok"));
        assertThat(attempts()).isEqualTo("CANCELLED,CAPTURED");
        assertThat(gateway.balance()).isEqualTo(5000).isEqualTo(sales());
    }

    @Test
    void 決済の途中で予約を取り消したら請求も取り消す() {
        gateway.whileCharging = () -> service.cancel(id);
        rejected(ErrorCode.INVALID_STATE, () -> purchases.purchase(id, "tok"));
        assertThat(attempts()).isEqualTo("CANCELLED");
        assertThat(gateway.balance()).isZero();
    }

    @Test
    void 応答のないまま期限が切れたら後始末が取り消すまで繰り返す() {
        gateway.loseResponse = true;
        rejected(ErrorCode.PAYMENT_UNKNOWN, () -> purchases.purchase(id, "tok"));
        at("2026-07-01T10:10+09:00");
        rejected(ErrorCode.HOLD_EXPIRED, () -> purchases.purchase(id, "tok"));
        gateway.cancelFails = true;
        purchases.cleanUp();
        assertThat(attempts()).isEqualTo("CANCELLING");
        gateway.cancelFails = false;
        purchases.cleanUp();
        assertThat(attempts()).isEqualTo("CANCELLED");
        assertThat(gateway.balance()).isZero();
    }

    @Test
    void 後始末の後に届いた請求は通らない() {
        gateway.whileCharging = () -> { at("2026-07-01T10:10+09:00"); purchases.cleanUp(); };
        assertThat(codeOf(() -> purchases.purchase(id, "tok"))).isIn(ErrorCode.PAYMENT_DECLINED, ErrorCode.HOLD_EXPIRED);
        assertThat(attempts()).isEqualTo("CANCELLED");
        assertThat(gateway.balance()).isZero();
    }

    private static ErrorCode codeOf(Runnable call) {
        try { call.run(); return null; } catch (ReservationException e) { return e.code; }
    }

    /** 20件の予約に、購入・再送・取消・期限切れ・応答なし・後始末を混ぜる。最後に請求の残高が、発券の売上と一致する。 */
    @RepeatedTest(3)
    void 同時に何が起きても請求と売上が一致する() throws Exception {
        long big = train("2026-07-10T12:00+09:00", 6, 20, 0);
        long[] ids = new long[20];
        for (int i = 0; i < ids.length; i++) ids[i] = service.hold("m" + i, ordinary(big, 1, 6)).reservation().reservationId();
        gateway.whileCharging = () -> {
            var random = ThreadLocalRandom.current();
            try { Thread.sleep(random.nextInt(10)); } catch (InterruptedException e) { throw new IllegalStateException(e); }
            if (random.nextInt(4) == 0) gateway.loseResponse = !gateway.loseResponse;
        };
        Map<String, Long> result = ConcurrencyTest.race(300, i -> () -> {
            long target = ids[i % ids.length];
            if (i == 200) at("2026-07-01T10:10+09:00");
            if (i % 7 == 6) { purchases.cleanUp(); return "後始末"; }
            if (i % 11 == 10 && service.get(target).status().equals("HELD")) { service.cancel(target); return "取消"; }
            purchases.purchase(target, "tok");
            return "購入";
        });
        System.out.println("決済の混在: " + result);
        at("2026-07-01T10:10+09:00");
        purchases.cleanUp();
        assertThat(result.get("購入")).isPositive();
        assertThat(count("SELECT count(*) FROM payment_attempt WHERE status IN ('PENDING','CANCELLING')")).isZero();
        // 発券後に取り消した券の払戻しは、決済会社へはまだ送らない(README の課題)ので、売上の行だけを比べる
        assertThat(gateway.balance()).isEqualTo(count("SELECT coalesce(sum(amount), 0) FROM payment_entry WHERE entry_type = 'SALE'"));
        assertThat(count("""
            SELECT count(*) FROM payment_attempt p JOIN reservation r USING (reservation_id)
            WHERE p.status = 'CAPTURED' AND r.status = 'HELD'""")).isZero();
    }
}
