package jp.example.seat.service;

import java.time.Instant;
import jp.example.seat.domain.Allocation;
import jp.example.seat.domain.SeatClass;

/** 予約と、最新の割り当て。holdUntil は仮押さえのときだけ入る。 */
public record ReservationView(long reservationId, String status, long runId, int fromStation, int toStation,
                              SeatClass seatClass, String seatNo, Instant holdUntil) {
    static ReservationView of(long id, String status, Allocation a) {
        return new ReservationView(id, status, a.runId(), a.fromStation(), a.toStation(), a.seatClass(), a.seatNo(), a.holdUntil());
    }
}
