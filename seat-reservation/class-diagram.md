# クラス図 — 座席予約

```mermaid
classDiagram
  class Station {
    +name
  }
  class TrainRun {
    +trainName
    +serviceDate
    +onSaleAt() DateTime
  }
  class TrainStop {
    +seq
    +departAt
  }
  class RunSeat {
    +seatNo
    +seatClass
    +blocked
  }
  class Fare {
    +seatClass
    +valid
    +amount
  }
  class Reservation {
    +requestId
    +status
    +createdAt
  }
  class SeatAllocation {
    +segment
    +allocatedAt
    +holdUntil
    +releasedAt
    +releaseReason
  }
  class PaymentEntry {
    +entryType
    +amount
    +recordedAt
  }
  TrainRun "1" *-- "2..*" TrainStop : 停車駅
  Station "1" --> "*" TrainStop : 駅
  TrainRun "1" *-- "1..*" RunSeat : 売れる座席
  RunSeat "1" --> "*" SeatAllocation : 区間ごとの割り当て
  Reservation "1" *-- "1..*" SeatAllocation : 変更すると増える
  Reservation "1" *-- "*" PaymentEntry : 入出金
  Station "1" --> "*" Fare : 発駅・着駅
```

**設計ポイント**

- **座席は車両ではなく列車(運行日ごと)に持たせる。** 販売止めも車両の変更も列車ごとに起こる。同時予約のロックの単位にもなる。
- **割り当て(`SeatAllocation`)と予約(`Reservation`)を分ける。** 変更すると、予約は同じまま割り当てが増える。
  放した割り当ても残るので、「前日に変更した券」の手数料を後から判定できる。
- 区間は駅の番号ではなく**停車順**で持つ。列車によって停車駅が違うため、駅の番号の大小は順序を表さない。
- 入出金は追記のみ。払戻しは売上を消さず、返金と手数料の2行を足す。

## 状態遷移

```mermaid
stateDiagram-v2
  [*] --> HELD : 仮押さえ
  HELD --> TICKETED : 期限内に購入
  HELD --> CANCELLED : 取消
  TICKETED --> TICKETED : 変更(1回まで)
  TICKETED --> CANCELLED : 払戻し
  CANCELLED --> [*]
```

**「期限切れ」という状態は作らない。** 期限は時刻が来れば過ぎるもので、更新処理が遅れると状態と実際がずれる。
`holdUntil` と現在時刻を比べて判定し、席を次の人に渡すときに初めて `EXPIRED` を記録する。
