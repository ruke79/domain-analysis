package jp.example.seat.service;

import java.time.Instant;
import java.util.Optional;
import jp.example.seat.domain.SeatClass;
import jp.example.seat.domain.Segment;

/** 席の選び方とロックの取り方。測定で別の方式と比べるために分けている。 */
@FunctionalInterface
public interface SeatPicker {
    Optional<String> pick(long runId, Segment segment, SeatClass seatClass, Instant now, boolean wait);
}
