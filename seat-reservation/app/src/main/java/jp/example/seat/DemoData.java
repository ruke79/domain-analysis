package jp.example.seat;

import javax.sql.DataSource;
import org.springframework.boot.ApplicationRunner;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.context.annotation.Profile;
import org.springframework.core.io.ClassPathResource;
import org.springframework.jdbc.datasource.init.ResourceDatabasePopulator;

/** 見本の列車と会員。公開しているパスワードを含むので、demo のときだけ入れる。 */
@Configuration
@Profile("demo")
class DemoData {
    @Bean
    ApplicationRunner loadDemoData(DataSource dataSource) {
        var script = new ResourceDatabasePopulator(false, false, "UTF-8", new ClassPathResource("demo.sql"));
        return args -> script.execute(dataSource);
    }
}
