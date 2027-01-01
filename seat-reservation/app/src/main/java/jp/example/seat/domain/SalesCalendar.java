package jp.example.seat.domain;

import java.time.Instant;
import java.time.LocalDate;
import java.time.ZoneId;

public final class SalesCalendar {
    public static final ZoneId JST = ZoneId.of("Asia/Tokyo");

    private SalesCalendar() {}

    /** 発売開始: 始発駅を出発する日の1か月前の10時。前月に同じ日がなければ、当月1日。 */
    public static Instant onSaleAt(LocalDate serviceDate) {
        LocalDate day = serviceDate.minusMonths(1);
        if (day.getDayOfMonth() != serviceDate.getDayOfMonth()) day = serviceDate.withDayOfMonth(1);
        return day.atTime(10, 0).atZone(JST).toInstant();
    }
}
