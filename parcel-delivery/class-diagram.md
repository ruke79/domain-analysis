# クラス図 — 宅配

## 1. 荷物・追跡・補償

```mermaid
classDiagram
  class TermsVersion {
    +valid
    +unattendedOk
    +maxCompensation
    +noticeDays
  }
  class Parcel {
    +trackingNo
    +contractedOn
    +declaredValue
  }
  class DeliveryInstruction {
    +method
    +givenBy
    +receiverAgreed
    +place
    +givenAt
  }
  class ScanEvent {
    +deviceSeq
    +kind
    +method
    +occurredAt
    +receivedAt
    +place
  }
  class DeliveryNotice {
    +channel
    +sentAt
    +succeeded
  }
  class ParcelStatus {
    +kind
    +occurredAt
  }
  class Handover {
    <<view>>
    +handedOverAt
  }
  class DamageClaim {
    +kind
    +damage
    +notifiedAt
    +payable
    +reason
  }
  class Device {
    +name
  }
  TermsVersion "1" --> "*" Parcel : 契約日で決まる
  Parcel "1" *-- "*" DeliveryInstruction : 受取方法
  Parcel "1" *-- "*" ScanEvent : 読み取り
  ScanEvent "1" --> "*" DeliveryNotice : 置き配の通知
  Device "1" --> "*" ScanEvent : 連番を振る
  Parcel "1" -- "0..1" ParcelStatus : 現在の状態(写し)
  ScanEvent ..> ParcelStatus : 発生が後なら更新
  ParcelStatus ..> Handover : 導く
  DeliveryInstruction ..> Handover : 導く
  Parcel "1" --> "0..1" DamageClaim : 補償
```

**設計ポイント**

- **`occurredAt`(読み取った時刻)と `receivedAt`(届いた時刻)を分ける。** 状態は前者で、障害の調査は後者で見る。
- **`ParcelStatus` は写しである。** 正は `ScanEvent` で、写しは壊れても作り直せる。食い違いを探すビューを用意した。
- **引渡しの時点を列に持たない。** 完了の読み取り、指定、約款の三つから導く。取消や、遅れて届いた読み取りがあっても自動で直る。

## 2. 乗務

```mermaid
classDiagram
  class Driver {
    +name
  }
  class Duty {
    +span
  }
  class Driving {
    +span
  }
  class DutyCheck {
    <<view>>
    +bound
    +rest
    +over15h
    +shortRest
  }
  Driver "1" --> "*" Duty : 始業から終業
  Driver "1" --> "*" Driving : 運転していた時間
  Duty ..> DutyCheck : 24時間ごとに集計
```

**設計ポイント**

- 基準を超えた乗務も**記録は拒まない**。実際に起きた事実だからである。拒むのは、同じ人の時間が重なる記録だけ。
- 判定はビューにする。端末の記録が後から直ったときも、判定し直す処理が要らない。
