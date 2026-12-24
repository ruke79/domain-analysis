# プロセス — プレイヤー/サービスドメイン

## P1. 購入 → 所有権付与

```mermaid
flowchart LR
    S1[プレイヤーが決済リクエスト] --> S2["Transaction行を作成
status=pending"]
    S2 --> S3{決済ゲートウェイの承認?}
    S3 -- 失敗 --> S4[status=failedに更新]
    S3 -- 成功 --> S5["status=completedに更新
(update、ただし金額/時刻は不変)"]
    S5 --> S6["Entitlement行をinsert
acquired_at=決済時刻"]
    S6 --> S7[プレイヤーライブラリビューの更新]
```

`Transaction`は**状態だけupdate**し(pending→completed/failed)、`Entitlement`(所有権)は決済が確定した後にのみ
**新規insert**される。返金が来てもEntitlementを削除せず`revoked_at`を埋める方式(append-only原則)を使う。

## P2. 通報処理

```mermaid
sequenceDiagram
  autonumber
  actor P1 as 通報者
  participant RPT as Report
  actor CS as CS担当者(社内Employee)

  P1->>RPT: 通報 (被通報者, 理由)
  RPT->>CS: 審査依頼
  CS->>RPT: 判定 (reviewed_by=CS担当者のemp_id, reviewed_at)
  Note over RPT,CS: この審査プロセス全体は社内OLTPのAuditLogに自動的に残る
```

`Report.reviewed_by`が社内OLTPの`Employee`を指す — これが二つのドメインが実際に交差する箇所である。
