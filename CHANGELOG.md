# Changelog

`rabes` と `rabes-rails` は同じバージョン番号で一緒にリリースする。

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
