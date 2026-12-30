package jp.example.seat.store;

import javax.sql.DataSource;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.jdbc.support.SQLErrorCodeSQLExceptionTranslator;
import org.springframework.jdbc.support.SQLExceptionTranslator;

/** 既定の変換は PostgreSQL のロック待ちの時間切れ(55P03)を知らず、分類不能の例外になる。DB ごとの番号表を使う変換に替える。 */
@Configuration
class ErrorTranslation {
    @Bean
    SQLExceptionTranslator sqlExceptionTranslator(DataSource dataSource) { return new SQLErrorCodeSQLExceptionTranslator(dataSource); }
}
