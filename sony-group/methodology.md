# 方法論 — ソニーグループの事例で見る

ユースケース → クラス図 → プロセスフロー → 関係の決定 → ER図まで、実在する日本の上場企業(ソニーグループ)の
開示データで全工程を追跡する。

## 1. ユースケース図

「誰が何のためにこのデータを使うのか」をまず決める。これが決まらないと、以降の設計全体がぶれる。

```mermaid
flowchart TB
    subgraph Actors
    A1((アナリスト))
    A2((開示収集バッチ))
    A3((投資家/閲覧者))
    end

    A2 -->|定期実行| UC1[新規開示の収集]
    A1 --> UC2[セグメント実績の照会]
    A1 --> UC3[関係会社の状況照会]
    A1 --> UC4[年度別の数値訂正履歴比較]
    A3 --> UC2
    A3 --> UC5[同業種内の企業比較]
```

ここで先に拾っておくべきなのが**「数値訂正履歴比較」**というユースケースだ。これをユースケース段階で落とすと、後でDBに
「最新値だけ」を保存することになり、会計年度ごとの数値が提出書類ごとに書き換わる実際の現象(ソニーグループの2024年度
営業利益が2025年提出分と2026年提出分で異なる値になっていた事例)を扱えなくなる。**ユースケースがモデルの器の大きさを
決める。**

## 2. クラス図

リレーショナルに正規化する前に、ドメインオブジェクトのレベルで「何が独立した実体か」を先に整理する。

```mermaid
classDiagram
    class Company {
      +edinetCode
      +ticker
      +companyName
      +industryCode
    }
    class Disclosure {
      +docType
      +fiscalYear
      +filedDate
      +edinetDocId
    }
    class Segment {
      +segmentName
    }
    class SegmentFinancial {
      +revenue
      +operatingProfit
    }
    class AffiliatedCompany {
      +name
      +relationType
      +ownershipPct
      +businessDesc
    }
    class EmployeeStat {
      +employeeCount
      +avgAge
      +avgTenureYears
    }

    Company "1" --> "*" Disclosure : 提出する
    Disclosure "1" --> "*" SegmentFinancial : 含む
    Segment "1" --> "*" SegmentFinancial : 実績を持つ
    Disclosure "1" --> "*" AffiliatedCompany : 明示する
    Disclosure "1" --> "*" EmployeeStat : 明示する
    Segment "0..1" --> "*" AffiliatedCompany : 所属する
```

この段階ですでに重要な判断を下している: **SegmentFinancialをSegmentの属性ではなく独立したクラスとして分離した**こと。
Segment(セグメント定義)とSegmentFinancial(特定の報告書における実績値)はライフサイクルが異なる — セグメント名は
何年も維持されるが、実績値は報告書ごとに新しく生まれる。

## 3. プロセスフロー

```mermaid
flowchart LR
    S1[EDINET開示一覧の取得] --> S2{新規/訂正文書か?}
    S2 -- いいえ --> END1[スキップ]
    S2 -- はい --> S3[XBRLのダウンロード]
    S3 --> S4["セクション別パース
(事業内容/セグメント/関係会社/従業員)"]
    S4 --> S5[ステージングテーブルへ格納]
    S5 --> S6{"検証
セグメント合計=連結合計?"}
    S6 -- 不一致 --> S7[例外キューへ隔離]
    S6 -- 一致 --> S8["disclosureへ新規row insert
— 既存rowは絶対に更新しない"]
    S8 --> S9[集計/レポートビューの更新]
```

S8で**「update」ではなく「insert」**にしている。訂正報告書が来ても既存のdisclosure行は触らず、新しい行を追加する。

## 4. 関係決定の考慮事項

### ① 1:1 か 1:N か
Companyと「最新サマリー」は1:1に見えるが、実際にはCompanyが毎年新しいDisclosureを提出するので**1:N**になる。

### ② N:Mが隠れていないか確認する
Segment ↔ AffiliatedCompanyが疑わしい箇所だ。1:N(NULL許容)で始め、実測データでまたがる事例が出たらその時N:Mに
格上げする。

### ③ 履歴・バージョン管理をどの階層に置くか
最も重要な決定だ。「同じfiscal_yearなのに数値が違う」を扱う方法は3通りある — **(a)** Disclosureにバージョンを
持たせる、**(b)** 各ファクトテーブルに直接バージョンチェーンを持たせる、**(c)** 最新値テーブル+アーカイブに分離。
「数値訂正履歴比較」が核心ユースケースなら(a)が正しい。

### ④ 正規化のレベル
セグメント構成自体が報告書ごとに変わる企業では、segmentNameをファクトテーブルにテキストとして直接持たせる方が
実務的な場合がある。

### ⑤ 参照整合性・削除方針
Disclosureは絶対に削除しない(監査証跡)。

## 5. 最終ER図

```mermaid
erDiagram
    COMPANY ||--o{ DISCLOSURE : "提出する"
    DISCLOSURE ||--o{ SEGMENT_FINANCIAL : "含む"
    SEGMENT ||--o{ SEGMENT_FINANCIAL : "実績を持つ"
    DISCLOSURE ||--o{ AFFILIATED_COMPANY : "明示する"
    SEGMENT |o--o{ AFFILIATED_COMPANY : "所属する(nullable)"
    DISCLOSURE ||--o{ EMPLOYEE_STAT : "明示する"
    SEGMENT |o--o{ EMPLOYEE_STAT : "所属する(nullable)"

    COMPANY {
        bigint company_id PK
        varchar edinet_code
        varchar ticker
        varchar company_name
    }
    DISCLOSURE {
        bigint disclosure_id PK
        bigint company_id FK
        varchar doc_type
        int fiscal_year
        date filed_date
    }
    SEGMENT {
        bigint segment_id PK
        bigint company_id FK
        varchar segment_name
    }
    SEGMENT_FINANCIAL {
        bigint disclosure_id FK
        bigint segment_id FK
        bigint revenue
        bigint operating_profit
    }
    AFFILIATED_COMPANY {
        bigint affiliate_id PK
        bigint disclosure_id FK
        bigint segment_id FK
        varchar name
        decimal ownership_pct
    }
```

## まとめ

**ユースケース(数値訂正履歴比較)がクラス設計(Segment/SegmentFinancialの分離)を決め、それが関係のカーディナリティ
(1:N + append-only)と正規化レベルまで一貫して降りてくる流れ**だった。
