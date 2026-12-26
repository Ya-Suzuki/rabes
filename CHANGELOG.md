# Changelog

`rabes` と `rabes-rails` は同じバージョン番号で一緒にリリースする。

## 0.3.0 - 2026-12-26

### 追加

- 複数のプロセス・サーバーで集約を分担できるようにした（Akka の Cluster Sharding にあたる）。
  どの集約も1つのプロセスだけが扱い、どのプロセスから送ったコマンドもそこへ届く。
  止まるプロセスは担当を譲ってから止まるので、デプロイでコマンドは失敗しない。既定は無効
- `Rabes.join_cluster` / `Rabes.leave_cluster`、`Rabes::NotOwner`
- rabes-rails: `rails generate rabes:cluster`（マイグレーションと Puma プラグイン `plugin :rabes`）と、
  `config.rabes` の `cluster`

### 変更

- Ruby 4.1.0 で動くことを確かめた。必要なバージョンは 4.0 以上のまま。
  4.1 は GC が Ractor ごとになり、オブジェクトを多く作る処理もシャードの数に応じて速くなる
- サンプルアプリの Ruby を 4.1.0 にした

## 0.2.0 - 2026-12-22

集約のインタフェースを作り直した。0.1.0 と互換はない。

### 変わったこと

- `Rabes::PersistentActor` をやめ、`Rabes::Aggregate` にした。状態は集約のインスタンス変数に持ち、
  変わるのは `initialize` とイベントハンドラ（`on`）の中だけ。コマンドは `command` で書き、
  起きたことを `apply` する。集約は保存せず、シャードがリポジトリとして apply されたイベントを
  楽観ロックつきで保存する
- 集約の定義と参照を分けた。外からは `Aggregate.ref(id)`（`Rabes::Ref`）でコマンドを送るだけで、
  集約のインスタンスには触れない
- `Ref#call` は保存後のストリームのバージョンを返す（`[:ok, event]` / `[:rejected, reason]` /
  `[:noop]` の配列はやめた）。`Ref#tell` は何も返さない
- 拒否は `[:reject, reason]` の代わりに `Rabes::Rejected` のサブクラスを raise する。呼び出し側に
  そのまま上がる。apply した後に拒否した場合、そのイベントは保存されない
- 外から状態を読む `state` をやめた。読み出しはイベントから作る読みモデルで行う。テストや
  デバッグ用に `ActorSystem#peek` で集約のコピーを取り出せる
- 明示的な Passivation は `ActorSystem#passivate(klass, id)` で行う（ハンドルの `stop` は無くなった）
- スナップショットには集約のインスタンス変数を保存する。0.1.0 のスナップショットは使われず、
  イベントの再生で作り直される
- 知らないコマンドは送る前に `Rabes::UnknownCommand`、ハンドラの無いイベントを apply すると
  `Rabes::UnknownEvent`（ActorCrashed になる）

### 追加

- `Aggregate.replay(events)` / `#handle(command)` / `#pending_events` で、シャードもストアも
  使わずに集約をテストできる

### 直したこと

- Ruby 4.1 で `Ractor#monitor` の通知の形が変わり、シャードが落ちても再起動されず、
  返信待ちの呼び出しも戻らなくなる問題

## 0.1.0 - 2026-12-12

最初のリリース。

### rabes

- `Rabes::PersistentActor`（`initial_state` / `handle` / `apply_event`）とコマンドを転送するハンドル
- シャードRactor上にアクターを載せる `ActorSystem`（アクターごとのメールボックス、`throughput`、`mailbox_capacity`）
- アクター間メッセージング（永続化が成功した後に配送、at-most-once）
- 実測した処理時間にもとづくリバランス（アクターの移動）
- EventStore: メモリ（テスト用）と PostgreSQL（`pg`）。楽観ロック、スナップショット
- Passivation（アイドル / LRU）、アクター単位のクラッシュ処理、Supervisor によるシャードの再起動
- EventBus / EventPublisher

### rabes-rails

- Railtie（`config.rabes` の反映、`database.yml` からの接続設定、executor でのイベントハンドラ実行、再読み込み前の shutdown）
- ジェネレータ `rabes:install` / `rabes:aggregate`、タスク `rabes:create_schema`
