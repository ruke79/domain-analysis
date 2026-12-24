# プロセス — 社内OLTPシステム

## P1. 組織異動の処理

```mermaid
flowchart LR
    S1[人事発令の申請] --> S2{発令タイプ}
    S2 -- 新規入社 --> S3[Employee行を作成]
    S2 -- 部署異動 --> S4["既存所属の終了日を入力
(update ではなく)"]
    S4 --> S5["新しい所属行をinsert
有効開始日=発令日"]
    S3 --> S6[Position/Department FKを連結]
    S5 --> S6
    S6 --> S7[組織図/人員状況ビューの更新]
```

S4は**「delete してから insert」ではなく「終了日を入れてから新しい行を追加」**だ。

## P2. 多段階決裁

```mermaid
sequenceDiagram
  autonumber
  actor REQ as 申請者
  participant DOC as ApprovalDocument
  participant STP as ApprovalStep
  actor A1 as 一次承認者
  actor A2 as 最終承認者

  REQ->>DOC: 決裁案件を起票 (status=申請中)
  DOC->>STP: ステップ1・2を作成 (status=待機)
  A1->>STP: ステップ1承認
  STP->>STP: status=承認済
  A2->>STP: ステップ2承認
  STP->>STP: status=承認済
  STP->>DOC: 全ステップ承認を検知
  DOC->>DOC: status=承認済に更新 (非正規化キャッシュ)
```

## P3. 福利厚生ポイント利用

```mermaid
sequenceDiagram
  autonumber
  actor E as 社員
  participant ALC as BenefitAllocation
  participant RDM as BenefitRedemption

  E->>ALC: 残ポイント照会 (allocated_points - SUM(points_used))
  alt 残ポイント充足
    E->>RDM: 利用申請 (カタログ商品, points_used)
    RDM->>RDM: INSERT (append-only、残高カラムは直接更新しない)
  else 不足
    E-->>E: 利用不可
  end
```

同時に複数の社員が同じ`BenefitAllocation`を使っても、`BenefitRedemption`へのINSERTのみなので
lost updateが起きない — 残高はいつでも集計(SUM)で再計算できる。
