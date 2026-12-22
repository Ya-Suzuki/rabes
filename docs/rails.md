---
title: Rails で使う
nav_order: 4
---

# Rails で使う
{: .no_toc }

1. TOC
{:toc}

## セットアップ

```ruby
# Gemfile
gem "rabes"
gem "rabes-rails"
```

```bash
bin/rails generate rabes:install          # マイグレーション（events / snapshots）と config/initializers/rabes.rb
bin/rails db:migrate
bin/rails generate rabes:aggregate Order  # app/aggregates/order.rb
```

接続先は `database.yml` から取ります。既存のアプリにテーブルだけ足すなら `bin/rails rabes:create_schema`（無いテーブルだけ作る）、今の設定は `bin/rails rabes:info` で確認できます。

## 設定

```ruby
# config/initializers/rabes.rb
Rails.application.config.rabes = {
  shard_count: 4,
  snapshot_every: 100,
  database_config_name: :primary, # database.yml のどの設定を使うか
  auto_configure: true            # false にすると Rabes.configure を自分で書く
}

# イベントを読みモデルに反映する
Rabes.subscribe_all { |event, metadata| Projections.apply(event, metadata) }
```

`config.rabes` に書いた `shard_count` / `passivate_after` / `max_actors_per_shard` / `throughput` / `mailbox_capacity` / `snapshot_every` / `rebalance` が Rabes 本体に渡ります。意味は [はじめに](getting-started.html#設定する) の表のとおりです。

## rabes-rails が自動で行うこと

| 項目 | 内容 |
|---|---|
| 設定の反映 | `config/initializers` を読み終えた後（`after_initialize`）に反映する |
| executor | イベントハンドラを Rails の executor で包んで呼ぶ。DB 接続の返却と、コードの再読み込みとの排他を Rails に任せる |
| コードの再読み込み | 開発環境で再読み込みする前に ActorSystem を止める。次のコマンドで作り直され、アクターはイベントから戻る |

再読み込みへの対応が無いと、シャードに残った古いクラスのアクターに新しいクラスのコマンドが届き、再読み込み後の最初のコマンドが必ず失敗します。

## 本番での構成

- シャード Ractor はプロセスごとに持ちます。Puma のクラスタモードでは、各ワーカーが独立した ActorSystem になります（最初のコマンドで起動するので、fork の後に作られます）
- [1つの集約は1つのプロセスで扱ってください](concepts/persistence.html#1つの集約は1つのプロセスで扱う)。Puma を1プロセスで動かす（`WEB_CONCURRENCY` を2以上にしない）か、[複数のプロセスで動かす](#複数のプロセスで動かす) 設定をします
- 1プロセスで動かすときは、ジョブや rake タスク、コンソールから、動いているアプリと同じ集約にコマンドを送らないようにします
- PostgreSQL のコネクション数は、プロセスあたり `shard_count + 1` 本です（クラスタに参加するプロセスは `shard_count + 2` 本、送るだけのプロセスは1〜2本）。ActiveRecord のコネクションプールとは別に数えてください

## 複数のプロセスで動かす

Puma のワーカーを増やす、サーバーを増やすときの設定です（0.3.0 から）。どの集約も、どれか1つのプロセスだけが扱うようになります。仕組みは [複数のプロセスで動かす](concepts/cluster.html) を参照してください。

```bash
bin/rails generate rabes:cluster   # マイグレーションと、config/puma.rb の plugin :rabes
bin/rails db:migrate
```

```ruby
# config/initializers/rabes.rb
Rails.application.config.rabes = {
  cluster: {
    secret: Rails.application.credentials.rabes_secret, # 全プロセスで同じ値
    port: 7400..7409                                    # 待ち受けるポート。空いているものを使う
  }
}
```

| プロセス | 役割 |
|---|---|
| Puma（`plugin :rabes` を書いたもの） | 起動後に参加して集約を受け持ち、止まるときに譲る。クラスタモードではワーカーごとに参加する |
| ジョブ、rake タスク、コンソール | 担当にはならず、コマンドを送るだけ |

Rails の起動は待たせません。DB につながらなくても起動し、つながったときに参加します。

Puma が動いていないときに rake などからコマンドを送ると、担当が居ないので `NotOwner` になります。`db/seeds.rb` のように単独で動かすものは、その間だけ自分が担当になります。

```ruby
Rabes.join_cluster do
  Auction.ref(id).call(Auction::Open[...])
end
```

### 設定

| `cluster` の項目 | 既定 | 内容 |
|---|---|---|
| `secret` | （必須） | プロセス同士が確かめ合う鍵 |
| `port` | 空いている番号 | 番号か範囲。同じサーバーで動く Puma のプロセス数より広くする。デプロイで新旧が重なるなら、その倍 |
| `host` | プライベート IP | 他のプロセスに知らせるアドレス |
| `bind_host` / `bind_port` | `host` / `port` と同じ | 待ち受けるアドレスが、知らせるアドレスと違うとき |
| `wait` | 5 | 担当が替わる途中のコマンドを待つ秒数 |

- **ファイアウォール**: AWS ならセキュリティグループで、同じグループの中だけにこのポートを許可します
- **Docker のポート変換**: コンテナの外から見える `host` と `port` を書き、`bind_host: "0.0.0.0"` と、コンテナの中の番号を `bind_port` に書きます。ECS の `awsvpc` モードのように、コンテナが自分の IP を持つなら不要です
- **開発環境・テスト**: `cluster` を書かなければ無効です。本番だけで有効にするなら `cluster: Rails.env.production? && { ... }` のように書きます
- **Puma の `fork_worker`** には対応していません

## 気をつけること

{: .warning }
集約のハンドラはシャード Ractor の中で動きます。ActiveRecord やグローバルな状態には触れず、コマンド・イベントと集約自身の状態だけを使ってください。

- **集約は `app/aggregates/` に置く**: コマンドとイベントはクラスの中で `Data.define` する
- **読みモデルの反映を待つときはクエリキャッシュに注意する**: リクエストやテストの中では、同じ SQL の結果がキャッシュされ、いつまでも変わらないように見えます。`ActiveRecord::Base.uncached { ... }` の中で確かめてください
- **テストではトランザクションで巻き戻らない**: イベントは Rabes が自分のコネクションで書くので、Rails のトランザクショナルテストでは消えません。サンプルアプリの `test/test_helper.rb` のように、テストごとにテーブルを空にします

実際に動く例は [サンプルアプリ](sample-app.html) を参照してください。
