---
title: はじめに
nav_order: 2
---

# はじめに
{: .no_toc }

1. TOC
{:toc}

## 必要環境

| 項目 | 内容 |
|---|---|
| Ruby | 4.0 以上（`Ractor::Port` を使う）。オブジェクトを多く作る処理も並列に伸びる 4.1 がおすすめ |
| データベース | PostgreSQL（`pg` gem）。Ractor から使えないドライバ（`sqlite3`、`mysql2`）には対応しない |
| Rails（rabes-rails） | 7.0 以上。サンプルアプリは 8.1 で確認 |

テストやデモではメモリ上の EventStore を使えるので、PostgreSQL は無くても動きます。

## インストール

```ruby
# Gemfile
gem "rabes"

# Rails で使う場合
gem "rabes-rails"
```

## 集約を定義する

`Rabes::Aggregate` を継承します。集約はコマンドを受け取って判断し、起きたことをイベントとして `apply` するだけで、保存はしません。保存はシャードがリポジトリとして行います。

| 書くもの | 役割 |
|---|---|
| `initialize` | 状態（インスタンス変数）の初期値。引数は取らない。`id` は使える |
| `command(コマンドのクラス) { ... }` | コマンドを受け取って判断し、`apply(event, ...)` する。断るときは `Rabes::Rejected` のサブクラスを raise する |
| `on(イベントのクラス) { ... }` | イベントを状態に当てはめる。状態が変わるのはここだけ |

```ruby
class BankAccount < Rabes::Aggregate
  # Commands
  Deposit = Data.define(:amount)
  Withdraw = Data.define(:amount)

  # Events
  MoneyDeposited = Data.define(:amount)
  MoneyWithdrawn = Data.define(:amount)

  # 拒否
  class InsufficientFunds < Rabes::Rejected; end

  def initialize
    @balance = 0
  end

  command Deposit do |cmd|
    apply MoneyDeposited[cmd.amount]
  end

  command Withdraw do |cmd|
    raise InsufficientFunds, "残高は #{@balance}" if @balance < cmd.amount

    apply MoneyWithdrawn[cmd.amount]
  end

  on(MoneyDeposited) { |event| @balance += event.amount }
  on(MoneyWithdrawn) { |event| @balance -= event.amount }
end
```

{: .important }
コマンドとイベントは `Data.define` で定義します。Ractor の間で受け渡しできる不変のオブジェクトだからです。ハンドラはシャード Ractor の中で実行されるので、コマンド・イベントと集約自身の状態以外（グローバル変数、ActiveRecord など）には触れないでください。ブロックの外側のローカル変数も使えません（定義したときにエラーになります）。定数やメソッドは使えます。

## 設定する

```ruby
Rabes.configure do |c|
  # メモリ（テスト用）
  c.event_store = Rabes::EventStore::Memory.new

  # PostgreSQL（本番用）。テーブルは Rabes::EventStore::Postgres.create_schema で作れる
  # c.event_store = Rabes::EventStore::Postgres.new(host: "localhost", dbname: "myapp", user: "app", password: "...")
end
```

設定できる項目は次のとおりです。どれも省略できます。

| 設定 | 既定値 | 内容 |
|---|---|---|
| `shard_count` | コア数 | シャード Ractor の数。並列度を決める（アクター数とは無関係） |
| `passivate_after` | 300 | この秒数コマンドが来なかったアクターをメモリから解放する |
| `max_actors_per_shard` | 10,000 | 1シャードがメモリに保持するアクター数の上限（超えたら古いものから解放） |
| `throughput` | 5 | 1つのアクターを続けて処理するメッセージ数 |
| `mailbox_capacity` | 無制限 | 1アクターに溜められるメッセージ数 |
| `snapshot_every` | 100 | 何イベントごとにスナップショットを保存するか。`false` で無効 |
| `rebalance` | `true` | 負荷が偏ったらアクターを空いているシャードへ移す（調整は自動） |

## 使う

外からは参照（`Rabes::Ref`）を作り、コマンドを送るだけです。集約のインスタンスには触れません。

```ruby
account = BankAccount.ref("account-123")
account.call(BankAccount::Deposit[1000])  # => 1（保存後のバージョン）
account.call(BankAccount::Withdraw[5000]) # BankAccount::InsufficientFunds が raise される
account.tell(BankAccount::Deposit[10])    # => nil（送るだけ）
```

`ref` はクラスと ID を持つだけの軽いオブジェクトで、何度作っても構いません。集約のインスタンスはシャード Ractor の中にあり、メモリに無ければスナップショットとイベントから作られます。

| 呼び出し | 戻り値・例外 |
|---|---|
| `call` | 保存後のストリームのバージョン（イベントが無ければ今のバージョン） |
| `tell` | `nil`（返信を待たない） |
| 集約が断った | コマンドハンドラが raise した `Rabes::Rejected` のサブクラスがそのまま上がる |
| ハンドラがそれ以外の例外を投げた | `Rabes::ActorCrashed` |
| 集約が知らないコマンド | 送る前に `Rabes::UnknownCommand` |
| メールボックスが満杯 | `Rabes::MailboxFull` |
| シャードが止まっている | `Rabes::ShardUnavailable` |

`call` はデータを返しません。CQRS のコマンドと同じで、結果の読み出しはイベントから作る読みモデルで行います。返ってくるバージョンは、読みモデルがそこまで追いついたかを確かめるのに使えます。

## 集約をテストする

集約はただのオブジェクトなので、シャードもストアも使わずにテストできます。過去のイベントから集約を作り（given）、コマンドを渡して（when）、apply されたイベントを確かめます（then）。

```ruby
account = BankAccount.replay([BankAccount::MoneyDeposited[100]])
account.handle(BankAccount::Withdraw[30])
account.pending_events # => [BankAccount::MoneyWithdrawn[30]]
```

ActorSystem を通したテストで状態を確かめたいときは、`Rabes.system.peek(BankAccount, "account-123")` で集約のコピーを取り出せます。テストとデバッグのためのもので、アプリケーションの読み出しには使いません。

## イベントを購読する

```ruby
Rabes.subscribe(BankAccount::MoneyDeposited) do |event, metadata|
  # metadata: { stream_id: "BankAccount-account-123", actor_id: "account-123", version: 3 }
  puts "#{metadata[:actor_id]} に #{event.amount} 入金"
end

Rabes.subscribe_all { |event, metadata| ... } # すべてのイベント
```

{: .warning }
ハンドラへの配送は at-most-once で、同じプロセスの中だけで行われます。イベントを書いた直後にプロセスが落ちると、そのイベントはハンドラに届きません。読みモデルのように取りこぼせない用途での作り方は、[サンプルアプリ](sample-app.html#読みモデル) を参照してください。
