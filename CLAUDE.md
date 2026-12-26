# CLAUDE.md

Claude Code (claude.ai/code) 向けのプロジェクトガイダンス。

## プロジェクト概要

**Rabes**（レイブズ。**R**uby **A**ctor-**B**ased **E**vent **S**ourcing） - Ruby 4.0のRactorを使ったアクターベースのイベントソーシングライブラリ。

## パッケージ構成

```
rabes/
├── rabes-core/               # コアライブラリ (gem "rabes")
├── rabes-rails/              # Rails統合 (gem "rabes-rails")
├── examples/auction_house/   # Railsのサンプルアプリ（オークション）。上の2つをpathで参照する
└── docs/                     # ドキュメントサイト（GitHub Pages、Jekyll + Just the Docs）。日本語はルート、英語は docs/en/ の同じパス。編集の注意は docs/README.md
```

## コマンド

```bash
# rabes-core開発
cd rabes-core
bundle install
bundle exec rspec

# PostgreSQLを使ったテスト（接続できない場合、postgres_specはスキップされる）
docker compose up -d
bundle exec rspec spec/rabes/event_store/postgres_spec.rb
ruby examples/postgres_demo.rb
bundle exec ruby spec/cluster/chaos.rb   # クラスタの試験（プロセスを落とす・止める。約20秒）
```

```bash
# rabes-rails開発（最小のRailsアプリを起動してRailtieとジェネレータを検証する）
cd rabes-rails
bundle install
bundle exec rspec
```

```bash
# サンプルアプリ（PostgreSQLが必要）
cd examples/auction_house
bundle install
bin/rails db:setup
bin/rails test
bin/rails server
```

## アーキテクチャ

**アクター ≠ Ractor**。Ractorはシャード数（≒コア数）だけ作り、アクターはシャードRactor内のHashエントリ（集約のインスタンス + version）として同居する（Akkaのディスパッチャ方式）。アクター数を増やしてもRactorは増えない。アクターの置き場所は `crc32(stream_id)` で決まるホームが基本で、負荷が偏ると空いているシャードへ移される。

### コアコンポーネント (rabes-core/lib/rabes/)

| ファイル | 役割 |
|---------|------|
| `aggregate.rb` | 集約の定義（`initialize` / `command` / `on` / `apply`）。状態はインスタンス変数。apply したイベントは未保存として溜めるだけで、保存しない |
| `ref.rb` | 集約への参照（`Aggregate.ref(id)`）。クラスとIDだけを持ち、`call` / `tell` でコマンドを送るだけ。Ractorは持たない |
| `actor_system.rb` | シャードRactorの起動、ルーティング（ホーム + 移動済みアクターの表）、返信待ちの管理、アクター間メッセージの配送、リバランス |
| `shard.rb` | シャードRactor本体。集約のリポジトリも兼ねる。アクターごとのメールボックスとスケジューリング、集約の復元・コマンド処理・保存・Passivation（アイドル/LRU）・アクター単位のクラッシュ処理 |
| `supervisor.rb` | Ractor#monitorでシャードRactorの異常終了を検知して再起動 |
| `cluster.rb` / `cluster/` | 複数プロセスでの分担。`Membership` が専用Ractorで期限を延ばし、`Postgres` が担当の表を持つ。`Router` / `Client` / `Server` が担当のノードへ転送する |
| `event_store/base.rb` | EventStore共通API、`Serialization` |
| `event_store/memory.rb` | テスト用のインメモリEventStore |
| `event_store/postgres.rb` | 本番用PostgreSQL EventStore（Journalごとに1コネクション） |
| `event_bus.rb` | イベントハンドラの登録と呼び出し |
| `event_publisher.rb` | Ractor→MainThreadへのイベント橋渡し（Port経由） |

### メッセージフロー

```
BankAccount.ref(id).call(Deposit[100])    # Ref（Main Ractor）
    ↓ ActorSystem#ask → [:command, actor_class, id, stream_id, cmd, reply_port]
Shard (Ractor)                            # stream_idごとに固定のシャード
    ↓ dispatch: 宛先アクターのメールボックスに入れる
    ↓ メッセージを持つアクターを順番に throughput 件ずつ処理
    ↓ activate: メモリに無ければ スナップショット + それ以降のイベントから集約を作る
    ↓ aggregate.handle(cmd) → command ハンドラが apply（on ハンドラで状態が変わり、未保存として溜まる）
    ↓ take_pending_events → journal.append(stream_id, expected_version, events)   # 楽観ロック
    ↓ 返信 [:ok, version]（拒否なら [:rejected, error]）
    ↓ [:publish, event, metadata]
EventPublisher (Port → Thread)
    ↓
EventBus (Main Thread) → subscribers
```

### メールボックスとスケジューリング

- メールボックスはアクターごと。`@mailboxes`（stream_id => 未処理メッセージ）は空になったら消すので、Hashの挿入順がそのままランキューになる
- シャードは先頭のアクターを `throughput` 件（デフォルト5）処理し、残りがあれば列の最後に回す。1つのアクターにコマンドが溜まっても他のアクターを待たせ続けない
- `Ractor.receive` にはノンブロッキング版が無いので、自分宛てに目印（`DRAINED`）を送り、それを受け取るまで読むことで「今届いている分」だけを振り分ける
- `mailbox_capacity`（デフォルトnil=無制限）を超えたメッセージは受け付けない。同期呼び出しは `MailboxFull`、非同期は警告を出して破棄
- `[:command]` / `[:peek]` / `[:passivate]` はメールボックス経由（アクターごとに到着順）。`[:tick]` / `[:stats]` / `[:stop]` はシャード宛てで即時処理

### 集約（Aggregate）と参照（Ref）

- 集約の定義（`Rabes::Aggregate`）と参照（`Rabes::Ref`）は別物（Akka の `Behavior` と `EntityRef` の関係）。集約のインスタンスはシャードRactorの中にだけあり、外には出ない
- 状態はインスタンス変数。変わるのは `initialize` とイベントハンドラ（`on`）の中だけ。コマンドハンドラ（`command`）は判断して `apply` するだけ
- `command` / `on` のブロックは `define_method` でメソッドにする。シャードRactorから呼べるよう `Ractor.make_shareable` してから渡す（外側のローカル変数を使うブロックは定義時に ArgumentError）。ハンドラの表（クラスの `@command_handlers` / `@event_handlers`）も shareable なHashにする（非メインRactorはクラスのインスタンス変数から shareable な値しか読めない）
- `apply` は on ハンドラを呼んで状態を変え、`@__rabes_pending__` に溜める。シャードは `take_pending_events` で取り出して保存する。保存の前に状態が変わっているので、競合・拒否（apply 後）・クラッシュのときは集約を捨てて作り直す
- 拒否は `Rabes::Rejected` のサブクラスを raise する。シャードは例外オブジェクトを返信ポートで送り（コピーされる）、`ActorSystem#ask` がそのまま raise する。送れない例外は `[:rejected_as, class, message]` で送る
- `Ref#call` の戻り値は保存後のバージョン。データは返さない（CQS）。外から状態を読む口は無い。`ActorSystem#peek` はテスト・デバッグ用で、集約のコピーを返す
- 集約は `Aggregate.build(id)` で作る（allocate → @id を入れる → initialize）。`replay(events)` / `handle` / `pending_events` で、シャード無しにテストできる

### アクター間メッセージング

- コマンドハンドラの中で `OtherAggregate.ref(id).tell(cmd)` で送れる
- シャードRactor内では、Ref の送信先は `Ractor.current[:rabes_context]`（そのシャードの `Shard::Outbox`）になる
- Outboxに溜めたメッセージは、イベントの永続化が成功した後に router port → メインRactorのrouterスレッド → 宛先シャードの順で配送される。競合でやり直した回・拒否した回・クラッシュした回の分は送られない
- 配送は at-most-once（永続化の直後にプロセスが落ちると失われる）。確実に届けたい連携はイベントを購読する側（EventBus）で行う
- コマンドハンドラの中から `Ref#call` は使えない（シャードが止まるため例外になる）。イベントハンドラ・`initialize` からは送れない

### リバランス（アクターの移動）

- 調整用の設定は無い（`rebalance: false` で無効にできるだけ）。各シャードが実測する `service_time`（メッセージ1件の処理時間）と `activation_time`（アクター1つの復元時間）の移動平均から自動で決める
- 溜まり具合は件数ではなく「捌き切るまでの見込み時間」（未処理数 × `service_time`）で比べる
- 移す条件（`ActorSystem#rebalance`）:
  1. 最大と最小の差（gap）が移動コスト（`HANDOFF_OVERHEAD` + `activation_time`）より大きい
  2. 移動先は、移動が済む頃には手が空いている（ワークスティーリングと同じ。全シャードが忙しいときに移すと、手間のぶん全体が遅くなる）
  3. そのアクターの分（time）を移しても `gap - time > cost`、つまり今のシャードで待つより早く終わる。1つのアクターに集中している場合は gap ≒ time なので動かない
- 調べる間隔は `REBALANCE_INTERVAL`（10ms〜0.5s）の範囲で、偏りがある間は最短、無ければ倍々で延ばす
- 移動済みアクターは `@routes`（stream_id => シャード番号）で管理。`MAX_ROUTES` を超えたら古いものからホームに戻す
- `migrate` の手順（順序を保つための引き継ぎ）:
  1. 移動先に `[:expect]` → 引き継ぎが届くまで、そのアクター宛てを保留（`@parked`）
  2. ルートを切り替える（以降のメッセージは移動先で保留される）
  3. 移動元に `[:release]` → 状態を捨て、未処理メッセージを移動先に `[:adopt]` で渡す
  4. 移動先は「引き継いだ分 → 保留分」の順でメールボックスに入れ、メインに `[:adopted]` を通知（返信待ちの付け替え）
- 「送り先を調べて送る」と「ルートの切り替え」は同じロック（`ActorSystem#@lock`）の中で行う。これが崩れると順序が入れ替わる
- 移動中にシャードが落ちた場合: 移動元が落ちたらメインが移動先の保留を解く。移動先が落ちたら移動元が待っている呼び出しを `ShardUnavailable` で起こす
- 状態そのものは運ばない。移動先がイベントから復元する（万一2つのシャードが同じアクターを処理しても、楽観ロックが整合性を守る）

### クラスタ

- 設計は `design/cluster-sharding.md`。`Rabes.configure { |c| c.cluster = { secret: "..." } }` で有効になる。`Rabes.join_cluster` を呼んだプロセスだけが担当になり（`ActorSystem`）、他は送るだけ（`Cluster::RemoteSystem`。シャードを持たない）
- 拒否・イベントなしの返事は、シャードが期限（`Lease#deadline`）を見てから返す。ストアには確かめに行かない（遅くなるため）
- 保存は、締め出し（`evict`）で古い担当の接続ごと止める。保存ごとの確認はしない。楽観ロックはその下で必ず働く
- 転送で送り直してよいのは、処理されていないと分かっているとき（`NotOwner`、つながらない）だけ。送った後に切れたら `ShardUnavailable`
- スロットを譲る手順は `Membership` のコメントを参照。[:hold] → [:held] → [:lease] → [:ack] → 表の書き換え → [:owners] の順が崩れると、`tell` の順序が入れ替わる
- ロックの順番は `ActorSystem#@lock` → `Router#@lock`。逆に取るとデッドロックする
- ノード間の値の変換は `Cluster::Codec`。Marshal は使わない
- コーディネータ（誰が担当か）は差し替えられる形を保つ。`Membership` と `Shard` に PostgreSQL のことを書かない
- 変更したら `ruby spec/cluster/chaos.rb`（実プロセスを落とす・止める試験）と `ruby spec/cluster/chaos.rb deploy`（停止と起動だけ。失敗0件のはず）も通す

### EventStoreとJournal

- EventStoreは `connector`（shareable）を公開し、各シャードRactorが `connector.connect` で自分専用のJournalを持つ
- `journal.append(stream_id, expected_version, events)` はバージョンが食い違うと `ConcurrencyError`
- version = ストリーム内のイベント数。PostgreSQLでは `UNIQUE(stream_id, position)` が競合を検出する
- 競合時、シャードはキャッシュした状態を捨て、読み直してコマンドを判定し直す
- 前提: 1つの集約は1つのプロセスだけで扱う。複数のプロセスで動かすときは、クラスタが置き場所を1つにする。楽観ロックは必須（デプロイ中など一時的に2か所にできたとき、イベントを守るのはこれだけ）だが、防げるのは食い違ったイベントの保存だけ。拒否は保存しないので競合に気づけず、クラスタ無しで複数プロセスから触ると古い状態のまま拒否することがある。拒否のたびにストアを確かめる案は、拒否が多いと2.6倍ほど遅くなるため採らない

### スナップショット

- `snapshot_every`（デフォルト100）イベントごとに、シャードが `journal.save_snapshot(stream_id, schema, version, state)` で状態を保存する。state は集約のインスタンス変数のHash（`{ :@balance => 100 }`、フレームワーク用の @id / pending は除く）。ストリームごとに最新の1つだけ持つ
- 復元は `journal.recover(stream_id, schema)` の1回で「スナップショット + 以降のイベント」を受け取り、`Aggregate.restore`（initialize の後にインスタンス変数を上書き）してから以降のイベントだけ再生する
- クラスごとの指定: `snapshot_every 500` / `snapshot_every nil`（無効）。`snapshot_schema 2` で番号を上げると、古い番号のスナップショットは無視される（状態の形やイベントハンドラの意味を変えたときに上げる）
- スナップショットは消しても壊れても困らないキャッシュ。保存の失敗は警告だけ、読めないものは無いものとして扱う
- PostgreSQLでは `rabes_snapshots` テーブルに Marshal で保存する（JSONだとキーの型やDataが戻らないため）

### 障害処理（2層）

| 層 | きっかけ | 動作 |
|----|---------|------|
| アクター | ハンドラが StandardError / ScriptError（`Rejected` 以外） | そのアクターの状態だけ破棄し、呼び出し側に `ActorCrashed`。次のコマンドでイベントから復元 |
| シャード | それ以外の例外でRactorが異常終了 | Supervisorが再起動。待っていた呼び出しは `ShardUnavailable`。載っていたアクターは順次復元 |

### Ractor通信パターン

```ruby
# Ractor::Port を使った同期通信
reply_port = Ractor::Port.new
ractor.send([:command, actor_class, id, stream_id, cmd, reply_port])
result = reply_port.receive  # ブロック

# Portなしの非同期通信
ractor.send([:command, actor_class, id, stream_id, cmd, nil])
```

### rabes-rails

- `config.rabes`（`config/initializers/rabes.rb`）の内容を `Rabes::Rails.apply` が `Rabes.configure` に渡す。渡す項目は `Rabes::Rails::SETTINGS`。本体に設定項目を足したらここにも足す
- 反映は `after_initialize` で行う（`config/initializers` はRailtieのinitializerより後に読まれるため）
- `plugin :rabes`（`lib/puma/plugin/rabes.rb`）は `ServerProcess` を呼ぶ。アプリの読み込みとサーバーの起動はどちらが先でもよく、揃ったら別スレッドで参加する。Puma の単独モードでは停止のフックがシグナルハンドラの中で呼ばれるので、別スレッドで譲る
- 変更したら `examples/auction_house` で `ruby test/cluster_check.rb` も通す（`WORKERS=0` で単独モード）
- ジェネレータは `lib/rabes/rails/generators/` にあり、Railsの探索パス外なので Railtie の `generators` ブロックで読み込む
- イベントハンドラは `Rabes.event_bus.around_publish` で Rails の executor に包んで呼ぶ（DB接続の返却、再読み込みとの排他）
- コードの再読み込み前（`reloader.before_class_unload`）に `Rabes.shutdown` する。シャードが古いクラスのアクターを持ったままだと、再読み込み後の最初のコマンドがパターンマッチに失敗するため

## Ractor制約

- **Shareable Objects のみ通信可能**: 数値、Symbol、frozen String、`Data.define`
- **可変オブジェクト共有不可**: 競合状態を設計レベルで防止
- **Ractor Safe Gems**: `pg` ○、`sqlite3` ×、`mysql2` ×

## コーディングガイドライン

### コマンド・イベント定義

```ruby
# Data.define を使う（Ractor間で共有可能）
Deposit = Data.define(:amount)
MoneyDeposited = Data.define(:amount)

# 使用例
event = MoneyDeposited[100]  # または MoneyDeposited.new(amount: 100)
```

### 集約

```ruby
class BankAccount < Rabes::Aggregate
  class InsufficientFunds < Rabes::Rejected; end

  def initialize
    @balance = 0   # 状態の初期値（引数は取らない。id は使える）
  end

  # コマンド: 判断して apply するだけ。保存しない
  command Withdraw do |cmd|
    raise InsufficientFunds if @balance < cmd.amount   # 拒否
    apply MoneyWithdrawn[cmd.amount]                    # 複数なら apply e1, e2
  end

  # イベント: 状態が変わるのはここだけ
  on(MoneyWithdrawn) { |event| @balance -= event.amount }
end

BankAccount.ref(id).call(Withdraw[100])  # => 保存後のバージョン
```

## テスト

```bash
# 全テスト
bundle exec rspec

# 特定ファイル
bundle exec rspec spec/rabes/aggregate_spec.rb

# 特定行
bundle exec rspec spec/rabes/aggregate_spec.rb:42
```

## 注意点

- コマンド・イベントのハンドラと `initialize` はシャードRactor内で実行される。メインRactorの状態（グローバル変数、非shareableな定数、`Rabes.system`）には触れないこと
- コマンドハンドラの中でブロックすると、同じシャードの他のアクターも待たされる（切り替えはメッセージの合間だけで、処理中のメッセージは中断できない）
- ActorSystemは初回コマンドで起動する（fork後の各プロセスが自分のシャードを持つ）

- Ruby 4.0+ が必要（Ractor::Port API）。4.0 と 4.1 の両方でテストを通す。サンプルアプリは 4.1（`.ruby-version`）
- `Gemfile.lock` の Bundler は 4.1 以上にする（4.0.3 は Ruby 4.1 で動かない）
- PostgreSQL使用時は `pg` gem のみサポート（Ractor safe）
- Actorの状態はイベントから再構築されるため、イベントは不変であること
- イベントハンドラの結果（状態の形）が変わる変更をしたら `snapshot_schema` を上げること（上げないと古い状態のスナップショットから復元される）
