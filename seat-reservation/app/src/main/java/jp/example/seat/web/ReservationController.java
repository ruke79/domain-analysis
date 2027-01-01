package jp.example.seat.web;

import io.swagger.v3.oas.annotations.Operation;
import io.swagger.v3.oas.annotations.security.SecurityRequirement;
import io.swagger.v3.oas.annotations.tags.Tag;
import jakarta.validation.Valid;
import jakarta.validation.constraints.NotBlank;
import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Size;
import java.util.UUID;
import jp.example.seat.domain.SeatClass;
import jp.example.seat.service.BookingService.Booking;
import jp.example.seat.service.BookingService;
import jp.example.seat.service.ReservationService.Refund;
import jp.example.seat.service.ReservationService.TripRequest;
import jp.example.seat.service.ReservationService;
import org.springframework.http.ResponseEntity;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestHeader;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;

@RestController
@Tag(name = "予約")
@RequestMapping("/api")
public class ReservationController {
    public record TripBody(@NotNull Long runId, @NotNull Integer fromStation, @NotNull Integer toStation, @NotNull SeatClass seatClass) {
        TripRequest toRequest() { return new TripRequest(runId, fromStation, toStation, seatClass); }
    }
    public record Availability(int freeSeats) {}
    public record Payment(@NotBlank @Size(max = 200) String paymentToken) {}
    public record Purchased(int amount) {}

    private final ReservationService service;
    private final BookingService bookings;

    public ReservationController(ReservationService service, BookingService bookings) {
        this.service = service;
        this.bookings = bookings;
    }

    @GetMapping("/runs/{runId}/availability")
    @Operation(summary = "空席の数", description = "表示用の目安。ログインは要らない")
    public Availability availability(@PathVariable long runId, @RequestParam int fromStation, @RequestParam int toStation,
                                     @RequestParam SeatClass seatClass) {
        return new Availability(service.countFree(new TripRequest(runId, fromStation, toStation, seatClass)));
    }

    @PostMapping("/reservations")
    @SecurityRequirement(name = "token")
    @Operation(summary = "仮押さえ(10分)", description = "新しく押さえたら 201、同じ Idempotency-Key の再送なら席を増やさずに 200")
    public ResponseEntity<Booking> hold(@Member long member, @RequestHeader("Idempotency-Key") @NotBlank @Size(max = 100) String key,
                                        @Valid @RequestBody TripBody body) {
        var result = bookings.hold(member, key, body.toRequest());
        return ResponseEntity.status(result.created() ? 201 : 200).body(result.booking());
    }

    @GetMapping("/reservations/{id}")
    @SecurityRequirement(name = "token")
    @Operation(summary = "予約と最新の席")
    public Booking get(@Member long member, @PathVariable UUID id) { return bookings.get(member, id); }

    @PostMapping("/reservations/{id}/purchase")
    @SecurityRequirement(name = "token")
    @Operation(summary = "購入", description = "何度送っても請求は1回。PAYMENT_UNKNOWN なら、そのまま送り直す")
    public Purchased purchase(@Member long member, @PathVariable UUID id, @Valid @RequestBody Payment payment) {
        return new Purchased(bookings.purchase(member, id, payment.paymentToken()));
    }

    @PostMapping("/reservations/{id}/change")
    @SecurityRequirement(name = "token")
    @Operation(summary = "変更(1回まで)")
    public Booking change(@Member long member, @PathVariable UUID id, @Valid @RequestBody TripBody body) {
        return bookings.change(member, id, body.toRequest());
    }

    @PostMapping("/reservations/{id}/cancel")
    @SecurityRequirement(name = "token")
    @Operation(summary = "取消・払戻し")
    public Refund cancel(@Member long member, @PathVariable UUID id) { return bookings.cancel(member, id); }
}
