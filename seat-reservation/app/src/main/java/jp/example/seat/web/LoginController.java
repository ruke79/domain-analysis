package jp.example.seat.web;

import io.swagger.v3.oas.annotations.Operation;
import io.swagger.v3.oas.annotations.tags.Tag;
import jakarta.validation.Valid;
import jakarta.validation.constraints.NotBlank;
import jakarta.validation.constraints.Size;
import java.time.Duration;
import java.time.Instant;
import org.springframework.security.authentication.AuthenticationManager;
import org.springframework.security.authentication.UsernamePasswordAuthenticationToken;
import org.springframework.security.oauth2.jose.jws.MacAlgorithm;
import org.springframework.security.oauth2.jwt.JwsHeader;
import org.springframework.security.oauth2.jwt.JwtClaimsSet;
import org.springframework.security.oauth2.jwt.JwtEncoder;
import org.springframework.security.oauth2.jwt.JwtEncoderParameters;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RestController;

@RestController
@Tag(name = "ログイン")
public class LoginController {
    private static final Duration LIFETIME = Duration.ofMinutes(30);

    /** パスワードの上限は、bcrypt が扱える 72 バイトに合わせる。 */
    public record Login(@NotBlank @Size(max = 100) String loginId, @NotBlank @Size(max = 72) String password) {}
    public record Token(String accessToken, long expiresInSeconds) {}

    private final AuthenticationManager authentication;
    private final JwtEncoder encoder;

    public LoginController(AuthenticationManager authentication, JwtEncoder encoder) {
        this.authentication = authentication;
        this.encoder = encoder;
    }

    @PostMapping("/api/login")
    @Operation(summary = "トークンを受け取る", description = "以後の呼び出しでは Authorization: Bearer に付ける。30分で切れる")
    public Token login(@Valid @RequestBody Login login) {
        var member = authentication.authenticate(UsernamePasswordAuthenticationToken.unauthenticated(login.loginId(), login.password()));
        Instant now = Instant.now();          // 期限を確かめる側も JVM の時計を使うので、DB の時刻にはしない
        var claims = JwtClaimsSet.builder().subject(member.getName()).issuedAt(now).expiresAt(now.plus(LIFETIME)).build();
        var header = JwsHeader.with(MacAlgorithm.HS256).build();
        return new Token(encoder.encode(JwtEncoderParameters.from(header, claims)).getTokenValue(), LIFETIME.toSeconds());
    }
}
