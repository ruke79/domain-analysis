package jp.example.seat.payment;

import java.util.UUID;

/**
 * 決済会社への接続。どの操作も同じ attemptId で何度呼んでもよく、結果は変わらないものとする。
 * 結果が分からないとき(時間切れ、切断)は {@link PaymentUnknownException} を投げる。
 */
public interface PaymentGateway {
    /** @return 請求できたら true、断られたら false */
    boolean charge(UUID attemptId, int amount, String paymentToken);

    /** 請求を取り消す。請求がまだ届いていなければ、後から届いても断る。 */
    void cancel(UUID attemptId);
}
