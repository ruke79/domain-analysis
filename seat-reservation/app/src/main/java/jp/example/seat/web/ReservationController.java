package jp.example.seat.web;

import jakarta.validation.Valid;
import jakarta.validation.constraints.NotBlank;
import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Size;
import jp.example.seat.domain.SeatClass;
import jp.example.seat.service.ReservationService;
import jp.example.seat.service.ReservationService.Refund;
import jp.example.seat.service.ReservationService.TripRequest;
import jp.example.seat.service.ReservationView;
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
@RequestMapping("/api")
public class ReservationController {
    public record TripBody(@NotNull Long runId, @NotNull Integer fromStation, @NotNull Integer toStation, @NotNull SeatClass seatClass) {
        TripRequest toRequest() { return new TripRequest(runId, fromStation, toStation, seatClass); }
    }
    public record Availability(int freeSeats) {}
    public record Purchased(int amount) {}

    private final ReservationService service;

    public ReservationController(ReservationService service) { this.service = service; }

    @GetMapping("/runs/{runId}/availability")
    public Availability availability(@PathVariable long runId, @RequestParam int fromStation, @RequestParam int toStation,
                                     @RequestParam SeatClass seatClass) {
        return new Availability(service.countFree(new TripRequest(runId, fromStation, toStation, seatClass)));
    }

    /** 新しく押さえたら 201、再送なら 200。 */
    @PostMapping("/reservations")
    public ResponseEntity<ReservationView> hold(@RequestHeader("Idempotency-Key") @NotBlank @Size(max = 100) String key,
                                                @Valid @RequestBody TripBody body) {
        var result = service.hold(key, body.toRequest());
        return ResponseEntity.status(result.created() ? 201 : 200).body(result.reservation());
    }

    @GetMapping("/reservations/{id}")
    public ReservationView get(@PathVariable long id) { return service.get(id); }

    @PostMapping("/reservations/{id}/purchase")
    public Purchased purchase(@PathVariable long id) { return new Purchased(service.purchase(id)); }

    @PostMapping("/reservations/{id}/change")
    public ReservationView change(@PathVariable long id, @Valid @RequestBody TripBody body) { return service.change(id, body.toRequest()); }

    @PostMapping("/reservations/{id}/cancel")
    public Refund cancel(@PathVariable long id) { return service.cancel(id); }
}
