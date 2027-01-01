package jp.example.seat.service;

import java.time.Instant;
import java.util.Optional;
import jp.example.seat.domain.SeatClass;
import jp.example.seat.domain.Trip;
import jp.example.seat.store.SeatStore;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.dao.CannotAcquireLockException;
import org.springframework.stereotype.Component;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.TransactionDefinition;
import org.springframework.transaction.support.TransactionTemplate;

/** 席を1つ押さえる。ロックは混雑をさばくため、排他制約は二重販売を防ぐために使う。 */
@Component
public class SeatAllocator {
    private static final int MAX_CONFLICTS = 50;

    private enum Outcome { TAKEN, NO_SEAT, CONFLICT }
    private record Attempt(Outcome outcome, String seatNo) {}

    private final SeatStore seats;
    private final SeatPicker picker;
    private final TransactionTemplate savepoint;

    @Autowired
    public SeatAllocator(SeatStore seats, PlatformTransactionManager transactions) { this(seats, seats::lockBestSeat, transactions); }

    SeatAllocator(SeatStore seats, SeatPicker picker, PlatformTransactionManager transactions) {
        this.seats = seats;
        this.picker = picker;
        this.savepoint = new TransactionTemplate(transactions);
        this.savepoint.setPropagationBehavior(TransactionDefinition.PROPAGATION_NESTED);
    }

    /** @return 押さえた席の番号。満席なら空 */
    public Optional<String> allocate(long reservationId, Trip trip, SeatClass seatClass, Instant now, Instant holdUntil) {
        boolean wait = false;
        for (int conflicts = 0; conflicts < MAX_CONFLICTS; ) {
            Attempt attempt = attempt(reservationId, trip, seatClass, now, holdUntil, wait);
            switch (attempt.outcome()) {
                case TAKEN -> { return Optional.of(attempt.seatNo()); }
                case NO_SEAT -> {
                    if (wait) return Optional.empty();
                    wait = true;       // 残りは他の人が処理中の席だけかもしれない。結果を待ってから満席と答える
                }
                case CONFLICT -> conflicts++;
            }
        }
        throw new CannotAcquireLockException("座席の競合が続いた");
    }

    /**
     * 1席を試す。ロックを取った席が既に売れていたら、セーブポイントまで戻してロックを放す。
     * 持ったまま次の席を待つと、満席に近いときに互いに待ち合ってデッドロックになる。
     */
    private Attempt attempt(long reservationId, Trip trip, SeatClass seatClass, Instant now, Instant holdUntil, boolean wait) {
        return savepoint.execute(status -> {
            Optional<String> seat = picker.pick(trip.runId(), trip.segment(), seatClass, now, wait);
            if (seat.isEmpty()) return new Attempt(Outcome.NO_SEAT, null);
            seats.releaseExpired(trip.runId(), seat.get(), trip.segment(), now);
            if (seats.insertAllocation(reservationId, trip.runId(), seat.get(), trip.segment(), now, holdUntil)) {
                return new Attempt(Outcome.TAKEN, seat.get());
            }
            status.setRollbackOnly();
            return new Attempt(Outcome.CONFLICT, null);
        });
    }
}
