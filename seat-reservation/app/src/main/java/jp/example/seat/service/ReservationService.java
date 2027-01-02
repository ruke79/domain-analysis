package jp.example.seat.service;

import java.time.Duration;
import java.time.Instant;
import java.util.List;
import jp.example.seat.domain.Allocation;
import jp.example.seat.domain.ErrorCode;
import jp.example.seat.domain.RefundPolicy;
import jp.example.seat.domain.ReservationException;
import jp.example.seat.domain.SeatClass;
import jp.example.seat.domain.Trip;
import jp.example.seat.store.ReservationStore;
import jp.example.seat.store.SeatStore;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

/** 予約の操作。どれも1つのトランザクションで、途中で例外になれば全体が戻る。 */
@Service
public class ReservationService {
    static final Duration HOLD = Duration.ofMinutes(10);

    public record TripRequest(long runId, int fromStation, int toStation, SeatClass seatClass) {}
    public record HoldResult(ReservationView reservation, boolean created) {}
    public record Refund(int refunded, int fee) {}

    private final SeatStore seats;
    private final ReservationStore reservations;
    private final SeatAllocator allocator;
    private final TimeSource time;

    public ReservationService(SeatStore seats, ReservationStore reservations, SeatAllocator allocator, TimeSource time) {
        this.seats = seats;
        this.reservations = reservations;
        this.allocator = allocator;
        this.time = time;
    }

    /** 空席照会。表示用の目安で、予約は約束しない。 */
    @Transactional(readOnly = true)
    public int countFree(TripRequest request) {
        return seats.countFree(trip(request), request.seatClass(), time.now());
    }

    @Transactional(readOnly = true)
    public ReservationView get(long id) {
        return view(id, reservations.status(id).orElseThrow(() -> new ReservationException(ErrorCode.NOT_FOUND)));
    }

    /** 仮押さえ。同じ依頼番号の再送には、新しい席を取らずに今の予約を返す。 */
    @Transactional
    public HoldResult hold(String requestId, TripRequest request) {
        Trip trip = trip(request);
        var inserted = reservations.insert(requestId);
        if (inserted.isEmpty()) return new HoldResult(resent(reservations.idOf(requestId), trip, request.seatClass()), false);

        long id = inserted.get();
        Instant now = time.now();
        trip.requireSellable(now);
        allocator.allocate(id, trip, request.seatClass(), now, now.plus(HOLD))
            .orElseThrow(() -> new ReservationException(ErrorCode.SOLD_OUT));
        return new HoldResult(view(id, "HELD"), true);
    }

    private ReservationView resent(long id, Trip trip, SeatClass seatClass) {
        Allocation first = reservations.allocations(id).getFirst();
        // 別の予約に同じ依頼番号を使っている。黙って前の席を返すと、客は違う列車の予約を持つことになる
        if (first.runId() != trip.runId() || !first.segment().equals(trip.segment()) || first.seatClass() != seatClass) {
            throw new ReservationException(ErrorCode.REQUEST_MISMATCH);
        }
        return get(id);
    }

    /** 期限内の仮押さえの料金。請求の前に確かめる。 */
    @Transactional(readOnly = true)
    public int fareOfHold(long id) {
        Allocation held = reservations.allocations(id).getLast();
        if (!held.active() || held.holdUntil() == null || !held.holdUntil().isAfter(time.now())) throw new ReservationException(ErrorCode.HOLD_EXPIRED);
        return held.requireFare();
    }

    /** 発券。決済が済んでから呼ぶ({@link PurchaseService})。@return 受け取った料金 */
    @Transactional
    public int purchase(long id) {
        requireStatus(id, "HELD");
        Instant now = time.now();                 // ロックを待った後の時刻で、期限を判定する
        if (!reservations.confirmHold(id, now)) throw new ReservationException(ErrorCode.HOLD_EXPIRED);
        int fare = active(reservations.allocations(id)).requireFare();
        reservations.setStatus(id, "TICKETED");
        reservations.addPayment(id, "SALE", fare, now);
        return fare;
    }

    /** 発券済みの券の変更(1回まで)。先に元の席を放すので、同じ席の区間延長もできる。 */
    @Transactional
    public ReservationView change(long id, TripRequest request) {
        Trip trip = trip(request);
        requireStatus(id, "TICKETED");
        Instant now = time.now();
        List<Allocation> before = reservations.allocations(id);
        if (before.stream().anyMatch(a -> "CHANGED".equals(a.releaseReason()))) throw new ReservationException(ErrorCode.ALREADY_CHANGED);
        Allocation old = active(before);
        if (!now.isBefore(old.departAt())) throw new ReservationException(ErrorCode.DEPARTED);
        trip.requireSellable(now);

        reservations.release(id, "CHANGED", now);
        allocator.allocate(id, trip, request.seatClass(), now, null)
            .orElseThrow(() -> new ReservationException(ErrorCode.SOLD_OUT));
        int diff = active(reservations.allocations(id)).requireFare() - old.requireFare();
        if (diff != 0) reservations.addPayment(id, diff > 0 ? "SALE" : "REFUND", diff, now);
        return view(id, "TICKETED");
    }

    /** 取消・払戻し。変更済みの券は、変更前の券に対する変更時刻の手数料と比べて高い方を取る。 */
    @Transactional
    public Refund cancel(long id) {
        String status = lock(id);
        if (status.equals("CANCELLED")) throw new ReservationException(ErrorCode.INVALID_STATE);
        Instant now = time.now();
        Refund refund = new Refund(0, 0);
        if (status.equals("TICKETED")) {
            List<Allocation> all = reservations.allocations(id);
            int fare = active(all).requireFare();
            int fee = all.stream()
                .mapToInt(a -> RefundPolicy.fee(a.requireFare(), a.departAt(), a.active() ? now : a.releasedAt()))
                .max().orElseThrow();
            fee = Math.min(fee, fare);
            // 売上は消さず、返金と手数料の2行を足す
            reservations.addPayment(id, "REFUND", -fare, now);
            reservations.addPayment(id, "FEE", fee, now);
            refund = new Refund(fare - fee, fee);
        }
        reservations.release(id, "CANCELLED", now);
        reservations.setStatus(id, "CANCELLED");
        return refund;
    }

    private Trip trip(TripRequest r) {
        return seats.findTrip(r.runId(), r.fromStation(), r.toStation()).orElseThrow(() -> new ReservationException(ErrorCode.INVALID_SEGMENT));
    }

    private String lock(long id) {
        return reservations.lockStatus(id).orElseThrow(() -> new ReservationException(ErrorCode.NOT_FOUND));
    }

    private void requireStatus(long id, String expected) {
        if (!lock(id).equals(expected)) throw new ReservationException(ErrorCode.INVALID_STATE);
    }

    private static Allocation active(List<Allocation> all) {
        return all.stream().filter(Allocation::active).findFirst().orElseThrow();
    }

    private ReservationView view(long id, String status) {
        return ReservationView.of(id, status, reservations.allocations(id).getLast());
    }
}
