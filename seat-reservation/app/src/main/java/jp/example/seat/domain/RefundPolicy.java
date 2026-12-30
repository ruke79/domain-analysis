package jp.example.seat.domain;

import java.time.Instant;
import java.time.LocalDate;

public final class RefundPolicy {
    private static final int MIN_FEE = 340;

    private RefundPolicy() {}

    /** 払戻手数料: 出発日の2日前まで340円、それ以後は出発時刻まで3割(最低340円、10円未満は切り捨て)、発車後は全額。 */
    public static int fee(int fare, Instant departAt, Instant requestedAt) {
        if (!requestedAt.isBefore(departAt)) return fare;
        LocalDate departDay = departAt.atZone(SalesCalendar.JST).toLocalDate();
        LocalDate requestDay = requestedAt.atZone(SalesCalendar.JST).toLocalDate();
        int fee = requestDay.isAfter(departDay.minusDays(2)) ? Math.max(MIN_FEE, fare * 3 / 100 * 10) : MIN_FEE;
        return Math.min(fare, fee);
    }
}
