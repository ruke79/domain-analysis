# クラス図 — プレイヤー/サービスドメイン

```mermaid
classDiagram
    class Player {
      +username
      +region
      +createdAt
      +status
    }
    class Title {
      +titleName
      +platform
      +releaseDate
    }
    class StoreItem {
      +itemType
      +price
      +currency
    }
    class Transaction {
      +amount
      +currency
      +paymentMethod
      +status
    }
    class Entitlement {
      +acquiredAt
      +acquisitionType
      +revokedAt
    }
    class Subscription {
      +startDate
      +endDate
      +autoRenew
      +status
    }
    class Trophy {
      +trophyName
      +rarity
    }
    class PlayerTrophy {
      +earnedAt
    }
    class SaveData {
      +saveSlot
      +storageKey
      +updatedAt
    }
    class Friendship {
      +status
      +since
    }
    class GameSession {
      +serverRegion
      +startedAt
      +endedAt
    }
    class Report {
      +reason
      +status
      +reviewedAt
    }

    Title "0..1" --> "1" StoreItem : 販売商品化
    Player "1" --> "*" Transaction : 決済する
    Transaction "0..1" --> "*" Entitlement : 所有権生成
    Player "1" --> "*" Entitlement : 保有する
    Player "1" --> "*" Subscription : 購読する
    Title "1" --> "*" Trophy : 定義する
    Player "1" --> "*" PlayerTrophy : 獲得履歴
    Trophy "1" --> "*" PlayerTrophy : 獲得される
    Player "1" --> "*" SaveData : 保存する
    Title "1" --> "*" SaveData : 対象タイトル
    Player "0..1" --> "*" Friendship : フレンド関係(self M-N)
    Title "1" --> "*" GameSession : セッション生成
    Player "1" --> "*" Report : 通報者
    Player "1" --> "*" Report : 被通報者
```

## 設計ポイント

### ① EntitlementをTransactionから直接派生させるか、独立テーブルにするか
決済なしに生じる所有権(サブスク・無料配布)があるため、`Entitlement.transaction_id`をnullable FKにし、
`acquisition_type`(purchase/subscription/giveaway)で区別する。

### ② Friendshipをself M-Nで — 双方向か単方向か
`Friendship(requester_id, addressee_id, status)`のように方向を持つ一つの行として置き、statusを
`pending`/`accepted`/`blocked`で管理する。

### ③ 通報処理者をPlayerではなく社内Employeeに連結
`Report.reviewed_by`は社内モデルの`Employee`を参照する — これが二つのドメインが交わる箇所。

### ④ GameSessionの規模 — パーティショニングが必要になる箇所
秒単位で積み上がるログ的データなので、日付基準のパーティションが必要になる。

## DBテーブルマッピング(実装案)

| クラス | テーブル | 主な制約 |
|---|---|---|
| Player / Title / StoreItem | `players`, `titles`, `store_items` | `titles.project_id`が社内OLTPの`projects`を参照 |
| Transaction / Entitlement / Subscription | `transactions`, `entitlements`, `subscriptions` | `entitlements.transaction_id`はnullable |
| Trophy / PlayerTrophy / SaveData | `trophies`, `player_trophies`, `save_data` | |
| Friendship | `friendships` | `(requester_id, addressee_id)`で方向を保持 |
| GameSession | `game_sessions` | 日付パーティション推奨 |
| Report | `reports` | `reviewed_by`が社内OLTPの`employees`を参照 |
