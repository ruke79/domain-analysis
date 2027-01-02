# プロセス — 宅配

## P1. 読み取りの反映

```mermaid
sequenceDiagram
  autonumber
  participant H as 端末
  participant R as 追跡
  participant S as 現在の状態
  H->>H: 読み取り。連番と時刻を付けて端末に保存
  Note over H: 圏外
  H->>R: つながったら、まとめて送信
  R->>R: 荷物の順に並べて記録。同じ連番は飛ばす
  alt 今の状態より後に起きた
    R->>S: 更新
  else 前に起きた
    R->>S: 何もしない(記録は残る)
  end
  R-->>H: 新しく記録した件数
  Note over H,R: 応答が届かなければ、端末は同じ内容を再送する
```

## P2. 配達

```mermaid
flowchart TD
  A[持ち出し] --> B{最後の指定}
  B -- 対面・指定なし --> C{在宅か}
  C -- はい --> D[対面で渡す]
  C -- いいえ --> E[不在を記録]
  E --> F[再配達の依頼を待つ]
  F --> A
  B -- 置き配 --> G[指定の場所に置く]
  B -- 宅配ボックス --> I{空きがあるか}
  I -- はい --> J[ボックスに入れる]
  I -- いいえ --> C
  D --> Z([完了を記録])
  G --> Z
  J --> Z
  Z --> K{置き配か<br>宅配ボックスか}
  K -- はい --> N[荷受人へ通知<br>失敗したら別の方法で送る]
```

ボックスが満杯だったときに、運転者の判断で玄関前に置くと、指定と違う方法になり、引渡しと認められない。

## P3. 荷物の状態

```mermaid
stateDiagram-v2
  [*] --> ACCEPTED : 受付
  ACCEPTED --> DEPARTED : 発送
  DEPARTED --> ARRIVED : 到着
  ARRIVED --> DEPARTED : 次の拠点へ
  ARRIVED --> OUT_FOR_DELIVERY : 持ち出し
  OUT_FOR_DELIVERY --> ABSENT : 不在
  ABSENT --> OUT_FOR_DELIVERY : 再配達
  OUT_FOR_DELIVERY --> DELIVERED : 完了
  DELIVERED --> CANCEL_DELIVERED : 誤りの取消
  CANCEL_DELIVERED --> OUT_FOR_DELIVERY : 配達のやり直し
  ABSENT --> RETURNED : 返送
  DELIVERED --> [*]
  RETURNED --> [*]
```

これは業務の標準の流れであり、**DBでは順序を強制しない。** 読み取りの漏れや遅れで途中が抜けることは日常的に起きる。
順序の違反で記録を拒むと、実際に配達した事実まで失われる。

## P4. 補償の判定

```mermaid
flowchart TD
  A([紛失・き損の申し出]) --> B{引渡しは済んでいるか}
  B -- いいえ --> P[損害額を限度額まで補償]
  B -- はい --> C{申し出の種類}
  C -- 紛失 --> N[補償しない]
  C -- き損 --> D{引渡しから14日以内か}
  D -- はい --> P
  D -- いいえ --> N
```

## P5. 乗務の点検

```mermaid
flowchart LR
  A[始業・終業・運転の記録] --> B[始業から24時間の拘束を集計]
  A --> C[次の始業までの休息]
  A --> D[連続運転]
  B --> E{基準を超えたか}
  C --> E
  D --> E
  E -- はい --> F[運行管理者へ。翌日の配車を見直す]
  E -- いいえ --> G[記録のみ]
```
