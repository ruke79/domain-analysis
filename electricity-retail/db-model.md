# DBモデル — 電力小売

[sql/schema.sql](./sql/schema.sql) と [sql/scenario.sql](./sql/scenario.sql) は PostgreSQL 16.16 で実行して確認した。

```bash
createdb power
psql -v ON_ERROR_STOP=1 -d power -f sql/schema.sql
psql -v ON_ERROR_STOP=1 -d power -f sql/scenario.sql
```

## 1. ER図

```mermaid
erDiagram
  SUPPLY_POINT ||--o{ CONTRACT : "契約"
  SUPPLY_POINT ||--o{ SWITCH_REQUEST : "申込"
  SWITCH_REQUEST |o--o| CONTRACT : "開始"
  SUPPLY_POINT ||--o{ READING_DAY : "30分値"
  PLAN ||--|{ PLAN_VERSION : "改定"
  PLAN_VERSION ||--|{ PRICE_BAND : "単価"
  PLAN ||--o{ CONTRACT : "適用"
  CONTRACT ||--o{ BILLING_PERIOD : "検針期間"
  BILLING_PERIOD ||--o{ BILL : "計算の版"
  BILL ||--|{ BILL_LINE : "内訳"
  SUPPLY_POINT {
    bigint point_id PK
    text point_no UK
  }
  CONTRACT {
    bigint contract_id PK
    bigint point_id FK
    int plan_id FK
    daterange term
    bigint revision
  }
  SWITCH_REQUEST {
    text request_id PK
    bigint point_id FK
    date start_on
    text status
    bigint contract_id FK
  }
  PLAN_VERSION {
    int plan_version_id PK
    int plan_id FK
    daterange valid
    numeric base_fee
  }
  PRICE_BAND {
    int plan_version_id FK
    int4range slots
    numrange tier
    numeric price
  }
  READING_DAY {
    bigint point_id PK, FK
    date use_date PK
    text kind PK
    timestamptz received_at PK
    numeric_array kwh
  }
  MARKET_PRICE {
    date use_date PK
    timestamptz received_at PK
    numeric_array prices
  }
  MONTHLY_RATE {
    text kind
    daterange months
    numeric price
  }
  BILLING_PERIOD {
    bigint period_id PK
    bigint contract_id FK
    date bill_month
    daterange cycle
    daterange period
  }
  BILL {
    bigint period_id PK, FK
    int version PK
    timestamptz as_of
    numeric total
    numeric charge
    timestamptz[] inputs
  }
  BILL_LINE {
    bigint period_id PK, FK
    int version PK, FK
    int line_no PK
    text kind
    numeric qty
    numeric amount
  }
```

`READING_DAY` は使用日の月ごとに分割している。

## 2. 30分値の持ち方

1コマを1行にする方法と、1日を1行にして48コマを配列で持つ方法を比べた(1,000地点 × 60日 = 288万コマ)。

| | 1コマ1行 | 1日1行の配列(採用) |
|---|---|---|
| 表 + 索引 | 277 MB | **30 MB** |
| 1地点の1か月を合計 | 0.63 ms | 0.30 ms |
| 全地点の1日をコマごとに合計 | 123 ms(全件を読む) | 11.7 ms |

- 差が大きいのは、1行ごとに付く管理情報と索引である。値そのものは数バイトしかない
- 「全地点の1日」は、1コマ1行でも時刻の索引を足せば速くなる(次の節)。その分、容量は増える
- **配列の弱点**: 1コマだけの訂正でも1日分の行が増える。コマ単位の制約や外部キーも張れない。
  訂正が1日単位で届き、計算も日単位で読むこの業務では問題にならない

再現: 空のDBで [sql/bench_storage.sql](./sql/bench_storage.sql) を実行する。

## 3. 時系列の索引 — BRIN は「届く順」に弱い

1コマ1行の表で、1日分(48,000コマ)を取り出した。

| 索引 | 大きさ | 時刻順に届いた場合 | 2% が30日遅れて届いた場合 |
|---|---|---|---|
| B-tree | 20 MB | — | 501 ブロック / 6.6 ms |
| BRIN(既定) | **40 kB** | 391 ブロック / 9.1 ms | **7,492 ブロック / 110 ms** |
| BRIN(minmax-multi) | 88 kB | — | 429 ブロック / 10.3 ms |

BRIN は、ブロックのまとまりごとに最小値と最大値だけを持つ。遅れて届いた古い時刻が1件混ざるだけで、
そのまとまりの範囲が30日分に広がり、読み飛ばせなくなる。欠測の補完や訂正が日常的に起きるこの業務では、既定の BRIN は選びにくい。

`timestamptz_minmax_multi_ops`(PostgreSQL 14 以降)は、離れた値を別の区間として持つので影響を受けにくい。

B-tree の測定は、遅れて届いた行も含めて索引順に読むので、届く順の影響が小さい。

## 4. 設計判断

### ① 訂正は足す。どれを使うかは時点で決める

`confirmed_as_of(地点, 期間, 時点)` は、その時点までに届いた確定値のうち最新のものを返す。
請求には `as_of` だけを記録すれば、いつでも同じ計算を再現できる。シナリオで、訂正が届いた後に古い時点を指定し、最初の請求額と一致することを確かめた。

### ② 差額で請求する

`total`(計算した額)と `charge`(今回請求する額)を分ける。`charge` の合計は、常に最後の `total` と一致する。

### ③ 賦課金は請求月で引く

4月11日から5月10日までの使用でも、5月分の請求なら全量に 4.18円 を掛ける。使用日で分けて 3.98円 と 4.18円 を使うのは誤りである。
一方、電力量料金の単価は使用日で分ける。シナリオの請求は、期間の途中の単価改定と、賦課金の切り替わりを両方含む。

### ④ 段階の境目を日数で按分する

30日のうち10日だけ旧単価なら、旧単価の側の境目は 120kWh ではなく 40kWh になる。
按分しないと、版ごとに安い第1段階を120kWhずつ使えてしまい、請求が少なくなる。

境目を求めるときに先に割り算をすると、落ちた端数のために1銭ずれることがある。日数を掛けたまま計算し、最後に1回だけ割る。

市場連動のプランにも段階を付けられる(市場価格への上乗せ額が段階で変わる)。市場価格の分は、段階の数にかかわらず使用量に1回だけかけ、最初の段階の明細に載せる。

### ⑤ 足りないデータがあれば止める

確定値、単価、市場価格のどれかが1日でも欠けていれば、例外にする。0円や0kWhとして計算を続けると、誤りに誰も気づかない。

### ⑥ 再計算が要るかは、使ったデータの版で決める

`bill.inputs` に、計算に使った確定値と市場価格の版(届いた時刻の並び)を残す。`rebill_needed` は、これを今の最新の版と比べる。

初めは「請求の時点より後に届いた訂正があるか」で探していた。これには漏れが二つあった。

- 市場価格の訂正を見ていなかった
- 訂正が届いてから確定するまでの間に請求を計算すると、届いた時刻は請求の時点より前なのに、計算には入っていない。この訂正は永久に対象にならない

合計、明細、使った版は1つの文で求める。文を分けると、間に確定した訂正で互いに食い違う。

確定が遅れた訂正が入ると、同じ `as_of` で計算し直しても最初の請求額にならないことがある。請求したときの内容は `bill_line` と `inputs` に残る。

1万件の請求期間(30日分)から対象の100件を探す時間は、直す前が約0.28秒、後が約0.31秒だった。

## 5. 動作確認の結果

`scenario.sql` は期待と違えば例外で止まる。全項目が期待どおりだった。

| 確認したこと | 結果 |
|---|---|
| 360kWh、途中で単価改定 | 14,784円(手計算と一致) |
| 同じ使用量の時間帯別 / 市場連動 | 14,464円 / 9,394円 |
| 1日分を 12kWh から 2.4kWh に訂正 | 差額 −410円。もう一度計算しても0円 |
| 金額の変わらない訂正 | 0円の版が足され、再計算の対象から外れる |
| 市場価格の訂正 | 市場連動の契約だけが対象に挙がり、差額 435円(手計算と一致) |
| 訂正が届く前の時点で2回計算 | 版は増えない |
| 開始の通知の再送 | 契約は1件のまま |
| 契約・検針期間の重なり、47コマの確定値、欠測のある確定値、状態の逆行、過去の時点での再計算 | すべて拒否 |

シナリオとは別に、次も確かめた。
照合のスクリプトは `schema.sql` を流したDBに対して `python3 verify/bill_by_slot.py <DB名>` で再現できる(Python 3.9 以降の標準ライブラリと psql だけを使う)。結果は最後に取り消すので、DB には残らない。シナリオを流していない空のDBで実行する。

- **料金計算を、別の実装と照合した。** 1コマずつ計算する Python の実装([verify/bill_by_slot.py](./verify/bill_by_slot.py))と、無作為な120件・請求240回(期間の途中の改定0〜2回、段階 × 時間帯、市場連動、月の途中の開始と終了、確定値と市場価格の訂正あり)で比べ、不一致は0件
  - この照合で、誤りを2つ見つけて直した。段階のある市場連動プランで、市場価格の分が段階の数だけ重なっていた(41件中24件、請求が多くなる)。段階の境目の端数で、明細が1銭ずれることがあった(120件中2件)
- **同じ訂正の再計算を8本同時に実行した。** 版は1つだけ増え、請求額の合計と最後の計算額が一致した。REPEATABLE READ では、後の7本が直列化エラーで中断した
- **訂正の受信が確定する前に請求を計算した。** 訂正は再計算の対象に挙がり、差額も正しかった([運用に入ってからの試験](../operations/README.md))

## 6. 残っている課題

- 休日を別の単価にするプラン。`price_band` に日の種類の列が要る
- 契約が他社へ移った後に届いた訂正の精算
- 分割した表を消す時期。請求の再現に必要な期間は残す
