# プロセス — 電力小売

## P1. 切替

```mermaid
sequenceDiagram
  autonumber
  actor C as 需要家
  participant R as 小売
  participant O as スイッチング支援システム
  C->>R: 申込(供給地点特定番号、希望プラン)
  R->>R: 進行中の申込がないか確認
  R->>O: 照合を依頼
  alt 照合できない
    O-->>R: 不一致
    R-->>C: 内容の確認を依頼
  else 照合できた
    O-->>R: 開始日
    R->>R: 状態を ACTIVE にし、契約を作る(同じトランザクション)
    O-->>R: 開始の通知の再送
    R->>R: 作成済みの契約を返すだけ
  end
```

## P2. 検針から請求まで

```mermaid
flowchart TD
  A[確定値を受信] --> B{期間の全日がそろったか}
  B -- いいえ --> A
  B -- はい --> C[使用日で単価の版に分ける]
  C --> D[版ごとに基本料金を日割り]
  C --> E[版 × 時間帯ごとに使用量を集計]
  E --> F[段階の境目を日数で按分し、単価を掛ける]
  D --> G[請求月の賦課金・燃料費調整を足す]
  F --> G
  G --> H[合計の1円未満を切り捨て]
  H --> I[計算した時点を記録して請求]
```

## P3. 訂正と再計算

```mermaid
sequenceDiagram
  autonumber
  participant T as 送配電事業者
  participant R as 小売
  participant C as 需要家
  T->>R: 確定値の訂正(4月15日分)
  R->>R: 届いた時刻を付けて、新しい行として保存
  R->>R: 請求済みの期間に当たるかを毎日確認
  R->>R: 新しい時点で計算し直す
  R->>R: 前の版との差額を、新しい版として保存
  R->>C: 次の請求で差額を精算
```

## P4. 四つの時間の軸

```mermaid
flowchart LR
  subgraph S1[使用日で決まる]
    A[電力量料金の単価]
    B[市場価格]
  end
  subgraph S2[請求月で決まる]
    C[再エネ賦課金]
    D[燃料費調整]
  end
  subgraph S3[届いた時で決まる]
    E[どの確定値を使うか]
  end
  S1 --> Z[1か月分の請求<br/>検針期間]
  S2 --> Z
  S3 --> Z
```
