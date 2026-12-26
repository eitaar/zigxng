# ZigXNG

ZigXNG は、AI エージェントと開発者のためのセルフホスト型メタ検索エンジンです。Zig 0.17.1 の単一バイナリとして構築し、スクレイピング・本文抽出を担う兄弟ツール **Zrawl** と対になって動く設計です。

> **「見つける」は ZigXNG、「読む」は Zrawl。**

RustXNG や SearXNG のように 100〜270 個の検索エンジンを薄く並べるのではなく、**実際に検索品質を決める主力エンジン数本＋一次情報ソースに絞り、到達率・鮮度・速度・軽さの 4 軸を極限まで高める**ことを目指します。

## なぜ ZigXNG を作るのか

- **主力検索エンジンの欠落を解消する**: 既存のセルフホスト型メタ検索は、デフォルト構成で主要 Web 検索エンジンが無効化されており、日本語・地域・最新クエリで結果が極端に薄くなる。
- **偽成功ゼロを SERP にも徹底する**: ブロック画面・同意画面・DOM 変更による 0 件取得をサイレントに流さず、型付き失敗として検知し、同一クエリ内でフォールバックする。
- **Zrawl とネイティブに噛み合う**: 検索結果の JSONL をそのまま `zrawl auto --stdin` へ流せる共通契約と、両者を束ねる単一の MCP インターフェースを提供する。
- **BSD-3-Clause・外部依存ゼロ**: GPL/LGPL/AGPL を含めず、glibc 2.17+・SQLite 静的リンクの単一バイナリで配布可能にする。

## 想定 CLI イメージ

```sh
# 1. URL と高密度スニペットだけ返す（最速・低トークン）
zigxng search "Zig 0.17 std.Io 使い方" --max-results 10 --jsonl

# 2. Zrawl とパイプで直結して上位ページの本文まで抜く
zigxng search "確定申告 医療費控除 やり方" --max-results 5 --urls-only \
  | zrawl auto --stdin --public-only --query "控除額の計算"

# 3. 特定ドメイン・鮮度を指定して一次情報を狙い撃ち
zigxng search "tokio runtime" --include-domains tokio.rs,docs.rs --freshness month

# 4. エージェント用 MCP サーバー（search は ZigXNG、read_page は Zrawl）
zigxng mcp --zrawl-bin zrawl

# 5. 全エンジンの到達性・パーサー健全性を一括点検
zigxng check-engines --json
```

## ドキュメント構成

作業を始める前に、まず [docs/README.md](docs/README.md) から順に読んでください。

- [docs/PRINCIPLES.md](docs/PRINCIPLES.md) — 設計の原則と譲れないルール
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) — エンジン構成・ルーティング・RRF・キャッシュ・共有モジュール設計
- [docs/ZRAWL_INTEGRATION.md](docs/ZRAWL_INTEGRATION.md) — Zrawl とのパイプ契約・JSONL スキーマ・MCP 統合仕様
- [docs/DECISIONS.md](docs/DECISIONS.md) — 主要な設計判断の記録（ADR）
- [docs/ROADMAP.md](docs/ROADMAP.md) — 段階的な実装ロードマップと合格指標

## ライセンス

BSD-3-Clause（予定）。GPL / LGPL / AGPL コードを実行ファイルに含めません。
