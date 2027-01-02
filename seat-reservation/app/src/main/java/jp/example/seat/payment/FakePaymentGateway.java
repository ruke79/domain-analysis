package jp.example.seat.payment;

import java.util.Map;
import java.util.UUID;
import java.util.concurrent.ConcurrentHashMap;
import org.springframework.context.annotation.Profile;
import org.springframework.stereotype.Component;

/**
 * 手元で試すための偽の決済会社。実際の請求はしない。記録はメモリにあり、再起動で消える。
 * demo 以外では作られず、本物の接続を用意しなければアプリは起動しない。
 */
@Component
@Profile("demo")
class FakePaymentGateway implements PaymentGateway {
    private enum State { CHARGED, DECLINED, CANCELLED }

    private final Map<UUID, State> states = new ConcurrentHashMap<>();

    /** tok_declined は断る。tok_timeout は、請求はできたのに最初の応答が届かない。ほかは成功。 */
    @Override
    public boolean charge(UUID attemptId, int amount, String paymentToken) {
        State before = states.putIfAbsent(attemptId, paymentToken.equals("tok_declined") ? State.DECLINED : State.CHARGED);
        if (before == null && paymentToken.equals("tok_timeout")) throw new PaymentUnknownException("応答がない");
        return states.get(attemptId) == State.CHARGED;
    }

    @Override
    public void cancel(UUID attemptId) { states.put(attemptId, State.CANCELLED); }
}
