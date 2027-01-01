package jp.example.seat.service;

import java.time.Instant;

@FunctionalInterface
public interface TimeSource {
    Instant now();
}
