package jp.example.seat.domain;

public enum ErrorCode {
    NOT_FOUND(404, "予約が見つからない"),
    INVALID_SEGMENT(422, "この列車では乗れない区間"),
    NOT_ON_SALE(422, "発売開始前"),
    DEPARTED(422, "発車後は予約・変更できない"),
    NO_FARE(422, "料金が登録されていない"),
    SOLD_OUT(409, "満席"),
    HOLD_EXPIRED(409, "仮押さえの期限切れ"),
    INVALID_STATE(409, "この状態の予約にはできない操作"),
    ALREADY_CHANGED(409, "変更は1回まで"),
    REQUEST_MISMATCH(422, "同じ依頼番号で、前回と内容が違う"),
    PAYMENT_DECLINED(402, "決済を断られた。別の支払方法で送り直せる"),
    PAYMENT_UNKNOWN(503, "決済の結果を確認できない。同じ購入を送り直すと、二重に請求せずに確かめる"),
    FARE_CHANGED(409, "処理の途中で料金が変わった。請求は取り消した");

    public final int httpStatus;
    public final String message;

    ErrorCode(int httpStatus, String message) {
        this.httpStatus = httpStatus;
        this.message = message;
    }
}
