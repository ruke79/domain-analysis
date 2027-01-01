package jp.example.seat.domain;

/** 停車順の半開区間 [乗車, 降車)。名古屋で降りる人と名古屋から乗る人は重ならない。 */
public record Segment(int from, int to) {
    public Segment {
        if (from < 1 || from >= to) throw new IllegalArgumentException("区間が正しくない: " + from + "-" + to);
    }
}
