package jp.example.seat.service;

import java.util.Optional;
import java.util.UUID;
import jp.example.seat.domain.ErrorCode;
import jp.example.seat.domain.ReservationException;
import jp.example.seat.payment.PaymentGateway;
import jp.example.seat.payment.PaymentUnknownException;
import jp.example.seat.store.PaymentStore;
import jp.example.seat.store.PaymentStore.Attempt;
import jp.example.seat.store.ReservationStore;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.stereotype.Service;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.support.TransactionTemplate;

/**
 * 購入。試行を記録する → 決済会社を呼ぶ → 発券する、の3段に分ける。
 * 決済会社を待つ間は、トランザクションもロックも持たない。その間に仮押さえの期限が切れたら、請求を取り消す。
 */
@Service
public class PurchaseService {
    private static final Logger log = LoggerFactory.getLogger(PurchaseService.class);

    private final ReservationService service;
    private final ReservationStore reservations;
    private final PaymentStore payments;
    private final PaymentGateway gateway;
    private final TimeSource time;
    private final TransactionTemplate tx;

    public PurchaseService(ReservationService service, ReservationStore reservations, PaymentStore payments, PaymentGateway gateway,
                           TimeSource time, PlatformTransactionManager transactions) {
        this.service = service;
        this.reservations = reservations;
        this.payments = payments;
        this.gateway = gateway;
        this.time = time;
        this.tx = new TransactionTemplate(transactions);
    }

    /** 何度呼んでも請求は1回。済んでいれば同じ結果を返し、結果が分からない請求があれば同じ番号で確かめ直す。 */
    public int purchase(long reservationId, String paymentToken) {
        Attempt attempt = tx.execute(s -> begin(reservationId, paymentToken));
        if (attempt.status().equals("CAPTURED")) return attempt.amount();

        boolean charged;
        try {
            charged = gateway.charge(attempt.id(), attempt.amount(), attempt.paymentToken());
        } catch (PaymentUnknownException e) {
            throw new ReservationException(ErrorCode.PAYMENT_UNKNOWN);     // 試行は PENDING のまま。送り直しか後始末で決まる
        }
        if (!charged) return declined(attempt);
        try {
            return tx.execute(s -> ticket(attempt));
        } catch (ReservationException e) {
            tx.executeWithoutResult(s -> giveUp(attempt));
            cancelAtGateway(attempt.id());
            throw e;
        }
    }

    private Attempt begin(long reservationId, String paymentToken) {
        String status = reservations.lockStatus(reservationId).orElseThrow(() -> new ReservationException(ErrorCode.NOT_FOUND));
        Optional<Attempt> live = payments.live(reservationId);
        if (live.isPresent() && live.get().status().equals("CAPTURED") && status.equals("TICKETED")) return live.get();
        if (!status.equals("HELD")) throw new ReservationException(ErrorCode.INVALID_STATE);
        // 期限が切れていても、結果の分からない請求は後始末に任せる。ここで新しい請求はしない
        int amount = service.fareOfHold(reservationId);
        return live.orElseGet(() -> payments.insert(reservationId, paymentToken, amount, time.now()));
    }

    private int ticket(Attempt attempt) {
        reservations.lockStatus(attempt.reservationId());
        if (!payments.move(attempt.id(), "PENDING", "CAPTURED")) {
            // 同時に送られた同じ購入が先に済ませたか、取消や期限切れの後始末が先に進んだ
            return payments.live(attempt.reservationId()).filter(a -> a.id().equals(attempt.id())).map(Attempt::amount)
                .orElseThrow(() -> new ReservationException(ErrorCode.HOLD_EXPIRED));
        }
        int fare = service.purchase(attempt.reservationId());
        if (fare != attempt.amount()) throw new ReservationException(ErrorCode.FARE_CHANGED);   // 例外で発券ごと戻る
        return fare;
    }

    private int declined(Attempt attempt) {
        tx.executeWithoutResult(s -> {
            reservations.lockStatus(attempt.reservationId());
            payments.move(attempt.id(), "PENDING", "DECLINED");
        });
        throw new ReservationException(ErrorCode.PAYMENT_DECLINED);
    }

    private void giveUp(Attempt attempt) {
        reservations.lockStatus(attempt.reservationId());
        payments.move(attempt.id(), "PENDING", "CANCELLING");
    }

    /** 伝わらなければ CANCELLING のまま残り、次の後始末でもう一度試す。 */
    private void cancelAtGateway(UUID attemptId) {
        try {
            gateway.cancel(attemptId);
            payments.move(attemptId, "CANCELLING", "CANCELLED");
        } catch (RuntimeException e) {
            log.warn("請求の取消が済んでいない。後で試す: {}", attemptId, e);
        }
    }

    /** 途中で止まった購入の後始末。取消は何度伝えてもよいので、複数台で同時に動いても構わない。 */
    @Scheduled(fixedDelayString = "${seat.cleanup-interval:10s}", initialDelayString = "${seat.cleanup-interval:10s}")
    public void cleanUp() {
        for (Attempt found : payments.toCleanUp(time.now(), 100)) {
            try {
                boolean cancel = tx.execute(s -> {
                    reservations.lockStatus(found.reservationId());
                    payments.tried(found.id(), time.now());
                    // 一覧を読んだ後に発券されていれば、PENDING ではなくなっている
                    return found.status().equals("CANCELLING") || payments.move(found.id(), "PENDING", "CANCELLING");
                });
                if (cancel) cancelAtGateway(found.id());
            } catch (RuntimeException e) {
                log.warn("後始末に失敗した。後で試す: {}", found.id(), e);
            }
        }
    }
}
