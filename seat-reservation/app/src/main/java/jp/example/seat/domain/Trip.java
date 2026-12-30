package jp.example.seat.domain;

import java.time.Instant;
import java.time.LocalDate;

/** ある列車の、ある区間の乗車。 */
public record Trip(long runId, Segment segment, Instant departAt, LocalDate serviceDate) {

    /** いま売れるか。予約と変更の両方で確かめる。 */
    public void requireSellable(Instant now) {
        if (!now.isBefore(departAt)) throw new ReservationException(ErrorCode.DEPARTED);
        if (now.isBefore(SalesCalendar.onSaleAt(serviceDate))) throw new ReservationException(ErrorCode.NOT_ON_SALE);
    }
}
