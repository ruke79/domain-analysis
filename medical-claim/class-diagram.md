# クラス図 — 診療報酬請求

## 1. マスターとルール

```mermaid
classDiagram
  class Item {
    +itemCode
    +kind
    +name
  }
  class ItemVersion {
    +valid
    +points
    +priority
    +standardCode
    +minAge
    +maxAge
  }
  class ExclusiveRule {
    +scope
    +valid
  }
  class FrequencyRule {
    +unit
    +maxCount
    +valid
  }
  class Indication {
    +diseaseCode
  }
  class FacilityStandard {
    +standardCode
    +valid
  }
  Item "1" *-- "1..*" ItemVersion : 改定ごとの点数
  Item "2" <-- "*" ExclusiveRule : 背反する2項目
  Item "1" <-- "*" FrequencyRule : 回数の上限
  Item "1" <-- "*" Indication : 適応の傷病名
  ItemVersion "*" ..> "0..1" FacilityStandard : 届出が必要
```

**設計ポイント**

- **ルールをプログラムではなくデータにする。** 改定のたびに数が変わるため。どのルールで除外したかも番号で残せる。
- ルールにも有効期間を持たせる。点数だけを版管理して、ルールを最新のもので上書きすると、過去の月を再請求したときに結果が変わる。

## 2. 実施から請求まで

```mermaid
classDiagram
  class Patient {
    +birthDate
  }
  class Coverage {
    +insurerNo
    +sharePct
    +valid
  }
  class Subsidy {
    +priority
    +payerNo
    +monthlyCap
    +valid
  }
  class Diagnosis {
    +diseaseCode
    +term
  }
  class Act {
    +performedOn
    +itemCode
    +qty
  }
  class Claim {
    +serviceMonth
    +submittedAt
    +calculate()
    +reopen()
  }
  class ClaimLine {
    +points
    +claimedQty
    +droppedQty
    +reason
    +ruleId
  }
  class ReviewResult {
    +outcome
    +points
    +reason
    +notifiedOn
  }
  class CopayEntry {
    +serviceMonth
    +amount
  }
  Patient "1" *-- "*" Coverage : 保険
  Patient "1" *-- "*" Subsidy : 公費
  Patient "1" *-- "*" Diagnosis : 傷病名
  Patient "1" *-- "*" Act : 実施の記録
  Act "0..1" <-- "0..1" Act : 取消
  Patient "1" --> "*" Claim : 診療月ごと
  Coverage "1" --> "*" Claim : 請求先
  Claim "0..1" <-- "0..1" Claim : 再請求
  Claim "1" *-- "*" ClaimLine : 明細
  Act "1" <-- "*" ClaimLine : 算定の結果
  Claim "1" --> "*" ReviewResult : 返戻と査定
  Patient "1" *-- "*" CopayEntry : 窓口の入出金
```

**設計ポイント**

- **`Act`(事実)と `ClaimLine`(解釈)を分ける。** ルールの誤りに気づいたら、事実はそのままに計算だけをやり直せる。
- `ClaimLine` は、算定しなかったものも持つ。「なぜ請求していないのか」に答えられないと、請求漏れを見つけられない。
- 点数は `ClaimLine` に写す。提出した請求書の内容は、マスターを直しても変わってはならない。
- 請求の状態は列に持たず、記録から導く。返戻と再請求の記録が、そのまま状態の根拠になる。
