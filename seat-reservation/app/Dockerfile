# ビルドの起点は1つ上の seat-reservation。スキーマ(sql/schema.sql)を取り込むため
FROM eclipse-temurin:21-jdk AS build
WORKDIR /src
COPY sql/schema.sql sql/
COPY app/gradlew app/build.gradle app/settings.gradle app/
COPY app/gradle app/gradle
COPY app/src/main app/src/main
RUN cd app && ./gradlew --no-daemon bootJar

FROM eclipse-temurin:21-jre
COPY --from=build /src/app/build/libs/*.jar /app.jar
USER 1000
ENTRYPOINT ["java", "-jar", "/app.jar"]
