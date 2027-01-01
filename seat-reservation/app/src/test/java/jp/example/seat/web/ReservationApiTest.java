package jp.example.seat.web;

import static org.assertj.core.api.Assertions.assertThat;
import static org.hamcrest.Matchers.nullValue;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.header;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.jsonPath;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

import com.jayway.jsonpath.JsonPath;
import java.sql.Connection;
import java.util.List;
import java.util.UUID;
import javax.sql.DataSource;
import jp.example.seat.DbTest;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.webmvc.test.autoconfigure.AutoConfigureMockMvc;
import org.springframework.http.MediaType;
import org.springframework.security.crypto.bcrypt.BCryptPasswordEncoder;
import org.springframework.test.web.servlet.MockMvc;
import org.springframework.test.web.servlet.ResultActions;
import org.springframework.test.web.servlet.request.MockHttpServletRequestBuilder;

@AutoConfigureMockMvc
class ReservationApiTest extends DbTest {
    static final String PASSWORD = "correct horse", HASH = new BCryptPasswordEncoder(4).encode(PASSWORD);
    @Autowired MockMvc mvc;
    @Autowired DataSource dataSource;
    String taro, hanako;

    @BeforeEach
    void logIn() throws Exception {
        jdbc.sql("INSERT INTO member (login_id, password_hash) VALUES ('taro', :h), ('hanako', :h)").param("h", HASH).update();
        taro = token("taro");
        hanako = token("hanako");
    }

    static MockHttpServletRequestBuilder json(String path, String body) { return post(path).contentType(MediaType.APPLICATION_JSON).content(body); }

    static MockHttpServletRequestBuilder login(String id, String password) {
        return json("/api/login", "{\"loginId\":\"%s\",\"password\":\"%s\"}".formatted(id, password));
    }

    String token(String id) throws Exception {
        return "Bearer " + JsonPath.read(mvc.perform(login(id, PASSWORD)).andExpect(status().isOk()).andReturn().getResponse().getContentAsString(), "$.accessToken");
    }

    ResultActions as(String token, MockHttpServletRequestBuilder request) throws Exception { return mvc.perform(request.header("Authorization", token)); }

    static String trip(long run, int from, int to) {
        return "{\"runId\":%d,\"fromStation\":%d,\"toStation\":%d,\"seatClass\":\"ORDINARY\"}".formatted(run, from, to);
    }

    static MockHttpServletRequestBuilder hold(String key, String body) { return json("/api/reservations", body).header("Idempotency-Key", key); }

    static MockHttpServletRequestBuilder purchase(String path) { return json(path + "/purchase", "{\"paymentToken\":\"tok\"}"); }

    /** 仮押さえして、その予約のパスを返す。 */
    String held(String token, String key, String trip) throws Exception {
        String body = as(token, hold(key, trip)).andExpect(status().isCreated()).andReturn().getResponse().getContentAsString();
        return "/api/reservations/" + JsonPath.read(body, "$.reservationId");
    }

    @Test
    void 予約から払戻しまで() throws Exception {
        long run = train("2026-07-10T10:00+09:00", 6, 1, 0);
        mvc.perform(get("/api/runs/{r}/availability?fromStation=1&toStation=6&seatClass=ORDINARY", run)).andExpect(jsonPath("$.freeSeats").value(1));
        String path = held(taro, "k1", trip(run, 1, 3));
        as(taro, hold("k1", trip(run, 1, 3))).andExpect(status().isOk()).andExpect(jsonPath("$.reservationId").value(path.substring(18)))
            .andExpect(jsonPath("$.seatNo").value("O0001")).andExpect(jsonPath("$.holdUntil").value("2026-07-01T01:10:00Z"));
        as(taro, hold("k1", trip(run, 1, 4))).andExpect(status().is(422)).andExpect(jsonPath("$.code").value("REQUEST_MISMATCH"));
        as(taro, hold("k2", trip(run, 1, 3))).andExpect(status().isConflict()).andExpect(jsonPath("$.code").value("SOLD_OUT"));
        as(taro, purchase(path)).andExpect(status().isOk()).andExpect(jsonPath("$.amount").value(2600));
        as(taro, json(path + "/change", trip(run, 1, 6))).andExpect(status().isOk()).andExpect(jsonPath("$.toStation").value(6));
        as(taro, get(path)).andExpect(jsonPath("$.status").value("TICKETED")).andExpect(jsonPath("$.holdUntil").value(nullValue()));
        as(taro, post(path + "/cancel")).andExpect(jsonPath("$.fee").value(340)).andExpect(jsonPath("$.refunded").value(4660));
    }

    @Test
    void 他人の予約は見ることも操作することもできない() throws Exception {
        long run = train("2026-07-10T10:00+09:00", 6, 2, 0);
        String path = held(taro, "same-key", trip(run, 1, 6));
        for (var request : List.of(get(path), purchase(path), json(path + "/change", trip(run, 1, 3)), post(path + "/cancel"))) {
            as(hanako, request).andExpect(status().isNotFound()).andExpect(jsonPath("$.code").value("NOT_FOUND"));
        }
        // 依頼番号が重なっても、他人の予約は返らず、自分の席が取れる
        assertThat(held(hanako, "same-key", trip(run, 1, 6))).isNotEqualTo(path);
        as(taro, get(path)).andExpect(jsonPath("$.status").value("HELD"));
    }

    @Test
    void ログインしていなければ空席照会しかできない() throws Exception {
        long run = train("2026-07-10T10:00+09:00", 6, 1, 0);
        String path = held(taro, "k", trip(run, 1, 6));
        for (var request : List.of(hold("k", trip(run, 1, 6)), get(path), purchase(path), post(path + "/cancel"))) {
            mvc.perform(request).andExpect(status().isUnauthorized());
        }
        as(taro.substring(0, taro.lastIndexOf('.') + 1) + "AAAA", get(path)).andExpect(status().isUnauthorized());      // 署名が違う
        for (var request : List.of(login("taro", "wrong"), login("nobody", PASSWORD))) {
            mvc.perform(request).andExpect(status().isUnauthorized()).andExpect(jsonPath("$.code").value("LOGIN_FAILED"));
        }
    }

    @Test
    void 入力の誤りは400か404() throws Exception {
        long run = train("2026-07-10T10:00+09:00", 6, 1, 0);
        as(taro, json("/api/reservations", trip(run, 1, 3))).andExpect(status().isBadRequest());
        as(taro, hold(" ", trip(run, 1, 3))).andExpect(status().isBadRequest());
        as(taro, hold("k", "{\"runId\":1}")).andExpect(status().isBadRequest());
        as(taro, hold("k", trip(run, 1, 3).replace("ORDINARY", "FIRST"))).andExpect(status().isBadRequest());
        as(taro, get("/api/reservations/1")).andExpect(status().isBadRequest());
        as(taro, get("/api/reservations/" + UUID.randomUUID())).andExpect(status().isNotFound()).andExpect(jsonPath("$.code").value("NOT_FOUND"));
    }

    @Test
    void ロックを待ちきれなければ503を返し何も残さない() throws Exception {
        long run = train("2026-07-10T10:00+09:00", 6, 1, 0);
        try (Connection other = dataSource.getConnection()) {
            other.setAutoCommit(false);
            other.createStatement().execute("SELECT 1 FROM run_seat FOR UPDATE");
            as(taro, hold("k", trip(run, 1, 3))).andExpect(status().isServiceUnavailable())
                .andExpect(jsonPath("$.code").value("BUSY")).andExpect(header().string("Retry-After", "1"));
            other.rollback();
        }
        as(taro, hold("k", trip(run, 1, 3))).andExpect(status().isCreated());
    }

    @Test
    void 仕様書に全ての操作とログインの要否が載る() throws Exception {
        mvc.perform(get("/v3/api-docs")).andExpect(status().isOk())
            .andExpect(jsonPath("$.paths.length()").value(7))
            .andExpect(jsonPath("$.paths['/api/reservations/{id}/purchase'].post.security[0].token").exists())
            .andExpect(jsonPath("$.paths['/api/reservations/{id}'].get.parameters.length()").value(1))       // 会員の番号は載せない
            .andExpect(jsonPath("$.paths['/api/runs/{runId}/availability'].get.security").doesNotExist());
    }
}
