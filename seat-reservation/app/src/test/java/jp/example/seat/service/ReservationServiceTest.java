package jp.example.seat.service;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import java.util.List;
import jp.example.seat.DbTest;
import jp.example.seat.domain.ErrorCode;
import jp.example.seat.domain.ReservationException;
import jp.example.seat.service.ReservationService.Refund;
import jp.example.seat.service.ReservationService.TripRequest;
import org.assertj.core.api.ThrowableAssert.ThrowingCallable;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;

/** ../sql/scenario.sql と同じ場面を、アプリの側で確かめる。 */
class ReservationServiceTest extends DbTest {
    @Autowired ReservationService service;

    ReservationView hold(String id, TripRequest trip) { return service.hold(id, trip).reservation(); }

    static void rejected(ErrorCode code, ThrowingCallable call) {
        assertThatThrownBy(call).isInstanceOfSatisfying(ReservationException.class, e -> assertThat(e.code).isEqualTo(code));
    }

    List<Integer> payments(long id) {
        return jdbc.sql("SELECT amount FROM payment_entry WHERE reservation_id = :id ORDER BY entry_id").param("id", id).query(Integer.class).list();
    }

    @Test
    void 降りる駅から先を同じ席で売れる() {
        long run = train("2026-07-10T10:00+09:00", 6, 2, 0);
        assertThat(hold("a", ordinary(run, 1, 4)).seatNo()).isEqualTo("O0001");
        assertThat(hold("b", ordinary(run, 4, 6)).seatNo()).isEqualTo("O0001");
        assertThat(hold("c", ordinary(run, 3, 5)).seatNo()).isEqualTo("O0002");
    }

    @Test
    void どの駅間にも空席があっても通しでは満席になる() {
        long run = train("2026-07-10T10:00+09:00", 6, 2, 0);
        long first = hold("a", ordinary(run, 1, 3)).reservationId();
        hold("b", ordinary(run, 1, 3));
        hold("c", ordinary(run, 3, 6));
        long last = hold("d", ordinary(run, 3, 6)).reservationId();
        service.cancel(first);
        service.cancel(last);
        for (int i = 1; i < 6; i++) assertThat(service.countFree(ordinary(run, i, i + 1))).isEqualTo(1);
        assertThat(service.countFree(ordinary(run, 1, 6))).isZero();
        rejected(ErrorCode.SOLD_OUT, () -> service.hold("e", ordinary(run, 1, 6)));
        // 断った予約は残らないので、同じ依頼番号で取り直せる
        assertThat(service.hold("e", ordinary(run, 1, 2)).created()).isTrue();
    }

    @Test
    void 期限切れの席は別の人が取れ元の人は購入できない() {
        long run = train("2026-07-10T10:00+09:00", 6, 1, 0);
        long expired = hold("a", ordinary(run, 1, 6)).reservationId();
        at("2026-07-01T10:09:59+09:00");
        rejected(ErrorCode.SOLD_OUT, () -> service.hold("b", ordinary(run, 1, 6)));
        at("2026-07-01T10:10+09:00");
        // まだ誰にも取られていなくても、期限を過ぎたら購入できない
        rejected(ErrorCode.HOLD_EXPIRED, () -> service.purchase(expired));
        long next = hold("b", ordinary(run, 1, 6)).reservationId();
        rejected(ErrorCode.HOLD_EXPIRED, () -> service.purchase(expired));
        assertThat(service.purchase(next)).isEqualTo(5000);
        rejected(ErrorCode.INVALID_STATE, () -> service.purchase(next));
        assertThat(payments(next)).containsExactly(5000);
    }

    @Test
    void 再送には同じ予約を返し内容が違えば断る() {
        long run = train("2026-07-10T10:00+09:00", 6, 2, 1);
        var first = service.hold("a", ordinary(run, 1, 3));
        var again = service.hold("a", ordinary(run, 1, 3));
        assertThat(first.created()).isTrue();
        assertThat(again.created()).isFalse();
        assertThat(again.reservation()).isEqualTo(first.reservation());
        rejected(ErrorCode.REQUEST_MISMATCH, () -> service.hold("a", ordinary(run, 1, 4)));
        assertThat(count("SELECT count(*) FROM seat_allocation")).isEqualTo(1);
    }

    @Test
    void 変更先が満席なら元の席を失わず空いていれば差額を精算する() {
        long full = train("2026-07-10T10:00+09:00", 6, 1, 0);
        long other = train("2026-07-10T11:00+09:00", 6, 1, 0);
        long id = hold("a", ordinary(full, 1, 4)).reservationId();
        rejected(ErrorCode.INVALID_STATE, () -> service.change(id, ordinary(other, 1, 6)));   // 購入前
        service.purchase(id);
        long blocker = hold("b", ordinary(other, 5, 6)).reservationId();
        rejected(ErrorCode.SOLD_OUT, () -> service.change(id, ordinary(other, 1, 6)));
        assertThat(service.get(id).runId()).isEqualTo(full);
        assertThat(count("SELECT count(*) FROM seat_allocation WHERE released_at IS NULL")).isEqualTo(2);
        service.cancel(blocker);
        assertThat(service.change(id, ordinary(other, 1, 6)).runId()).isEqualTo(other);
        rejected(ErrorCode.ALREADY_CHANGED, () -> service.change(id, ordinary(full, 1, 4)));
        assertThat(payments(id)).containsExactly(3400, 1600);
    }

    @Test
    void 同じ席のまま区間を延ばせる() {
        long run = train("2026-07-10T10:00+09:00", 6, 1, 0);
        long id = hold("a", ordinary(run, 1, 3)).reservationId();
        service.purchase(id);
        assertThat(service.change(id, ordinary(run, 1, 6)).toStation()).isEqualTo(6);
    }

    @Test
    void 変更先も発車前で発売中の列車に限る() {
        long mine = train("2026-07-10T12:00+09:00", 6, 1, 0);
        long departed = train("2026-07-01T09:00+09:00", 6, 1, 0);
        long future = train("2026-08-10T10:00+09:00", 6, 1, 0);
        long id = hold("a", ordinary(mine, 1, 3)).reservationId();
        service.purchase(id);
        rejected(ErrorCode.DEPARTED, () -> service.change(id, ordinary(departed, 1, 3)));
        rejected(ErrorCode.NOT_ON_SALE, () -> service.change(id, ordinary(future, 1, 3)));
        assertThat(service.get(id).runId()).isEqualTo(mine);
    }

    @Test
    void 払戻手数料は請求した日で変わる() {
        long run = train("2026-07-10T10:00+09:00", 6, 4, 0);
        long early = hold("a", ordinary(run, 1, 3)).reservationId();
        long late = hold("b", ordinary(run, 1, 3)).reservationId();
        long after = hold("c", ordinary(run, 1, 3)).reservationId();
        long unpaid = hold("d", ordinary(run, 1, 3)).reservationId();
        for (long id : new long[] {early, late, after}) service.purchase(id);
        assertThat(service.cancel(unpaid)).isEqualTo(new Refund(0, 0));
        at("2026-07-08T23:59+09:00");
        assertThat(service.cancel(early)).isEqualTo(new Refund(2260, 340));
        at("2026-07-09T00:00+09:00");
        assertThat(service.cancel(late)).isEqualTo(new Refund(1820, 780));
        at("2026-07-10T10:00+09:00");
        assertThat(service.cancel(after)).isEqualTo(new Refund(0, 2600));
        rejected(ErrorCode.INVALID_STATE, () -> service.cancel(after));
        assertThat(payments(late)).containsExactly(2600, -2600, 780);
    }

    @Test
    void 前日に先の列車へ変更しても手数料は3割のまま() {
        long run = train("2026-07-10T10:00+09:00", 6, 1, 0);
        long later = train("2026-07-30T10:00+09:00", 6, 1, 0);
        long id = hold("a", ordinary(run, 1, 6)).reservationId();
        service.purchase(id);
        at("2026-07-09T12:00+09:00");
        service.change(id, ordinary(later, 1, 6));
        assertThat(service.cancel(id).fee()).isEqualTo(1500);
    }

    @Test
    void 売れない予約を断る() {
        long run = train("2026-07-10T10:00+09:00", 6, 1, 0);
        rejected(ErrorCode.INVALID_SEGMENT, () -> service.hold("a", ordinary(run, 3, 1)));
        rejected(ErrorCode.INVALID_SEGMENT, () -> service.hold("a", ordinary(run, 1, 9)));
        rejected(ErrorCode.INVALID_SEGMENT, () -> service.hold("a", ordinary(999, 1, 2)));
        rejected(ErrorCode.NOT_FOUND, () -> service.purchase(999));
        at("2026-06-10T09:59:59+09:00");
        rejected(ErrorCode.NOT_ON_SALE, () -> service.hold("a", ordinary(run, 1, 2)));
        at("2026-07-10T10:00+09:00");
        rejected(ErrorCode.DEPARTED, () -> service.hold("a", ordinary(run, 1, 2)));
        assertThat(service.hold("a", ordinary(run, 2, 3)).created()).isTrue();       // 途中駅はまだ発車していない
    }
}
