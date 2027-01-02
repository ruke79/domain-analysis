package jp.example.seat.service;

import java.time.Instant;
import java.util.UUID;
import jp.example.seat.domain.ErrorCode;
import jp.example.seat.domain.ReservationException;
import jp.example.seat.domain.SeatClass;
import jp.example.seat.service.ReservationService.Refund;
import jp.example.seat.service.ReservationService.TripRequest;
import jp.example.seat.store.OwnerStore;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

/**
 * 会員から見た予約。外に見せる番号と中の番号を読み替え、本人の予約だけを扱う。
 * 他人の予約は「見つからない」と答え、あることも知らせない。
 */
@Service
public class BookingService {
    public record Booking(UUID reservationId, String status, long runId, int fromStation, int toStation,
                          SeatClass seatClass, String seatNo, Instant holdUntil) {
        static Booking of(UUID id, ReservationView v) {
            return new Booking(id, v.status(), v.runId(), v.fromStation(), v.toStation(), v.seatClass(), v.seatNo(), v.holdUntil());
        }
    }
    public record HoldResult(Booking booking, boolean created) {}

    private final ReservationService service;
    private final PurchaseService purchases;
    private final OwnerStore owners;

    public BookingService(ReservationService service, PurchaseService purchases, OwnerStore owners) {
        this.service = service;
        this.purchases = purchases;
        this.owners = owners;
    }

    /** 依頼番号は会員ごとに分ける。分けないと、同じ番号を送った別の会員に他人の予約を返してしまう。 */
    @Transactional
    public HoldResult hold(long memberId, String requestId, TripRequest trip) {
        var held = service.hold(memberId + ":" + requestId, trip);
        long id = held.reservation().reservationId();
        if (held.created()) owners.insert(id, memberId);
        return new HoldResult(Booking.of(owners.publicIdOf(id), held.reservation()), held.created());
    }

    public Booking get(long memberId, UUID publicId) { return Booking.of(publicId, service.get(own(memberId, publicId))); }

    public int purchase(long memberId, UUID publicId, String paymentToken) { return purchases.purchase(own(memberId, publicId), paymentToken); }

    public Booking change(long memberId, UUID publicId, TripRequest trip) {
        return Booking.of(publicId, service.change(own(memberId, publicId), trip));
    }

    public Refund cancel(long memberId, UUID publicId) { return service.cancel(own(memberId, publicId)); }

    private long own(long memberId, UUID publicId) {
        return owners.find(memberId, publicId).orElseThrow(() -> new ReservationException(ErrorCode.NOT_FOUND));
    }
}
