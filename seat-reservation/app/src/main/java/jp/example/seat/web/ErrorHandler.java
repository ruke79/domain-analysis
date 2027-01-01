package jp.example.seat.web;

import jp.example.seat.domain.ReservationException;
import org.springframework.dao.PessimisticLockingFailureException;
import org.springframework.http.HttpStatus;
import org.springframework.http.ProblemDetail;
import org.springframework.http.ResponseEntity;
import org.springframework.security.core.AuthenticationException;
import org.springframework.web.bind.annotation.ExceptionHandler;
import org.springframework.web.bind.annotation.RestControllerAdvice;

@RestControllerAdvice
public class ErrorHandler {

    /** 端末は文言ではなく code で判断する。 */
    @ExceptionHandler
    ProblemDetail rejected(ReservationException e) {
        ProblemDetail problem = ProblemDetail.forStatusAndDetail(HttpStatus.valueOf(e.code.httpStatus), e.getMessage());
        problem.setProperty("code", e.code.name());
        return problem;
    }

    /** ログインの失敗。ログイン名とパスワードのどちらが違うかは知らせない。 */
    @ExceptionHandler
    ProblemDetail loginFailed(AuthenticationException e) {
        ProblemDetail problem = ProblemDetail.forStatusAndDetail(HttpStatus.UNAUTHORIZED, "ログインできない");
        problem.setProperty("code", "LOGIN_FAILED");
        return problem;
    }

    /** ロック待ちの時間切れとデッドロック。何も記録されていないので、同じ依頼番号で送り直してよい。 */
    @ExceptionHandler
    ResponseEntity<ProblemDetail> busy(PessimisticLockingFailureException e) {
        ProblemDetail problem = ProblemDetail.forStatusAndDetail(HttpStatus.SERVICE_UNAVAILABLE, "混み合っている。時間をおいて送り直す");
        problem.setProperty("code", "BUSY");
        return ResponseEntity.status(HttpStatus.SERVICE_UNAVAILABLE).header("Retry-After", "1").body(problem);
    }
}
