# Changelog

`rakka` と `rakka-rails` は同じバージョン番号で一緒にリリースする。

## 0.1.0 - Unreleased

最初のリリース。

### rakka

- `Rakka::PersistentActor`（`initial_state` / `handle` / `apply_event`）とコマンドを転送するハンドル
- シャードRactor上にアクターを載せる `ActorSystem`（アクターごとのメールボックス、`throughput`、`mailbox_capacity`）
- アクター間メッセージング（永続化が成功した後に配送、at-most-once）
- 実測した処理時間にもとづくリバランス（アクターの移動）
- EventStore: メモリ（テスト用）と PostgreSQL（`pg`）。楽観ロック、スナップショット
- Passivation（アイドル / LRU）、アクター単位のクラッシュ処理、Supervisor によるシャードの再起動
- EventBus / EventPublisher

### rakka-rails

- Railtie（`config.rakka` の反映、`database.yml` からの接続設定、executor でのイベントハンドラ実行、再読み込み前の shutdown）
- ジェネレータ `rakka:install` / `rakka:aggregate`、タスク `rakka:create_schema`
