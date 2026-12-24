# G&NS 社内OLTPシステム — 組織・人事・プロジェクト

ソニーグループのセグメント開示モデル(外部視点、[../methodology.md](../methodology.md))から一段掘り下げ、
ゲーム&ネットワークサービス(SIE)事業部の内部運用システムをOLTPとして具体化する。ここで設計する構造自体は
**どの会社の社内システムにも応用できる**一般的なものである。

## まず範囲を絞る

SIEは実際には法人格を持つ子会社(スタジオ)の集合体だ — Naughty Dog、Insomniac Games、Guerrilla Games、
Bend Studio、Sucker Punch Productions、Media Molecule、Polyphony Digitalなどは全てSIE傘下の実在する
1st-partyスタジオで、それぞれがゲームタイトルを開発する一方、PSN(PlayStation Network)のようなプラットフォーム
サービスは別組織(Platform/Network事業部)が運営している。この「法人 ↔ 組織 ↔ プロジェクト」の三重構造が
OLTPモデルの核心的な難所だ。

## システムコンテキスト

```mermaid
flowchart LR
  subgraph FRONT[現場]
    HR[HR担当者]
    PM[プロジェクトマネージャー]
    STU[スタジオ長]
  end

  subgraph CORE[社内OLTP]
    ORG[組織<br/>Company・Department・DepartmentAssignment]
    POS[等級<br/>Position・PositionHistory]
    PRJ[プロジェクト<br/>Project・ProjectAssignment]
    FIN[財務<br/>Compensation・Expense・Budget・ExchangeRate]
    APR[決裁<br/>ApprovalDocument・ApprovalStep・FileAttachment]
    SEC[セキュリティ<br/>Role・Permission・EmployeePii]
    BEN[福利厚生<br/>BenefitProgram・BenefitAllocation・TrainingSupport]
    AUD[監査・評価<br/>AuditLog・PerformanceReview]
  end

  HR --> ORG & POS & BEN
  PM --> PRJ
  STU --> ORG & PRJ

  ORG -.-> APR
  POS -.-> APR
  FIN -.-> APR
  BEN -.-> APR
  ORG --> AUD
  FIN --> AUD
```

## 用語集

| 用語 | 意味 | クラス |
|---|---|---|
| DepartmentAssignment | 社員の所属部署の履歴(現在値を直接持たせない) | `DepartmentAssignment` |
| PositionHistory | 等級(昇進・昇格)の履歴。所属とは変更周期が違うため別テーブル | `PositionHistory` |
| ApprovalDocument / ApprovalStep | 決裁案件そのもの / 多段階承認の各ステップ | `ApprovalDocument`, `ApprovalStep` |
| Compensation | 給与履歴(昇進なしの昇給もあるためPositionHistoryと分離) | `Compensation` |
| Budget / ExchangeRate | 部署・プロジェクトの予算 / 多通貨換算の基準レート | `Budget`, `ExchangeRate` |
| EmployeePii | 住所・口座番号等の機微情報(Employee本体から1:1分離) | `EmployeePii` |
| BenefitAllocation / BenefitRedemption | 福利厚生ポイントの付与(ledger) / 使用履歴 | `BenefitAllocation`, `BenefitRedemption` |
| AuditLog | 全テーブル共通の変更監査ログ(ここだけポリモーフィックを許容) | `AuditLog` |
