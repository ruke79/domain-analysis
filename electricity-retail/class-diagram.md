# クラス図 — 電力小売

## 1. 契約と料金プラン

```mermaid
classDiagram
  class SupplyPoint {
    +pointNo
  }
  class SwitchRequest {
    +requestId
    +startOn
    +status
    +activate()
  }
  class Contract {
    +customer
    +term
  }
  class Plan {
    +name
    +market
  }
  class PlanVersion {
    +valid
    +baseFee
  }
  class PriceBand {
    +slots
    +tier
    +price
  }
  class MonthlyRate {
    +kind
    +months
    +price
  }
  SupplyPoint "1" --> "*" Contract : 期間は重ならない
  SupplyPoint "1" --> "*" SwitchRequest : 進行中は1件
  SwitchRequest "0..1" --> "0..1" Contract : 開始すると作られる
  Plan "1" --> "*" Contract : 適用
  Plan "1" *-- "1..*" PlanVersion : 改定ごと
  PlanVersion "1" *-- "1..*" PriceBand : 時間帯 × 段階
  MonthlyRate "*" .. "*" Plan : 全プラン共通
```

**設計ポイント**

- **段階制と時間帯別を、別のクラスに分けない。** どちらも「コマの範囲 × 使用量の範囲 → 単価」で表せる。
  段階制はコマの範囲が1つ、時間帯別は段階が1つの場合にすぎない。両方を組み合わせたプランも、そのまま入る。
- **`PlanVersion` と `MonthlyRate` を分ける。** 前者は使用日、後者は請求月で引く。
  同じ表に入れて「適用開始日」とだけ書くと、賦課金を使用日で切り替える誤りが起きる。

## 2. 30分値と請求

```mermaid
classDiagram
  class ReadingDay {
    +useDate
    +kind
    +receivedAt
    +kwh[48]
  }
  class MarketPrice {
    +useDate
    +receivedAt
    +prices[48]
  }
  class BillingPeriod {
    +billMonth
    +cycle
    +period
  }
  class Bill {
    +version
    +asOf
    +total
    +charge
    +inputs
  }
  class BillLine {
    +kind
    +detail
    +qty
    +amount
  }
  class Contract {
    +term
  }
  Contract "1" --> "*" BillingPeriod : 検針期間
  BillingPeriod "1" *-- "*" Bill : 計算し直すたびに増える
  Bill "1" *-- "1..*" BillLine : 内訳
  Bill ..> ReadingDay : asOf までに届いた確定値
  Bill ..> MarketPrice : asOf までに届いた価格
```

**設計ポイント**

- **`asOf` が、請求と元データをつなぐ。** 使った30分値を請求の側に写さなくても、時点を指定すれば同じ値を取り出せる。
- `cycle`(検針期間)と `period`(そのうち契約していた期間)を分ける。月の途中で始めた契約の日割りは、`period` の日数を `cycle` の日数で割る。

## 3. 切替の状態

```mermaid
stateDiagram-v2
  [*] --> REQUESTED : 申込
  REQUESTED --> MATCHING : 照合を依頼
  MATCHING --> METER_PENDING : 計器の交換が必要
  MATCHING --> ACTIVE : 供給開始
  METER_PENDING --> ACTIVE : 供給開始
  MATCHING --> REJECTED : 照合できない
  REQUESTED --> CANCELLED : 取消
  MATCHING --> CANCELLED : 取消
  METER_PENDING --> CANCELLED : 取消
  ACTIVE --> [*]
```
