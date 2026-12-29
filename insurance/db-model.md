# DBモデル — 損害保険 契約・保険金

スキーマ全文は [sql/schema.sql](./sql/schema.sql)、検証は [sql/scenario.sql](./sql/scenario.sql)。
どちらも PostgreSQL 16.16 で実行して確認した。

```bash
createdb insurance
psql -v ON_ERROR_STOP=1 -d insurance -f sql/schema.sql
psql -v ON_ERROR_STOP=1 -d insurance -f sql/scenario.sql
```

## 1. ER図

```mermaid
erDiagram
  PARTY ||--o{ POLICY : "契約者"
  AGENCY ||--o{ POLICY : "取扱"
  POLICY |o--o| POLICY : "前契約"
  POLICY ||--o{ POLICY_TRANSACTION : "契約処理"
  POLICY ||--o{ POLICY_VERSION : "契約内容の版"
  POLICY_TRANSACTION ||--o{ POLICY_VERSION : "作成"
  POLICY_TRANSACTION ||--o{ PREMIUM_ENTRY : "計上"
  POLICY ||--o{ PREMIUM_RECEIPT : "領収"
  POLICY ||--o{ ACCIDENT : "事故"
  ACCIDENT ||--o{ CLAIM : "補償・請求者ごと"
  PARTY ||--o{ CLAIM : "請求者"
  CLAIM ||--o{ ASSESSMENT : "査定"
  POLICY_VERSION |o--o{ ASSESSMENT : "適用した版"
  CLAIM ||--o{ RESERVE_MOVEMENT : "支払備金"
  ASSESSMENT ||--o{ CLAIM_PAYMENT : "支払"
  CLAIM_PAYMENT ||--o{ SUBROGATION : "求償"

  POLICY {
    bigint policy_id PK
    text policy_no UK
    tstzrange insurance_period
    bigint previous_policy_id FK
    int grade
    int accident_term
  }
  POLICY_TRANSACTION {
    bigint txn_id PK
    bigint policy_id FK
    text txn_type
    timestamptz effective_at
    timestamptz recorded_at
    text entered_by
    text approved_by
  }
  POLICY_VERSION {
    bigint version_id PK
    bigint policy_id FK
    tstzrange valid_period
    tstzrange recorded_period
    text registration_no
    int driver_age_cond
    text usage_type
    numeric vehicle_insured
    numeric vehicle_deductible
    bigint created_by_txn FK
  }
  PREMIUM_ENTRY {
    bigint entry_id PK
    bigint txn_id FK
    text entry_type
    numeric amount
    date booking_month
  }
  PREMIUM_RECEIPT {
    bigint receipt_id PK
    bigint policy_id FK
    timestamptz received_at
    numeric amount
  }
  ACCIDENT {
    bigint accident_id PK
    bigint policy_id FK
    timestamptz occurred_at
    timestamptz reported_at
    text grade_effect
  }
  CLAIM {
    bigint claim_id PK
    bigint accident_id FK
    text coverage_code
    timestamptz docs_completed_at
    date due_date
  }
  ASSESSMENT {
    bigint assessment_id PK
    bigint claim_id FK
    bigint applied_version_id FK
    timestamptz known_at
    text decision
    numeric amount
  }
  RESERVE_MOVEMENT {
    bigint movement_id PK
    bigint claim_id FK
    numeric delta
    text reason
    date booking_month
  }
  CLAIM_PAYMENT {
    bigint payment_id PK
    bigint assessment_id FK
    numeric amount
    date booking_month
  }
```

`closing_period`(締めた計上月)は、外部キーではなくトリガーで三つの表に効かせる。締めていない月には行がないためである。

## 2. 二つの時間軸

`policy_version` の1行は「**valid_period の間、契約はこの内容だった**、と会社は **recorded_period の間、記録していた**」と読む。

6/25 に、6/10 へ遡る車両入替を記録した後の状態は次のようになる。

| 有効期間 | 記録期間 | 車両 |
|---|---|---|
| 4/1 〜 翌4/1 | 3/20 〜 **6/25** | 旧 |
| 4/1 〜 6/10 | 6/25 〜 | 旧 |
| 6/10 〜 翌4/1 | 6/25 〜 | 新 |

1行目を消していないので、同じ事故日(6/18)に二通りの問いを立てられる。

```sql
-- 6/22 の担当者には、どう見えていたか → 旧い車
SELECT * FROM policy_as_of(1, '2026-06-18 08:30', '2026-06-22');
-- いま分かっている正しい内容は何か     → 新しい車
SELECT * FROM policy_as_of(1, '2026-06-18 08:30', now());
```

## 3. 設計判断

### ① 重なりは、アプリではなく制約で防ぐ

```sql
EXCLUDE USING gist (policy_id WITH =, valid_period WITH &&, recorded_period WITH &&)
```

「同じ契約の同じ時点について、同じ時期に、二通りの内容を記録している」状態を DB が拒否する。
有効期間だけの制約では、訂正前の行を残せない。**二つの期間が両方とも重なるとき**だけを禁止するのが要点である。

この制約が防ぐのは重なりであり、**隙間は防がない**。隙間は解約後の正しい状態でもあるため、
版の作成を `endorse_policy()` に集約し、検証シナリオで `range_agg` を使って確かめている。

### ② 異動は「項目の上書き」であって「行の置き換え」ではない

8/1 からの年齢条件変更が登録済みの契約に、7/1 へ遡る使用目的の訂正を入れる。行ごと置き換えると、8/1 の変更が消える。
`endorse_policy()` は重なる版を一つずつ処理し、指定された項目だけを差し替える。

| 有効期間 | 年齢条件 | 使用目的 |
|---|---|---|
| 6/10 〜 7/1 | 26歳 | レジャー |
| 7/1 〜 8/1 | 26歳 | **通勤** |
| 8/1 〜 翌4/1 | **35歳** | **通勤** |

ただし、同じ項目について先日付の異動があると、それも上書きされる。途中で止めたい場合は `p_effective_to` で終わりを指定する。

### ③ 査定は、版と記録時点の両方を固定する

版の番号だけを残すと「なぜ古い版を使ったのか」が説明できず、記録時点だけを残すと問い合わせを再実行しなければならない。
さらに、記録時刻が決まってからコミットされるまでの間に照会すると、**後から同じ時点を指定しても結果が変わりうる**。
版の番号を持っていれば、この場合も判断の根拠は動かない。

### ④ 遡及は禁止せず、並べて見せる

`after_loss_review` は、事故の後に記録され、効力が事故以前へ遡る処理を抽出する。
期限内の車両入替もアフロス契約も同じ形で現れるので、ビューは**判定をしない**。人が見るべきものを漏らさないことが役割である。

新規契約の偽装も、記録日時を入力者に決めさせなければ同じ条件で拾える。
そのため本番では `recorded_at` を画面や API から受け取ってはならない。

### ⑤ 追記のみをトリガーで守る

契約処理・保険料・査定・備金・支払は UPDATE と DELETE を拒否する。`policy_version` だけは
「記録期間を一度だけ閉じる」更新を許す。表の所有者はトリガーを無効にできるので、アプリの接続には所有者以外のロールを使う。

## 4. 動作確認の結果

`scenario.sql` は期待と違えば例外で止まる。全項目が期待どおりだった。

| 確認したこと | 結果 |
|---|---|
| 同じ事故日を、異なる記録時点で照会 | 6/22 時点は旧い車、6/30 時点は新しい車 |
| 後続の異動をまたぐ遡及訂正 | 後続の異動が残り、保険期間に隙間がない |
| 事故後に遡及した処理の抽出 | 1件を抽出 |
| 旧い記録で査定した支払の抽出 | 1件を抽出 |
| 重なる版、版の書き換え、処理の削除、承認者なしの遡及、本人による承認、対象外項目の変更、締めた月への計上 | 7件すべて拒否 |
| 解約後の照会 | 解約日以後は版なし。解約前と、解約を記録する前の見え方は残る |
| 20等級で3等級ダウン事故1件 | 17等級・適用期間3年、4年後に20等級・0年(公開されている説明例と一致) |

別に、10万契約のデータベースで次の二つを確かめた。

**同じ契約への異動を20件同時に実行** — エラー0件、20件すべて反映、版の隙間なし。

**事故日の契約内容の照会** — 型の不一致で索引が使われない落とし穴があった。

| 条件の書き方 | 実行計画 | 読んだブロック |
|---|---|---|
| `policy_id = 77777`(リテラルが int) | **Seq Scan** | 1,433 |
| `policy_id = 77777::bigint` | 排他制約の GiST 索引 | 31 |
| `policy_as_of(77777, ...)`(引数が bigint) | 排他制約の GiST 索引 | 4 |
| `policy_id` の B-tree 索引を追加し、int リテラル | B-tree 索引 | 6 |

`btree_gist` の演算子は同じ型同士の比較しか持たないため、int と bigint の比較では GiST 索引を使えない。
エラーにならず遅くなるだけなので気づきにくい。スキーマには B-tree 索引を加えてある。
(1回ずつの測定で、ブロック数はキャッシュの状態を含む目安である)

## 5. 残っている課題

- `endorse_policy()` は保険料の差額を計算しない。日割・月割の規則が会社により異なるため、計上は呼び出し側で行う
- 支払額の合計が査定額を超えないことは、まだ制約で守っていない
- 版の件数が大きくなった場合の、記録期間によるパーティション分割は検討していない
