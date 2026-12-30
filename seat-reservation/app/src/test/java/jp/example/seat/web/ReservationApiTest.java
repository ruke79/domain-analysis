package jp.example.seat.web;

import static org.hamcrest.Matchers.nullValue;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.header;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.jsonPath;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

import java.sql.Connection;
import javax.sql.DataSource;
import jp.example.seat.DbTest;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.webmvc.test.autoconfigure.AutoConfigureMockMvc;
import org.springframework.http.MediaType;
import org.springframework.test.web.servlet.MockMvc;
import org.springframework.test.web.servlet.request.MockHttpServletRequestBuilder;

@AutoConfigureMockMvc
class ReservationApiTest extends DbTest {
    @Autowired MockMvc mvc;
    @Autowired DataSource dataSource;

    static String trip(long run, int from, int to) {
        return "{\"runId\":%d,\"fromStation\":%d,\"toStation\":%d,\"seatClass\":\"ORDINARY\"}".formatted(run, from, to);
    }

    static MockHttpServletRequestBuilder hold(String key, String body) {
        return post("/api/reservations").header("Idempotency-Key", key).contentType(MediaType.APPLICATION_JSON).content(body);
    }

    @Test
    void 予約から払戻しまで() throws Exception {
        long run = train("2026-07-10T10:00+09:00", 6, 1, 0);
        mvc.perform(get("/api/runs/{r}/availability?fromStation=1&toStation=6&seatClass=ORDINARY", run)).andExpect(jsonPath("$.freeSeats").value(1));
        mvc.perform(hold("k1", trip(run, 1, 3))).andExpect(status().isCreated())
            .andExpect(jsonPath("$.reservationId").value(1)).andExpect(jsonPath("$.seatNo").value("O0001"))
            .andExpect(jsonPath("$.holdUntil").value("2026-07-01T01:10:00Z"));
        mvc.perform(hold("k1", trip(run, 1, 3))).andExpect(status().isOk()).andExpect(jsonPath("$.reservationId").value(1));
        mvc.perform(hold("k1", trip(run, 1, 4))).andExpect(status().is(422)).andExpect(jsonPath("$.code").value("REQUEST_MISMATCH"));
        mvc.perform(hold("k2", trip(run, 1, 3))).andExpect(status().isConflict()).andExpect(jsonPath("$.code").value("SOLD_OUT"));
        mvc.perform(post("/api/reservations/1/purchase")).andExpect(status().isOk()).andExpect(jsonPath("$.amount").value(2600));
        mvc.perform(post("/api/reservations/1/change").contentType(MediaType.APPLICATION_JSON).content(trip(run, 1, 6)))
            .andExpect(status().isOk()).andExpect(jsonPath("$.toStation").value(6));
        mvc.perform(get("/api/reservations/1")).andExpect(jsonPath("$.status").value("TICKETED")).andExpect(jsonPath("$.holdUntil").value(nullValue()));
        mvc.perform(post("/api/reservations/1/cancel")).andExpect(jsonPath("$.fee").value(340)).andExpect(jsonPath("$.refunded").value(4660));
    }

    @Test
    void 入力の誤りは400か404() throws Exception {
        long run = train("2026-07-10T10:00+09:00", 6, 1, 0);
        mvc.perform(post("/api/reservations").contentType(MediaType.APPLICATION_JSON).content(trip(run, 1, 3))).andExpect(status().isBadRequest());
        mvc.perform(hold(" ", trip(run, 1, 3))).andExpect(status().isBadRequest());
        mvc.perform(hold("k", "{\"runId\":1}")).andExpect(status().isBadRequest());
        mvc.perform(hold("k", trip(run, 1, 3).replace("ORDINARY", "FIRST"))).andExpect(status().isBadRequest());
        mvc.perform(get("/api/reservations/99")).andExpect(status().isNotFound()).andExpect(jsonPath("$.code").value("NOT_FOUND"));
    }

    @Test
    void ロックを待ちきれなければ503を返し何も残さない() throws Exception {
        long run = train("2026-07-10T10:00+09:00", 6, 1, 0);
        try (Connection other = dataSource.getConnection()) {
            other.setAutoCommit(false);
            other.createStatement().execute("SELECT 1 FROM run_seat FOR UPDATE");
            mvc.perform(hold("k", trip(run, 1, 3))).andExpect(status().isServiceUnavailable())
                .andExpect(jsonPath("$.code").value("BUSY")).andExpect(header().string("Retry-After", "1"));
            other.rollback();
        }
        mvc.perform(hold("k", trip(run, 1, 3))).andExpect(status().isCreated());
    }
}
