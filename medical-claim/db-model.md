# DBモデル — 診療報酬請求

[sql/schema.sql](./sql/schema.sql) と [sql/scenario.sql](./sql/scenario.sql) は PostgreSQL 16.16 で実行して確認した。

```bash
createdb claim
psql -v ON_ERROR_STOP=1 -d claim -f sql/schema.sql
psql -v ON_ERROR_STOP=1 -d claim -f sql/scenario.sql
```

## 1. ER図

```mermaid
erDiagram
  ITEM ||--|{ ITEM_VERSION : "点数の版"
  ITEM ||--o{ EXCLUSIVE_RULE : "背反"
  ITEM ||--o{ FREQUENCY_RULE : "回数"
  ITEM ||--o{ INDICATION : "適応"
  ITEM ||--o{ ACT : "実施した項目"
  PATIENT ||--o{ ACT : "実施"
  PATIENT ||--o{ COVERAGE : "保険"
  PATIENT ||--o{ SUBSIDY : "公費"
  PATIENT ||--o{ DIAGNOSIS : "傷病名"
  PATIENT ||--o{ COPAY_ENTRY : "窓口の入出金"
  COVERAGE ||--o{ CLAIM : "請求先"
  CLAIM ||--o| CLAIM : "再請求"
  CLAIM ||--o{ CLAIM_LINE : "明細"
  ACT ||--o{ CLAIM_LINE : "算定の結果"
  CLAIM ||--o{ REVIEW_RESULT : "返戻・査定"
  ITEM_VERSION {
    text item_code FK
    daterange valid
    int points
    int priority
    text standard_code
  }
  EXCLUSIVE_RULE {
    int rule_id PK
    text item_a FK
    text item_b FK
    text scope
    daterange valid
  }
  FREQUENCY_RULE {
    int rule_id PK
    text item_code FK
    text unit
    int max_count
    daterange valid
  }
  ACT {
    bigint act_id PK
    bigint patient_id FK
    date performed_on
    text item_code FK
    int qty
    bigint cancels FK
  }
  CLAIM {
    bigint claim_id PK
    bigint patient_id FK
    bigint coverage_id FK
    date service_month
    bigint parent_id FK
    timestamptz submitted_at
  }
  CLAIM_LINE {
    bigint claim_id PK, FK
    bigint act_id PK, FK
    int points
    int claimed_qty
    int dropped_qty
    text reason
    int rule_id
  }
  REVIEW_RESULT {
    bigint result_id PK
    bigint claim_id FK
    bigint act_id FK
    text outcome
    int points
    date notified_on
  }
  COPAY_ENTRY {
    bigint entry_id PK
    bigint patient_id FK
    date service_month
    numeric amount
  }
```

## 2. 設計判断

### ① 点数は診療した日で引く

`item_version.valid @> act.performed_on` で結ぶ。提出日や計算した日を使う引数は、どの関数にも無い。
2026年度は薬価が4月、本体が6月に変わったので、同じ月の請求の中でも項目ごとに版の境目が異なる。

### ② 背反の組に、向きを持たせない

「AがあればBを除外」という向きつきの表にすると、逆向きの行の漏れや矛盾が起きる。
組は `item_a < item_b` の1行だけにして、どちらを残すかは項目の `priority` で決める。

### ③ 点数の合計を最大にすることは保証しない

算定は、順位と点数の高い順に1件ずつ決める(貪欲法)。背反が連鎖すると、これは最大とは限らない。
たとえば B(150点)が A(130点)とも C(140点)とも背反するとき、B を先に取ると150点、A と C なら270点になる。

無作為に作った300件を、全ての組み合わせを試した最大値と比べた([verify/optimal_points.py](./verify/optimal_points.py))。

| | 結果 |
|---|---|
| 最大より低かった件数 | 300件中 60件(20%) |
| 点数の差(全体) | 3.8% |
| ルールに違反した件数 | 0件 |
| 除外した分を、ほかを変えずに足せた件数 | 0件 |

背反を密に設定した試験なので、実際の割合を示すものではない。
どちらを算定するかは項目ごとに定めがあることも多く、最大化が正しいとは限らない。
**順位を明示して結果を説明できること**を優先し、差が出うることを医事課に知らせる方針とした。

### ④ 一生に1回の上限は、有効な請求だけを数える

返戻されて再請求すると、同じ実施が二つの版の明細に現れる。両方を数えると、再請求した側で「上限に達した」と誤って除外される。
`latest_claim`(後の版がない請求)だけを数える。

### ⑤ 同じ患者の算定を直列化する

5月分と6月分を同時に計算すると、どちらも「まだ0回」と読み、一生に1回の項目が二度算定される。
計算の最初に患者の行を更新して、後の処理を待たせる。

### ⑥ 部分索引は、条件に合わない検索には使えない

「初回の請求は診療月に1件」を守るために `WHERE parent_id IS NULL` の一意索引を置いた。先頭の列は患者なので、
患者で請求を探すのにも使えると考えたが、**再請求を含む検索には使えず**、請求の表を毎回端から読んでいた。
患者だけの索引を足して解消した。請求1件(実施20件)の計算は、足す前が300件目までの平均で 24ミリ秒、足した後は 7ミリ秒。
足す前は、請求が増えるほど遅くなる。

### ⑦ 背反は、請求ではなく患者の1か月で見る

月の途中で保険が変わると、同じ月の請求が保険ごとに2件になる。初めは請求の中だけで背反を調べていたので、月に一方しか算定できない組を両方算定していた。
同じ患者・同じ月の有効な請求をすべて見るように直した。算定は患者ごとに直列化しているので、2件を同時に作っても漏れない。

### ⑧ 査定の通知を、二度数えない

同じ通知を取り込み直すと、減点が2回引かれていた。請求・明細・結果・通知日の組を一意にし、取り込みは `ON CONFLICT DO NOTHING` で行う。
請求全体への通知は明細が NULL なので、`NULLS NOT DISTINCT`(PostgreSQL 15 以降)を付ける。

## 3. 動作確認の結果

`scenario.sql` は期待と違えば例外で止まる。全項目が期待どおりだった。

| 確認したこと | 結果 |
|---|---|
| 背反、回数の一部超過、届出なし、年齢違い | それぞれの理由で除外 |
| 改定後の8月に、5月分を再請求 | 1,659点のまま(初診の点数は改定前の290点) |
| 返戻・再請求の後、翌月に一生に1回の項目 | 翌月分だけを除外 |
| 査定 −100点、再審査で復活、別の明細が −500点 | 請求 1,659点は変わらず、確定 1,159点 |
| 月の途中で保険が変わり、背反する項目が2件の請求に分かれる | 後の請求で除外 |
| 同じ査定の通知を再び取り込む | 減点は1回のまま |
| 総額 4,750円、2割負担 | 患者 950円。公費の上限 200円が後から分かり、750円を返金。再実行は0円 |
| 提出後の再計算、初回請求の重複、査定された請求の再請求、版の重なり、実施の削除 | すべて拒否 |

シナリオとは別に、次も確かめた。
照合のスクリプトは `schema.sql` を流したDBに対して `python3 verify/optimal_points.py <DB名>` で再現できる(Python 3.9 以降の標準ライブラリと psql だけを使う)。結果は最後に取り消すので、DB には残らない。

- 同じ300件で、背反と回数の上限の違反 0件、明細の漏れ 0件、計算し直したときの差 0件
- 一生に1回の項目を含む2か月分を同時に算定(10回ずつ)。二重の算定は0件。REPEATABLE READ では後の処理が直列化エラーで中断するので、呼び出し側で再実行する

## 4. 残っている課題

- 月の途中で保険が変わったとき、背反する項目は**先に計算した請求**に付く。点数の高い方を選ぶには、2件の請求を合わせて計算する必要がある
- 窓口負担を月単位で計算している。実際には受診のたびに端数を処理するので、日ごとの計算へ分ける必要がある
- 一生に1回の項目は、先に計算した月が優先される。後から前の月の実施を足すと、順序が実際の診療と逆になる
- 他の医療機関での算定は分からない。患者への聞き取りか、審査での指摘に頼る
