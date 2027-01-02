package jp.example.seat;

import java.util.Map;
import java.util.UUID;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.atomic.AtomicInteger;
import jp.example.seat.payment.PaymentGateway;
import jp.example.seat.payment.PaymentUnknownException;

/** 決済会社の代わり。何が起きるかをテストが決める。 */
public class TestGateway implements PaymentGateway {
    public final Map<UUID, Integer> charged = new ConcurrentHashMap<>();
    public final Map<UUID, Boolean> cancelled = new ConcurrentHashMap<>();
    public final AtomicInteger charges = new AtomicInteger();
    public volatile boolean decline, loseResponse, cancelFails;
    public volatile Runnable whileCharging = () -> {};

    public void reset() {
        charged.clear();
        cancelled.clear();
        charges.set(0);
        decline = loseResponse = cancelFails = false;
        whileCharging = () -> {};
    }

    @Override
    public boolean charge(UUID attemptId, int amount, String paymentToken) {
        whileCharging.run();
        if (decline || cancelled.containsKey(attemptId)) return false;
        if (charged.putIfAbsent(attemptId, amount) == null) charges.incrementAndGet();
        if (loseResponse) throw new PaymentUnknownException("応答がない");
        return true;
    }

    @Override
    public void cancel(UUID attemptId) {
        if (cancelFails) throw new PaymentUnknownException("応答がない");
        cancelled.put(attemptId, true);
        charged.remove(attemptId);
    }

    /** 請求したまま取り消していない金額。 */
    public int balance() { return charged.values().stream().mapToInt(i -> i).sum(); }
}
