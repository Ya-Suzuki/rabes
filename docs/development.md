---
title: 開発
nav_order: 7
---

# 開発
{: .no_toc }

1. TOC
{:toc}

## 構成

```
rabes/
├── rabes-core/               # コアライブラリ (gem "rabes")
├── rabes-rails/              # Rails統合 (gem "rabes-rails")
├── examples/auction_house/   # Railsのサンプルアプリ
└── docs/                     # このサイト（GitHub Pages）
```

## テスト

どれもリポジトリ直下から始めます。PostgreSQL が無くても、PostgreSQL を使うスペック以外は動きます。

```bash
docker compose up -d   # PostgreSQL

# rabes-core
cd rabes-core && bundle install && bundle exec rspec
bundle exec ruby spec/cluster/chaos.rb          # クラスタ: プロセスを落とす・止める（約20秒）
bundle exec ruby spec/cluster/chaos.rb deploy   # クラスタ: 停止と起動を繰り返す

# rabes-rails（最小の Rails アプリを起動して、Railtie とジェネレータを検証する）
cd rabes-rails && bundle install && bundle exec rspec

# サンプルアプリ
cd examples/auction_house && bundle install && bin/rails db:setup && bin/rails test
ruby test/cluster_check.rb   # Puma を2つ起動して、片方を止める
```

## デモスクリプト

`cd rabes-core && ruby examples/<ファイル名>` で実行します。`postgres_demo.rb` 以外は PostgreSQL 不要です。

| ファイル | 内容 |
|---|---|
| `bank_account.rb` | 基本の集約（入金・出金・残高不足の拒否・復元） |
| `async_demo.rb` | 非同期コマンドとイベントハンドラ |
| `event_handler_demo.rb` | イベントの種類ごとのハンドラと全イベントのハンドラ |
| `passivation_demo.rb` | アイドルなアクターの解放と、イベントからの復元 |
| `supervisor_demo.rb` | アクター単位のクラッシュと、シャード Ractor の再起動 |
| `transfer_demo.rb` | アクター間メッセージング（口座間の送金） |
| `many_actors_demo.rb` | 多数のアクターを少数の Ractor に載せたときのメモリと処理速度（引数でアクター数） |
| `postgres_demo.rb` | PostgreSQL の EventStore、復元、楽観ロック |

## このサイトを編集する

ページは `docs/` の Markdown です。英語版は `docs/en/` 以下の同じパスに置きます。各ページの「このページを編集」から GitHub 上で直接編集できます。`main` に入ると GitHub Pages が自動で作り直します。

新しいページは、先頭に front matter を書きます。

```markdown
---
title: ページ名
nav_order: 8
parent: 仕組み   # 「仕組み」の下に置く場合
---
```
