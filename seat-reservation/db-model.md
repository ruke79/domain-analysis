# DBモデル — 座席予約

[sql/schema.sql](./sql/schema.sql) と [sql/scenario.sql](./sql/scenario.sql) は PostgreSQL 16.16 で実行して確認した。

```bash
createdb seat
psql -v ON_ERROR_STOP=1 -d seat -f sql/schema.sql
psql -v ON_ERROR_STOP=1 -d seat -f sql/scenario.sql
```

## 1. ER図

```mermaid
erDiagram
  TRAIN_RUN ||--|{ TRAIN_STOP : "停車駅"
  STATION ||--o{ TRAIN_STOP : "駅"
  TRAIN_RUN ||--|{ RUN_SEAT : "座席"
  RUN_SEAT ||--o{ SEAT_ALLOCATION : "区間の割り当て"
  RESERVATION ||--|{ SEAT_ALLOCATION : "変更で増える"
  RESERVATION ||--o{ PAYMENT_ENTRY : "入出金"
  STATION ||--o{ FARE : "発駅・着駅"
  TRAIN_RUN {
    bigint run_id PK
    text train_name
    date service_date
  }
  TRAIN_STOP {
    bigint run_id PK, FK
    int seq PK
    int station_id FK
    timestamptz depart_at
  }
  RUN_SEAT {
    bigint run_id PK, FK
    text seat_no PK
    text seat_class
    boolean blocked
  }
  RESERVATION {
    bigint reservation_id PK
    text request_id UK
    text status
  }
  SEAT_ALLOCATION {
    bigint allocation_id PK
    bigint reservation_id FK
    bigint run_id FK
    text seat_no FK
    int4range segment
    timestamptz hold_until
    timestamptz released_at
    text release_reason
  }
  PAYMENT_ENTRY {
    bigint entry_id PK
    bigint reservation_id FK
    text entry_type
    numeric amount
  }
  FARE {
    int from_station FK
    int to_station FK
    text seat_class
    daterange valid
    numeric amount
  }
```

## 2. 区間在庫の表し方

| | A 範囲を1行で持つ(採用) | B 駅間ごとに1行を持つ |
|---|---|---|
| 1予約の行数 | 1 | 乗る駅間の数 |
| 重なりの防止 | 排他制約 | 主キー(列車, 席, 駅間)の行を予約で埋める |
| 行の数 | 予約の数 | 列車 × 席 × 駅間。売れていなくても存在する |

```sql
EXCLUDE USING gist (run_id WITH =, seat_no WITH =, segment WITH &&) WHERE (released_at IS NULL)
```

`segment` は `[乗車, 降車)` の半開区間なので、名古屋で降りる人と名古屋から乗る人は重ならない。
放した割り当ては `WHERE` で対象から外れ、履歴として残る。

同じ予約内容(20列車、1列車1,300席・17駅、約70,000予約)での比較:

| | A 範囲 | B 駅間 |
|---|---|---|
| 行数 | 69,860 | 416,000 |
| 表 + 索引 | 9.7 MB | 47 MB |
| 4区間が空いている席を探す(読んだブロック / 時間) | 49 / 1.5 ms | 2,755 / 7.9 ms |
| 駅間ごとの販売数を数える | 10〜12 ms | 10〜12 ms |

駅間方式の強みとされる「区間ごとの集計」でも差は出なかった。この規模では A が有利である。
B の空席検索は、駅間を先頭にした索引を足せば速くなる余地がある(測っていない)。

## 3. 同時予約

### ① 排他制約だけに頼ると、正しいが遅い

全員が同じ基準で「一番良い席」を選ぶので、同じ席に集中する。1列車・1,300席に16接続で8秒間、仮押さえを続けた。

| 方式 | 件数/秒 | 失敗 |
|---|---|---|
| ロックなし。排他制約の違反で探し直す | **11** | **デッドロック 15.7%** |
| 列車の行を `FOR UPDATE` | 304 | 0 |
| 席の行を `FOR UPDATE SKIP LOCKED`(採用) | **569** | 0 |

排他制約の検査は、行を入れた**後**に重なりを探す。2人が同時に同じ席へ入れると、互いに相手の終了を待ってデッドロックになる。
検出まで1秒(`deadlock_timeout`)待つので、件数が極端に落ちる。

だから役割を分ける。**ロックは混雑をさばくため、排他制約は誤りを防ぐため**に使う。

### ② SKIP LOCKED でも、排他制約は要る

席を探した時点と、ロックを取った時点の間に、別の人がその席を売ってロックを放していることがある。
ロックは取れるが、席はもう空いていない。このとき排他制約が違反を返し、`allocate_seat()` は新しい記録で探し直す。

### ③ 席を指定する場合の比較

席番号を指定して4区間を取りにいき、取れたら放す操作を16接続で4秒間繰り返した。

| 方式 | 5席に集中 | 1,300席に分散 |
|---|---|---|
| A 排他制約 | 10件/秒、**デッドロック 24.8%** | 4,372件/秒、デッドロック 11件 |
| B 駅間の行を順に `FOR UPDATE` | 3,789件/秒 | **7,945件/秒** |
| B 楽観的ロック(版番号の照合) | 6,932件/秒、ただし **20.3% が再試行** | 5,584件/秒、再試行 0.3% |

- 集中するときに楽観的ロックの数字が大きいのは、負けた側がすぐ諦めるからである。予約が取れた割合は 31.1% で、行ロックの 65.7% より低い
- **座席指定を受け付けるなら、A でも先に席の行をロックする。** 本書の `run_seat` をロックの対象にすれば、デッドロックは起きない形になる

### ④ 仮押さえの期限

排他制約の条件に `now()` は書けない。索引の条件は、時刻で変わらない式に限られるためである。
そこで期限切れの行は残しておき、席を次の人に渡すときに放す。掃除のバッチが止まっても、空席の案内は正しい。

購入の側も必ず時刻を確かめる。`released_at` が空でも、期限を過ぎていれば購入できない。

## 4. 席の選び方と売れ方

100席・17駅の列車に、無作為な区間の申込を500件、10通りの乱数で試した(平均)。

| 選び方 | 販売した席×駅間 | 最初に断るまで | 各区間に空席があるのに断った件数 |
|---|---|---|---|
| 無作為 | 79.7% | 149件目 | 183.7 |
| 席番号の若い順 | 83.3% | 184件目 | 27.7 |
| 残る空きが最短(採用) | 83.6% | 185件目 | **11.9** |

無作為に選ぶと大きく悪化する。一方、**若い順と最短の差は、販売量では 0.3 ポイントしかない**。
虫食いで断る件数は半分以下になるが、もともと満席に近いので、売上への効果は小さい。
申込の分布が偏っている場合(長距離が後から来るなど)は結果が変わりうる。

件数だけなら無作為の方が多い(284件、最短は270件)。長い区間を断った分、短い区間が多く入るためで、良い結果ではない。

## 5. 動作確認の結果

`scenario.sql` は期待と違えば例外で止まる。全項目が期待どおりだった。

| 確認したこと | 結果 |
|---|---|
| 東京→名古屋と名古屋→新大阪を同じ席で販売 | できる |
| 取消で空きが分かれた列車 | どの駅間にも空席が1つあるが、通しは満席 |
| 期限切れの仮押さえ | 別の人が取れる。元の人は、席が空いたままでも購入できない |
| 同じ依頼番号の再送 | 同じ予約を返し、席は増えない |
| 満席の列車への変更 | 失敗し、元の席は残る |
| 払戻し | 2日前 340円、前日 780円(2,600円の3割)、前日に変更した券 1,500円(5,000円の3割) |
| 発売開始日 | 3/31 → 3/1、うるう年の 3/29 → 2/29、3/30 → 3/1 |
| 重なる区間、逆向きの区間、発車後・発売前の予約、二重の取消、入出金の削除 | すべて拒否 |

## 6. 測定について

- 4コアの共有環境で、測定用の接続と DB が同じ機械にある。**絶対値ではなく比を見る**ためのもの
- 各条件は1回ずつの測定である。`SKIP LOCKED` の測定は終わり近くで満席になり、満席の応答を約200件含む
- 再現: `bench_setup.sql` → `bench.pgbench`(`-D mode=1〜3`)、`bench_leg.sql` → `bench_leg.pgbench`、`simulate.sql`(`-v policy=`)

## 7. 残っている課題

- 隣り合う席をまとめて取る。複数の席をロックするので、順序をそろえないとデッドロックになる
- 発売開始の瞬間は、待ち行列で流量を絞る仕組みがDBの手前に要る
- 運休・車両変更のときの一括の振り替え
