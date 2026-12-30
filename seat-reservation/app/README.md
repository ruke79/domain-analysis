# 座席予約の実装 — Spring Boot

[設計文書](../overview.md)の UC-01〜05(空席照会、仮押さえ、購入、変更、払戻し)を、1つのアプリケーションとして実装したもの。
Java 21、Spring Boot 4.2、PostgreSQL 16。列車の登録(UC-06)と調整席の開放(UC-07)、画面、認証、決済との接続は含まない。

## 1. 動かし方

```bash
docker run -d --name seat-db -p 5432:5432 -e POSTGRES_PASSWORD=postgres -e POSTGRES_DB=seat postgres:16
docker exec seat-db createdb -U postgres seat_test
./gradlew test       # seat_test を使う。表を空にしてから始める
./gradlew bootRun    # seat を使う。起動時に表を作る
```

別の端末で見本の列車を入れ、予約する。

```bash
docker exec -i seat-db psql -U postgres -d seat < sample-data.sql
curl -X POST localhost:8080/api/reservations -H 'Content-Type: application/json' -H 'Idempotency-Key: demo-1' \
  -d '{"runId":1,"fromStation":1,"toStation":4,"seatClass":"ORDINARY"}'
curl -X POST localhost:8080/api/reservations/1/purchase
```

接続先は `DB_HOST`、`DB_PORT`、`DB_NAME`、`DB_USER`、`DB_PASSWORD` で変える。

| API | 結果 |
|---|---|
| `GET /api/runs/{列車}/availability?fromStation=&toStation=&seatClass=` | 空席の数 |
| `POST /api/reservations`(`Idempotency-Key` が必須) | 201 仮押さえ、200 同じ依頼の再送 |
| `GET /api/reservations/{番号}` | 予約と最新の席 |
| `POST /api/reservations/{番号}/purchase`、`/change`、`/cancel` | 料金、変更後の席、返金額と手数料 |

断るときは `application/problem+json` で理由の `code` を返す。満席や状態の不一致は 409、売れない区間や時刻は 422、
ロック待ちの時間切れは 503 と `Retry-After`(何も記録していないので、同じ依頼番号で送り直せる)。

## 2. 設計判断

| 判断 | 理由 |
|---|---|
| 1つのアプリケーションにする | 席、予約、入出金は同じトランザクションで確定しなければならない。サービスに分けると、変更の失敗で元の席を戻す処理を自分で作ることになる |
| 表は設計文書の `schema.sql` をそのまま使う | ビルド時に Flyway の移行ファイルとして取り込む。写しを置くと、片方だけが直されてずれる |
| JPA ではなく SQL(`JdbcClient`) | 範囲型、`SKIP LOCKED`、排他制約が中心で、SQL をそのまま読める方が確かめやすい |
| 規則は Java、席の検索は SQL | 発売日、手数料、状態の判定は Java に置く。空席の検索と料金の照会だけは、`schema.sql` の関数を使う |
| 時刻は DB に聞く | 複数台で動かすと時計がずれ、仮押さえの期限が台ごとに変わる |
| 席を探す1回ごとにセーブポイントを置く | 売れていた席のロックを放してから次を探す(次の節) |

`schema.sql` を書き換えると、Flyway は適用済みの DB で起動を止める。設計を固める段階なので DB を作り直す前提にしている。
運用に入ったら、変更は V2 以降のファイルとして足す。

SQL の関数と違うのは1点だけで、**同じ依頼番号で内容の違う依頼**を断る。関数は最初の予約を黙って返すので、
端末の誤りに気づけない。

## 3. 実装して見つかった設計の誤り

どちらも `schema.sql` の側にもあり、あわせて直した。

1. **満席に近いとデッドロックが起きる。** 席をロックしたら既に売れていた場合に、そのロックを持ったまま次の席を待っていた。
   経緯と測定は [DBモデル 3-③](../db-model.md) にある
2. **発車した列車や発売前の列車へ変更できた。** 発車と発売開始を、予約のときしか確かめていなかった

## 4. テスト

| テスト | 確かめること |
|---|---|
| `ReservationServiceTest` | 業務ルール。`scenario.sql` と同じ場面を含む |
| `SqlEquivalenceTest` | 無作為な操作 2,400手を SQL の関数と Java の両方で行い、1手ごとの結果と、最後の状態・割り当て・入出金が一致する。発売日は8年分の全日、手数料は 3,000件 |
| `ConcurrencyTest` | 24スレッドで同時に実行して、席の数だけ売れる、二重に売らない、デッドロックしない、同じ依頼番号なら席は1つ |
| `ReservationApiTest` | HTTP の状態コードと `code`。ロック待ちの時間切れで何も残らない |

DB の動きを確かめるテストなので、代用品ではなく実際の PostgreSQL を使う。

## 5. 方式ごとの測定

17駅・1,300席の列車1本に、16スレッドで8秒間、仮押さえを続けた(`./gradlew bench`)。

| 方式 | 件数/秒 | デッドロック |
|---|---|---|
| 席の行を `SKIP LOCKED`(採用) | **364** | 0 |
| ロックなし。排他制約だけ | 189 | 3件 |
| 列車の行を `FOR UPDATE` | 105 | 0 |

- 同じ機械で測った SQL の関数は、順に 552、9、306件/秒だった。Java は1件の予約で DB と何度も往復するので遅い。
  往復の間も列車のロックを持つ「列車の行」の方式が、最も大きく落ちた
- 排他制約だけの方式は、SQL の関数の方(9件/秒、13.4% がデッドロック)よりずっと良い。Java は `ON CONFLICT DO NOTHING` で記録するため、
  ぶつかったときに自分の行を引き下げてから相手を待つからである。それでもデッドロックは残る
- 4コアの共有環境で、アプリと DB が同じ機械にある。1回ずつの測定で、**比を見る**ためのもの。HTTP の処理は含まない

## 6. 残っている課題

- 認証がない。予約番号が連番なので、このまま公開すると他人の予約を操作できる
- 購入は、決済が済んだ前提で入金を記録する。実際の決済では、支払の途中で仮押さえの期限が切れた場合の返金が要る
- 購入・変更・取消には依頼番号がない。二重には処理されないが、応答を受け取れなかった端末は `GET` で結果を確かめる必要がある
