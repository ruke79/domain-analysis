package jp.example.seat.domain;

/** 業務上の理由で断る。実行時例外なので、投げればトランザクション全体が戻る。 */
public class ReservationException extends RuntimeException {
    public final ErrorCode code;

    public ReservationException(ErrorCode code) {
        super(code.message);
        this.code = code;
    }
}
