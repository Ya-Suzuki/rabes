# Auction House — Rabes + Rails のサンプル

ネットオークションを題材にした、Rabes（Ractor + アクター + イベントソーシング）の Rails サンプルです。

オークションを選んだのは、イベントソーシングとアクターの両方が活きるからです。

- **1つの出品に入札が集中する**: 「最高額を読んで、それより高ければ受け付ける」をロックなしで正しく処理する必要がある。1出品 = 1アクターにすると、入札はそのアクターのメールボックスに並んで1件ずつ判断される
- **履歴そのものに価値がある**: 誰がいつ幾らで入札したかは、現在の価格だけを持つ設計では失われる。イベントソーシングならすべて残り、任意の時点の状態も再現できる
- **見せ方の違う読みモデルが複数ある**: 出品一覧、入札者ランキングを、同じイベントからそれぞれ作る

## 動かし方

Ruby 4.1（4.0 でも動きます）と PostgreSQL が必要です（リポジトリ直下の `compose.yaml` で起動できます）。

```bash
docker compose up -d          # リポジトリ直下で
cd examples/auction_house
bundle install
bin/rails db:setup            # DB作成 + マイグレーション + サンプルデータ
bin/rails server
```

http://localhost:3000 を開き、右上の「あなた」で名前を切り替えながら出品・入札できます。

## 見どころ

### 1. 1出品 = 1アクター（`app/aggregates/auction.rb`）

コマンド（出品・入札・終了）を受け取ってルールに照らし、起きたことを `apply` するコマンドハンドラ（`command`）と、イベントで状態を変えるイベントハンドラ（`on`）だけでできています。断るときは `Auction::Refused` を raise します。集約は apply したイベントを溜めるだけで保存しないので、DBもアクターも使わずにテストできます（`test/aggregates/auction_test.rb`）。

コントローラは `Auction.ref(id).call(Auction::PlaceBid[...])` でコマンドを送るだけで、集約のインスタンスには触れません。

即決価格以上の入札は、`BidPlaced` と `Closed` の2つのイベントを1回で書きます。

### 2. 同時入札でも取りこぼさない

```bash
bin/rails auction:bidding_war     # 20人 × 10回、同じ出品に同時に入札
```

```
入札 200件（5039件/秒）
  受理: 33件
  拒否: 166件（最低入札額に届いていません）
  拒否: 1件（あなたが最高額の入札者です）

確認
  受理した入札 = 記録された入札イベント: OK
  入札額は常に前の最高額 + 100円以上: OK
  最後の入札 = 受理した最高額（22900円）: OK
```

各スレッドは今の価格を確かめずに入札します。最低入札額に届いているかどうかはアクターが1件ずつ判断し、届いていなければ拒否して終わりです（事前の確認もやり直しもしません）。受理された入札額は必ず単調に増えます。アプリ側にロックはありません。

### 3. イベント履歴とタイムトラベル（出品の詳細画面）

右側にその出品のイベントがすべて並びます。行をクリックすると、その時点の状態を表示します。現在の状態も過去の状態もどこにも保存しておらず、イベントストアのイベントを集約に再生して作っています（`Auction.history`）。

### 4. 読みモデル（`app/projections/`）

一覧とランキングは、書き込みとは別のテーブル（`auction_listings` / `bids`）から表示しています。イベントを購読して更新します（`config/initializers/rabes.rb`）。

`Projections.apply` は、ストリームごとに反映済みのversionを `stream_checkpoints` に持ち、読みモデルと同じトランザクションで更新します。そのため次の性質があります。

- 同じイベントが2回届いても、2回は反映しない
- 途中のイベントが届かなかったら（発行前にプロセスが落ちた等）、次のイベントが届いた時点でイベントストアから読んで埋める
- 複数のプロセスが同じ出品のイベントを発行しても、行ロックで順に反映される

### 5. 読みモデルは捨てて作り直せる

```bash
bin/rails projections:rebuild
```

読みモデルをすべて消し、イベントストアの全イベントから作り直します。集計方法を変えたときや、新しい読みモデルを足したときも、これで過去の分が埋まります。

### 6. 書き込み側と読み込み側のずれ

詳細画面の現在の状態は、アクターに直接聞いた最新のものです。一覧は読みモデルなので、わずかに遅れて反映されます。詳細画面の下に、読みモデルがどのversionまで反映済みかを表示しています。

## 複数のプロセスで動かす

```bash
export RABES_CLUSTER_SECRET=dev
PORT=3000 WEB_CONCURRENCY=2 PIDFILE=tmp/pids/a.pid bin/rails server
PORT=3001 WEB_CONCURRENCY=2 PIDFILE=tmp/pids/b.pid bin/rails server   # 別のターミナルで
```

どちらのポートから入札しても、その出品を担当する1つのプロセスに届きます。片方を Ctrl-C で止めても、入札は失敗しません。`bin/rails auction:bidding_war` は、同じ `RABES_CLUSTER_SECRET` を付ければ、動いているサーバーに入札を送ります。

`ruby test/cluster_check.rb` は、これを自動で確かめます。

AWS で2台に分けて試すときは [infra/](infra/README.md) を使います（CDK、ECS Fargate + RDS）。

## テスト

```bash
bin/rails test
```

| ファイル | 内容 |
|---|---|
| `test/aggregates/auction_test.rb` | 過去のイベント + コマンド → 新しいイベント、の形で書いたルールのテスト |
| `test/aggregates/concurrent_bidding_test.rb` | 同時入札で取りこぼしがないこと |
| `test/projections/projections_test.rb` | 読みモデルの反映、重複・欠落への強さ、作り直し |
| `test/integration/auction_flow_test.rb` | 画面からの出品・入札・終了、タイムトラベル表示 |

## Rails で使うときの注意（このサンプルで分かったこと）

- 集約のハンドラはシャードRactorの中で動くので、ActiveRecord やグローバルな状態には触れない。使えるのはコマンド・イベントと集約自身の状態だけ
- イベントは Rabes が自分のコネクションで書くので、Active Record のクエリキャッシュは書き込みに気づかない。書いた直後にイベントを読む画面では `uncached` で読む（`StoredEvent.stream`）
- イベントの購読ハンドラは Rabes のスレッドで動く。rabes-rails が Rails の executor で包んで呼ぶ
- リクエストやテストの中で読みモデルの反映を待つときは、クエリキャッシュに注意する（同じSQLの結果がキャッシュされ、いつまでも変わらないように見える）。`Projections.caught_up?` は `uncached` で数えている
