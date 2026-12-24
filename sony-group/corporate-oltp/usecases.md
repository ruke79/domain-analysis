# ユースケース — 社内OLTPシステム

## 1. アクター

| アクター | 説明 |
|---|---|
| HR担当者 | 社員登録・組織異動、承認、福利厚生/教育費支援の審査 |
| プロジェクトマネージャー | プロジェクト別人員アサイン、プロジェクト進捗管理 |
| スタジオ長 | 組織図の照会、部署別人員状況の集計 |
| 承認者(役席) | 発令・昇進・経費・教育費支援の決裁 |
| 月次バッチ | 監査ログ集計、福利厚生ポイント失効処理 |

## 2. ユースケース図

```mermaid
flowchart TB
    subgraph Actors
    A1((HR担当者))
    A2((プロジェクトマネージャー))
    A3((スタジオ長))
    end

    A1 --> UC1[社員登録/組織異動]
    A3 --> UC2[組織図の照会]
    A2 --> UC3[プロジェクト別人員アサイン]
    A3 --> UC4[部署別人員状況の集計]
    A2 --> UC5[プロジェクト進捗管理]
```

ユースケースがモデルをあらかじめ決める — **「組織異動」**が入っていれば、Employee-Department関係を「今の所属」
だけでなく**履歴**として扱う必要があることが、この時点で既に確定する。

## 3. ユースケース仕様

### 組織異動(人事発令)

| 項目 | 内容 |
|---|---|
| 入力 | 発令タイプ(新規入社/部署異動/昇進) |
| 正常フロー | 新規入社ならEmployee行を作成、部署異動なら既存`DepartmentAssignment`の終了日を入力してから新しい行をinsert |
| 業務規則 | 既存所属行はupdateではなく終了日を入れてから新規追加する(delete・updateしない) |
| 事後条件 | 組織図/人員状況ビューの更新 |

### 多段階決裁

| 項目 | 内容 |
|---|---|
| 入力 | 決裁対象(DepartmentAssignment/PositionHistory/Compensation/Expense/TrainingSupport) |
| 正常フロー | ApprovalDocumentを起票 → ApprovalStepを段階順に作成 → 各段階の承認者が承認 → 最終段階承認でApprovalDocument.statusが自動更新 |
| 例外 | いずれかの段階で却下 → ApprovalDocument.status=却下、対象の変更は適用しない |

### 福利厚生ポイント利用

| 項目 | 内容 |
|---|---|
| 入力 | 社員ID、カタログ商品 |
| 正常フロー | 残ポイントを`allocated_points - SUM(points_used)`で計算 → 不足なければBenefitRedemption行をinsert |
| 業務規則 | 残高カラムを直接UPDATEせず、使用履歴をappend-onlyの元帳として積み上げる(同時利用時のlost update防止) |
