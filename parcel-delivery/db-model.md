# DBモデル — 宅配

[sql/schema.sql](./sql/schema.sql) と [sql/scenario.sql](./sql/scenario.sql) は PostgreSQL 16.16 で実行して確認した。

```bash
createdb parcel
psql -v ON_ERROR_STOP=1 -d parcel -f sql/schema.sql
psql -v ON_ERROR_STOP=1 -d parcel -f sql/scenario.sql
```

## 1. ER図

```mermaid
erDiagram
  TERMS_VERSION ||--o{ PARCEL : "契約日の約款"
  PARCEL ||--o{ DELIVERY_INSTRUCTION : "受取方法"
  PARCEL ||--o{ SCAN_EVENT : "読み取り"
  PARCEL ||--o| PARCEL_STATUS : "現在の状態"
  PARCEL ||--o| DAMAGE_CLAIM : "補償"
  SCAN_EVENT ||--o{ DELIVERY_NOTICE : "配達の通知"
  DEVICE ||--o{ SCAN_EVENT : "端末"
  DEPOT ||--o{ SCAN_EVENT : "拠点"
  DRIVER ||--o{ SCAN_EVENT : "運転者"
  DRIVER ||--o{ DUTY : "拘束時間"
  DRIVER ||--o{ DRIVING : "運転"
  TERMS_VERSION {
    int terms_id PK
    daterange valid
    boolean unattended_ok
    numeric max_compensation
    int notice_days
  }
  PARCEL {
    bigint parcel_id PK
    text tracking_no UK
    date contracted_on
    int terms_id FK
  }
  DELIVERY_INSTRUCTION {
    bigint instruction_id PK
    bigint parcel_id FK
    text method
    text given_by
    boolean receiver_agreed
    text place
    timestamptz given_at
  }
  SCAN_EVENT {
    int device_id PK, FK
    bigint device_seq PK
    bigint parcel_id FK
    text kind
    text method
    timestamptz occurred_at
    timestamptz received_at
    text place
    interval clock_offset
  }
  DEVICE {
    int device_id PK
    text name
    interval clock_offset
  }
  DELIVERY_NOTICE {
    bigint notice_id PK
    int device_id FK
    bigint device_seq FK
    text channel
    timestamptz sent_at
    boolean succeeded
  }
  PARCEL_STATUS {
    bigint parcel_id PK, FK
    text kind
    timestamptz occurred_at
    int device_id
    bigint device_seq
  }
  DAMAGE_CLAIM {
    bigint claim_id PK
    bigint parcel_id FK
    text kind
    numeric damage
    numeric payable
    text reason
  }
  DUTY {
    bigint duty_id PK
    int driver_id FK
    tstzrange span
  }
  DRIVING {
    int driver_id FK
    tstzrange span
  }
```

## 2. 設計判断

### ① 届いた順に左右されない更新

```sql
ON CONFLICT (parcel_id) DO UPDATE SET ...
WHERE (excluded.occurred_at, excluded.device_id, excluded.device_seq) > (s.occurred_at, s.device_id, s.device_seq)
```

時刻だけで比べると、同じ秒に2台の端末が読み取ったとき、届いた順で結果が変わる。端末番号と連番まで比べれば、必ず一つに決まる。
どんな順番で届いても、最後は同じ状態になる。

### ② 再送は端末の連番で見分ける

「荷物・種類・時刻が同じなら重複」とすると、本当に2回読み取ったものまで消える。連番は端末が振るので、再送だけを見分けられる。
同じ連番で内容が違えば、黙って捨てずに止める。端末を初期化して連番が1に戻ると、以後の読み取りがすべて「再送」として消えるためである。

### ③ 荷物の順に並べて記録する

2台の端末が同じ荷物を違う順で送ると、互いの更新を待ってデッドロックになる。`receive_scans()` は荷物の順に並べてから記録する。

16台が、200個の荷物の中から無作為な20件ずつを8秒間送り続けた。

| | 処理できた件数 | デッドロック |
|---|---|---|
| 荷物の順に並べる(採用) | 9,034(1,129件/秒) | 0 |
| 端末が読み取った順のまま | 5 | 13(18件中) |

荷物を200個に絞って衝突を増やした試験である。どちらの場合も、状態の食い違いは0件だった。

`ORDER BY` を消しただけの版では、デッドロックは起きなかった。実行計画が荷物の表を端から読み、偶然に順序がそろったためである。
統計やデータ量で計画が変われば崩れるので、**順序は必ず `ORDER BY` で書く**。

再現: `schema.sql` を流した使い捨てのDBで [verify/deadlock.py](./verify/deadlock.py) を実行する。

### ④ 現在の状態を写しで持つか

20万個・98万件の読み取りで比べた。

| | 写し(`parcel_status`) | 毎回 `scan_event` から求める |
|---|---|---|
| 1個の状態 | 0.03 ms | 0.04 ms |
| 持ち出し中の荷物を全体で数える | **20 ms** | 1,070 ms |
| 取り込み 98万件 | 39.6 秒 | 27.2 秒 |
| 容量 | 45 MB 増える | — |

**1個の追跡だけなら、写しは要らない。** 索引で最後の1件を取れば同じ速さである。
写しが効くのは「今どこに何個あるか」という全体の集計で、代わりに取り込みが約1.5倍かかる。営業所の画面で常に使うと想定して採用した。

写しの更新のうち、索引を書き換えずに済んだもの(HOT)は34%だった。届く順が無作為で、同じブロックの空きが足りなくなったためである。
`fillfactor` を 80 より下げれば増えるが、容量と引き換えになる。

再現: `schema.sql` を流した空のDBで [sql/bench_status.sql](./sql/bench_status.sql) を実行する。

### ⑤ 約款は契約日で固定する

`parcel.terms_id` は、契約日からトリガーで決める。配達日で約款を引くと、2027年3月31日に契約して4月3日に置き配した荷物に、新しい約款を適用してしまう。

### ⑥ 1日の拘束時間は、暦の日で区切らない

始業から24時間の範囲と、同じ人のすべての乗務の重なりを合計する。
8:00〜21:00 に働いて翌日 5:00 に始業すると、前の1日は 13時間 + 3時間 = 16時間になる。暦の日ごとの集計では13時間となり、違反を見落とす。

### ⑦ 置いた場所は引渡しの条件、通知は条件にしない

2027年4月からの約款11条2項は、荷受人が**指定した場所**に置く方法を引渡しと認め、あわせて配達した旨の**通知**を求める。

- 場所は `scan_event.place` に記録し、指定と違えば引渡しとしない。記録がない場合も、指定どおりと言えないので引渡しとしない
- 通知は事業者の義務だが、引渡しの条件とは書かれていない。通知の失敗で補償の判定が変わらないよう分け、漏れを `notice_missing` で拾う
- 通知は荷物ではなく、配達完了の読み取りに結び付ける。取り消して配達し直せば、もう一度通知が要る

条文の読み方はこの設計の解釈である。場所は文字列の一致で比べるので、端末では指定の場所をそのまま選ばせ、違う場所のときだけ入力させる。

### ⑧ 端末の時計の差を、通信のたびに測って補正する

時計が20分遅れた端末では、10:10 の配達完了が 9:50 と記録される。別の端末の 10:00 の持ち出しより前になり、状態が「持ち出し中」のまま進まなかった。

- 端末は、送信した瞬間の自分の時計(`p_sent_at`)も送る。届いた時刻との差を、読み取った時刻に足す
- 差が前回から1分以上変わったときだけ改める。通信の遅れのぶれで毎回変えると、同じ端末の読み取りの前後が入れ替わる
- 使った差を `scan_event.clock_offset` に残す。端末の元の時刻は `occurred_at - clock_offset` で戻せる。再送は元の時刻で比べるので、間に補正値が変わっても同じ読み取りと分かる

## 3. 動作確認の結果

`scenario.sql` は期待と違えば例外で止まる。全項目が期待どおりだった。

| 確認したこと | 結果 |
|---|---|
| 配達完了の後に、持ち出しの記録が届く | 記録は残り、状態は完了のまま |
| 20分遅れた端末の配達完了(実際は持ち出しの10分後) | 10:10 に補正し、状態は完了になる。8分後の再送は0件 |
| 同じ読み取りの再送 | 新しい記録は0件 |
| 指定どおりの置き配の後に紛失 | 4/1 契約は補償なし、3/31 契約は補償あり |
| 指定のない置き配の後に紛失 | 4/1 契約でも補償あり |
| 指定と違う場所に置いた、場所の記録がない | どちらも引渡しと認めない |
| 通知が成功、失敗だけ | 失敗だけの1件を漏れとして抽出 |
| 40万円のき損を13日後に通知 / 1万円のき損を15日後に通知 | 30万円 / 0円 |
| 中断9分・20分・10分を挟む運転 | 9分は中断に数えず、4時間31分の連続運転と判定 |
| 月をまたぐ10時間の乗務 | 4時間と6時間に分かれる |
| 内容の違う同じ連番、未登録の番号、合意のない置き配指定、場所のない置き配指定、同じ配達への二重の通知、乗務の重なり、読み取りの削除 | すべて拒否 |

98万件を無作為な順で取り込んだ後の、写しと記録の食い違いは0件だった。

## 4. 残っている課題

- 圏外の間に端末の時計が合わせ直されると、その前の読み取りも新しい差で補正してしまう。端末の起動からの経過時間も送れば見分けられる
- 送信の時刻を送らない古い端末は補正できない(`p_sent_at` を省くと補正しない)
- 14時間超の回数(目安は週2回まで)・年3,300時間と、特例の判定
- 通知の送信そのもの。ここでは送った結果だけを記録する
- `scan_event` は増え続けるので、`received_at` で月ごとに分割する。その場合、主キーに分割の列が要り、連番による重複の判定を別の表に分ける必要がある
