# クラス図 — 損害保険 契約・保険金

## 1. コンポーネントの境界

```mermaid
flowchart LR
  POL[① 契約] --> PRM[② 保険料]
  CLM[③ 事故・保険金] -->|事故日と記録時点で版を引く| POL
  PRM --> CLS[④ 締め]
  CLM --> CLS
```

## 2. ① 契約

```mermaid
classDiagram
  class Party {
    +nameKanji
    +nameKana
  }
  class Agency {
    +agencyCode
    +name
  }
  class Policy {
    +policyNo
    +insurancePeriod
    +asOf(validAt, knownAt) PolicyVersion
    +endorse(effectiveAt, changes) PolicyTransaction
  }
  class PolicyTransaction {
    +txnType
    +effectiveAt
    +recordedAt
    +reason
    +enteredBy
    +approvedBy
    +isRetroactive() bool
  }
  class PolicyVersion {
    +validPeriod
    +recordedPeriod
    +registrationNo
    +driverAgeCond
    +usageType
    +vehicleInsured
    +vehicleDeductible
    +grade
    +accidentTerm
    +annualPremium
  }
  Party "1" --> "*" Policy : 契約者
  Agency "1" --> "*" Policy : 取扱
  Policy "0..1" --> "0..1" Policy : 前契約
  Policy "1" *-- "1..*" PolicyTransaction : 契約処理
  Policy "1" *-- "1..*" PolicyVersion : 契約内容の版
  PolicyTransaction "1" --> "*" PolicyVersion : 作成する
```

**設計ポイント**

- `Policy` には、契約期間中に変わらないものだけを置く。変わるものはすべて `PolicyVersion` に置く。
  等級は一見変わらないが、前契約の事故の判定が後から決まると変わるので、版に置く。
- **処理(何をしたか)と版(その結果どうなったか)を分ける。** 1回の処理が複数の版を作る。
  遡及訂正が既存の異動をまたぐと、区間ごとに版ができるためである。
- `PolicyVersion` は書き換えない。例外は「記録期間を一度だけ閉じる」ことだけである。

## 3. ② 保険料 と ④ 締め

```mermaid
classDiagram
  class PremiumEntry {
    +entryType
    +amount
    +bookingMonth
  }
  class PremiumReceipt {
    +receivedAt
    +amount
  }
  class ClosingPeriod {
    +bookingMonth
    +closedAt
  }
  class PremiumRule {
    +ruleCode
    +changeMethod
    +cancelMethod
    +roundingUnit
  }
  class ShortRate {
    +maxDays
    +maxMonths
    +rate
  }
  class Tariff {
    +baseAmount
    +vehicleRate
    +annualPremium(version) Money
  }
  Policy "*" --> "1" PremiumRule : 契約時の精算規則
  Policy "*" --> "1" Tariff : 契約時の料率
  PremiumRule ..> ShortRate : 短期率の場合に参照
  PolicyTransaction "1" --> "*" PremiumEntry : 計上する
  Policy "1" --> "*" PremiumReceipt : 領収
  ClosingPeriod "1" --> "*" PremiumEntry : 締める
  ClosingPeriod "1" --> "*" ReserveMovement : 締める
  ClosingPeriod "1" --> "*" ClaimPayment : 締める
```

**設計ポイント**

- 1件の処理に日付が三つある。**効力発生日・記録日・計上月**はそれぞれ別の問いに答えるもので、兼用しない。
- 精算規則と料率は**契約時のものを証券に固定する**。規則を改定しても、契約中の証券の計算は変わらない。
- 年間保険料は版が持つ。同じ異動でも、版によって増減額が違うためである([db-model.md](./db-model.md) の ⑥)。
- `PremiumReceipt` を計上と分けるのは、「計上した」と「受け取った」が別の事実だからである。領収前の事故の判断は領収日時で行う。

## 4. ③ 事故・保険金

```mermaid
classDiagram
  class Accident {
    +accidentNo
    +occurredAt
    +reportedAt
  }
  class GradeDecision {
    +effect
    +decidedAt
    +decidedBy
  }
  class Claim {
    +coverageCode
    +docsCompletedAt
    +dueDate
  }
  class Assessment {
    +knownAt
    +decision
    +amount
    +assessedBy
    +approvedBy
  }
  class ReserveMovement {
    +delta
    +reason
    +bookingMonth
  }
  class ClaimPayment {
    +requestId
    +amount
    +paidAt
    +bookingMonth
  }
  class Subrogation {
    +debtorName
    +recovered
  }
  Policy "1" --> "*" Accident : 対象契約
  Accident "1" *-- "*" GradeDecision : 等級への影響の判定
  Accident "1" *-- "1..*" Claim : 補償・請求者ごと
  Claim "1" *-- "*" Assessment : 査定
  Assessment "*" --> "0..1" PolicyVersion : 適用した版
  Claim "1" *-- "1..*" ReserveMovement : 支払備金の増減
  Assessment "1" --> "*" ClaimPayment : 支払
  ClaimPayment "1" --> "*" Subrogation : 求償
```

**設計ポイント**

- 事故1件から、補償と請求者ごとに複数の `Claim` が生まれる。相手の車の修理と自分の車の修理は、別々に進み別々に終わる。
- `Assessment` は**適用した版と、記録を見た時点を両方持つ**。版の番号だけでは「なぜ古い版を見たのか」を説明できない。
- 支払備金は残高ではなく増減で持つ。月末時点の残高を後から再現できる。

## 5. 状態遷移 — 保険金請求

状態の列は持たない。どの記録があるかで状態が決まり、列との食い違いが起きない。

```mermaid
stateDiagram-v2
  [*] --> 受付済 : 事故受付
  受付済 --> 査定待ち : 必要書類が揃う
  査定待ち --> 免責 : 支払わない判断
  査定待ち --> 支払待ち : 支払う判断
  支払待ち --> 支払済 : 振込
  支払済 --> 査定待ち : 遡及により再確認
  免責 --> 査定待ち : 遡及により再確認
  支払済 --> 完了 : 備金残高ゼロ
  免責 --> 完了 : 備金残高ゼロ
  完了 --> 査定待ち : 遡及により再確認
  完了 --> [*]
```

| 状態 | 判定 |
|---|---|
| 受付済 | `docsCompletedAt` がない |
| 査定待ち | 書類は揃っているが査定がない、または再確認の対象になっている |
| 免責 / 支払待ち | 最新の査定が DENY / PAY で支払がない |
| 支払済 / 完了 | 支払がある / 備金の残高が0 |
