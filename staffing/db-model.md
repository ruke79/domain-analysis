# DBモデル — 人材派遣

[sql/schema.sql](./sql/schema.sql) と [sql/scenario.sql](./sql/scenario.sql) は PostgreSQL 16.16 で実行して確認した。

```bash
createdb staffing
psql -v ON_ERROR_STOP=1 -d staffing -f sql/schema.sql
psql -v ON_ERROR_STOP=1 -d staffing -f sql/scenario.sql
```

## 1. ER図

```mermaid
erDiagram
  CLIENT ||--|{ WORKPLACE : "事業所"
  WORKPLACE ||--|{ ORG_UNIT : "組織単位"
  WORKPLACE ||--o{ LIMIT_NOTICE : "抵触日の通知"
  WORKPLACE ||--o{ OPINION_HEARING : "意見聴取"
  LIMIT_NOTICE ||--o| INDIVIDUAL_CONTRACT : "契約ごとに1通"
  WORKPLACE ||--o{ INDIVIDUAL_CONTRACT : "契約"
  INDIVIDUAL_CONTRACT ||--o{ ASSIGNMENT : "派遣"
  ORG_UNIT ||--o{ ASSIGNMENT : "就業場所"
  WORKER ||--o{ ASSIGNMENT : "就業"
  WORKER ||--|{ EMPLOYMENT : "雇用契約"
  ASSIGNMENT ||--o{ WORK_RECORD : "実績"
  WORKPLACE {
    bigint workplace_id PK
    bigint client_id FK
    text name
    bigint revision
  }
  LIMIT_NOTICE {
    bigint notice_id PK
    bigint workplace_id FK
    date limit_date
    timestamptz received_at
  }
  OPINION_HEARING {
    bigint hearing_id PK
    bigint workplace_id FK
    date current_limit
    date new_limit
    date heard_on
    boolean objected
    date explained_on
  }
  INDIVIDUAL_CONTRACT {
    bigint contract_id PK
    text contract_no UK
    bigint workplace_id FK
    bigint notice_id FK
    timestamptz concluded_at
  }
  WORKER {
    bigint worker_id PK
    text name
    date birth_date
  }
  EMPLOYMENT {
    bigint employment_id PK
    bigint worker_id FK
    daterange term
    boolean indefinite
  }
  ASSIGNMENT {
    bigint assignment_id PK
    bigint contract_id FK
    bigint worker_id FK
    bigint org_unit_id FK
    daterange term
    text job_exemption
    text exemption_basis
    numeric bill_rate
    numeric pay_rate
  }
  WORK_RECORD {
    bigint assignment_id PK, FK
    date work_date PK
    int minutes
    text approved_by
  }
```

## 2. 設計判断

### ① 期間は半開区間で持つ

`[2023-01-01, 2026-01-01)` の上端は「最終日の翌日」、つまり**抵触日そのもの**になる。
終了日を持つ設計で毎回現れる「+1日」が消え、隣り合う契約は隙間なくつながる。

### ② 空白3か月の判定 — 島を見つけるSQL

```sql
SELECT s, e,
       count(*) FILTER (WHERE prev_end IS NULL OR s > (prev_end + interval '3 months')::date)
         OVER (ORDER BY s, e) AS grp
```

- 「直前の行の終了日」を `LAG` で取ると間違える。長い派遣の中に短い派遣が含まれると、直前の行の方が先に終わっている。
  **それまでの最大の終了日**を使う
- 期間の合計が3年かどうかではなく、**起算日から3年**である。空白の期間も経過に含まれる

### ③ 数える期間は、引き算で求める

```sql
datemultirange(派遣期間) - 60歳以後 - 無期雇用の期間
```

PostgreSQL 14 以降の多重範囲型(multirange)を使う。1件の派遣が途中で対象外になっても、行を分けずに計算できる。

| 例 | 派遣期間 | 数える期間 |
|---|---|---|
| 2024-07-01 に60歳 | 2024-04-01 〜 2030-03-31 | 2024-04-01 〜 2024-06-30 |
| 2025-01-01 に無期雇用 | 同上 | 2024-04-01 〜 2024-12-31 |

途中から対象外になる扱いは、原文での確認が必要な設計上の判断である。

### ④ 制約で守れるものと、守れないもの

| 規則 | 守り方 |
|---|---|
| 意見聴取は抵触日の1か月前まで、延長は3年まで | `CHECK`。1行の中で決まる |
| 同じ人を同じ課へ重ねて派遣しない、雇用契約が重ならない | 排他制約 |
| 契約ごとに通知が要る | 一意な外部キー |
| 二つの抵触日にかからない | **関数と点検のビュー**。複数の行と、後から変わる情報に依存する |

最後の一つは登録時の判定だけでは足りない。無期雇用の解消のように、派遣の表に触らずに違反が生まれるためである。

### ⑤ 判定を直列化する

空白の前後に2件の派遣を同時に登録すると、それぞれは3年以内でも、つなげると3年を超えることがある。
互いの行は見えず、排他制約にもかからない。`assign_worker()` は先に事業所の行を更新し、後の処理を待たせる。

### ⑥ 契約の依頼を、契約書の番号で見分ける

応答が届かずに依頼を送り直すと、契約と抵触日の通知が2件ずつできていた。契約書の番号を必須にし、番号も内容も同じなら前の契約を返す。
番号が同じで内容が違えば、黙って前の契約を返さずに止める。

## 3. 動作確認の結果

`scenario.sql` は期待と違えば例外で止まる。全項目が期待どおりだった。

| 確認したこと | 結果 |
|---|---|
| 空白がちょうど3か月 / 3か月と1日 | 続き / 数え直し |
| 自社の開始は 2024-04-01、通知された抵触日は 2026-01-01 | 2026-01-01 以後の派遣を拒否 |
| 意見聴取で事業所単位を延長した後 | 経理課の最終日は 2027-03-31 のまま(個人単位)。総務課へ移れば 2028-12-31(事業所単位) |
| 無期雇用が取り消された場合 | 登録済みの派遣が、二つの制限の両方で点検に挙がる |
| 同じ契約の依頼を再送 | 契約も通知も増えない |
| 176時間の請求 | 派遣料金 440,000円、賃金 299,200円、マージン率 32.0% |
| 期限後の意見聴取、3年を超える延長、通知前の契約、期間外の派遣と就業、根拠のない例外 | すべて拒否 |

シナリオとは別に、次も確かめた。
照合のスクリプトは `schema.sql` を流したDBに対して `python3 verify/limit_date.py <DB名>` で再現できる(Python 3.9 以降の標準ライブラリと psql だけを使う)。何度でも実行でき、DB には何も書き込まない。

- **抵触日の計算を、別の実装と照合した。** 1日ずつ数える Python の計算([verify/limit_date.py](./verify/limit_date.py))と、無作為に作った 4,000通り(重なり、包含、境界の前後1日を多く含む)で比べ、不一致は0件
- **つなげると3年を超える2件を同時に登録**(10回ずつ)。READ COMMITTED では後の1件を個人単位の抵触日で拒否、REPEATABLE READ では直列化エラーで中断。違反は0件
- **派遣 100,000件の点検**は 3.8秒(1回の測定)。1日1回なら毎回全件を計算してよい。1人分の照会は 0.4ミリ秒

## 4. 残っている課題

- 組織単位の統廃合。課の名前が変わっても業務が同じなら、同じ組織単位とみなされうる。前身の組織単位をたどる列が要る
- 事業所単位の履歴は、他社の分を含めて派遣先だけが持つ。派遣先のシステムとして作る場合は、通知ではなく計算が正になる
- 改正で年数や空白の長さが変わった場合に備え、3年・3か月を適用日つきの表に出す
