package jp.example.seat.security;

import com.nimbusds.jose.jwk.source.ImmutableSecret;
import java.security.SecureRandom;
import java.util.Base64;
import javax.crypto.SecretKey;
import javax.crypto.spec.SecretKeySpec;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.http.HttpMethod;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.security.authentication.AuthenticationManager;
import org.springframework.security.authentication.ProviderManager;
import org.springframework.security.authentication.dao.DaoAuthenticationProvider;
import org.springframework.security.config.Customizer;
import org.springframework.security.config.annotation.web.builders.HttpSecurity;
import org.springframework.security.config.http.SessionCreationPolicy;
import org.springframework.security.core.userdetails.User;
import org.springframework.security.core.userdetails.UserDetailsService;
import org.springframework.security.core.userdetails.UsernameNotFoundException;
import org.springframework.security.crypto.bcrypt.BCryptPasswordEncoder;
import org.springframework.security.oauth2.jose.jws.MacAlgorithm;
import org.springframework.security.oauth2.jwt.JwtDecoder;
import org.springframework.security.oauth2.jwt.JwtEncoder;
import org.springframework.security.oauth2.jwt.NimbusJwtDecoder;
import org.springframework.security.oauth2.jwt.NimbusJwtEncoder;
import org.springframework.security.web.SecurityFilterChain;

/** ログインで短命のトークン(JWT)を渡し、以後はそれで会員を見分ける。サーバーにセッションを持たない。 */
@Configuration
class SecurityConfig {

    @Bean
    SecurityFilterChain api(HttpSecurity http) throws Exception {
        return http
            .authorizeHttpRequests(a -> a
                .requestMatchers(HttpMethod.POST, "/api/login").permitAll()
                .requestMatchers(HttpMethod.GET, "/api/runs/**", "/v3/api-docs/**", "/swagger-ui.html", "/swagger-ui/**").permitAll()
                .requestMatchers("/error").permitAll()
                .anyRequest().authenticated())
            .oauth2ResourceServer(o -> o.jwt(Customizer.withDefaults()))
            .sessionManagement(s -> s.sessionCreationPolicy(SessionCreationPolicy.STATELESS))
            // トークンはヘッダーで送る。ブラウザーが自動では付けないので、CSRF は成り立たない
            .csrf(c -> c.disable())
            .build();
    }

    /** 会員の番号を username に入れる。ログイン名が変わっても、予約の持ち主は変わらない。 */
    @Bean
    UserDetailsService members(JdbcClient jdbc) {
        return loginId -> jdbc.sql("SELECT member_id, password_hash FROM member WHERE login_id = :id").param("id", loginId)
            .query((rs, i) -> User.withUsername(rs.getString("member_id")).password(rs.getString("password_hash")).build())
            .optional().orElseThrow(() -> new UsernameNotFoundException("会員がいない"));
    }

    @Bean
    AuthenticationManager authenticationManager(UserDetailsService members) {
        var provider = new DaoAuthenticationProvider(members);
        provider.setPasswordEncoder(new BCryptPasswordEncoder());
        return new ProviderManager(provider);
    }

    @Bean
    SecretKey jwtKey(@Value("${seat.jwt-secret:}") String secret) {
        byte[] key = Base64.getDecoder().decode(secret);
        if (key.length == 0) {
            LoggerFactory.getLogger(SecurityConfig.class).warn("JWT_SECRET がないので、起動ごとの鍵を使う。再起動でログインが切れ、複数台では動かない");
            key = new byte[32];
            new SecureRandom().nextBytes(key);
        }
        if (key.length < 32) throw new IllegalStateException("JWT_SECRET は 32 バイト以上を Base64 で指定する");
        return new SecretKeySpec(key, "HmacSHA256");
    }

    @Bean
    JwtEncoder jwtEncoder(SecretKey jwtKey) { return new NimbusJwtEncoder(new ImmutableSecret<>(jwtKey)); }

    @Bean
    JwtDecoder jwtDecoder(SecretKey jwtKey) { return NimbusJwtDecoder.withSecretKey(jwtKey).macAlgorithm(MacAlgorithm.HS256).build(); }
}
