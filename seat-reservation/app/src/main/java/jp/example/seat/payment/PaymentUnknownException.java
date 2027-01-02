package jp.example.seat.payment;

/** 請求が通ったかどうか分からない。失敗とみなしてはならない。 */
public class PaymentUnknownException extends RuntimeException {
    public PaymentUnknownException(String message) { super(message); }
}
