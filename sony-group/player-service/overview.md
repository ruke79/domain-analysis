# G&NS プレイヤー/サービスドメインモデル

組織・人事・財務・決裁(社内OLTP、[../corporate-oltp/overview.md](../corporate-oltp/overview.md))とは別に、
ゲーム&ネットワークサービス(SIE)固有の業務領域 — プレイヤーアカウント、購入、サブスクリプション、トロフィー、
マッチメイキング、ソーシャル、CS通報をモデリングする。

> このモデルは社内OLTPモデルと完全に分離されたスキーマだ。ただし二箇所だけで連結する — 開発中のタイトル
> (社内`Project`)が販売商品(`Title`)になる箇所、そしてCS通報を処理する社員(社内`Employee`)がプレイヤー通報
> (`Report`)を審査する箇所。

## 用語集

| 用語 | 意味 | クラス |
|---|---|---|
| Entitlement | プレイヤーの所有権(購入・サブスク・無料配布いずれでも生成されうる) | `Entitlement` |
| Transaction | 決済試行そのものの記録(所有権とは別) | `Transaction` |
| Friendship | フレンド関係(申請→承認の非対称な状態遷移を持つ) | `Friendship` |
| Report | プレイヤー通報。処理者は社内`Employee`を参照 | `Report` |
