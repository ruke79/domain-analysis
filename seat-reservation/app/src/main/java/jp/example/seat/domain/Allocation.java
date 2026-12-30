package jp.example.seat.domain;

import java.time.Instant;

/**
 * 座席の割り当て。変更すると、放した割り当てを残したまま新しい割り当てが増える。
 *
 * @param fare       その区間の料金。登録されていなければ null
 * @param holdUntil  仮押さえの期限。null は発券済み
 * @param releasedAt 席を放した時刻。null は有効
 */
public record Allocation(long id, long runId, String seatNo, SeatClass seatClass, Segment segment, int fromStation, int toStation,
                         Instant departAt, Integer fare, Instant holdUntil, Instant releasedAt, String releaseReason) {

    public boolean active() { return releasedAt == null; }

    public int requireFare() {
        if (fare == null) throw new ReservationException(ErrorCode.NO_FARE);
        return fare;
    }
}
