# ZigXNG

ZigXNG は、AI エージェントと開発者のためのセルフホスト型メタ検索エンジンです。Zig 0.17.1 の単一バイナリとして構築し、スクレイピング・本文抽出を担う兄弟ツール **Zrawl** と対になって動く設計です。

> **「見つける」は ZigXNG、「読む」は Zrawl。**

RustXNG や SearXNG のように 100〜270 個の検索エンジンを薄く並べるのではなく、**実際に検索品質を決める主力エンジン数本＋一次情報ソースに絞り、到達率・鮮度・速度・軽さの 4 軸を極限まで高める**ことを目指します。

## なぜ ZigXNG を作るのか

- **主力検索エンジンの欠落を解消する**: 既存のセルフホスト型メタ検索は、デフォルト構成で主要 Web 検索エンジンが無効化されており、日本語・地域・最新クエリで結果が極端に薄くなる。
- **偽成功ゼロを SERP にも徹底する**: ブロック画面・同意画面・DOM 変更による 0 件取得をサイレントに流さず、型付き失敗として検知し、同一クエリ内でフォールバックする。
- **Zrawl とネイティブに噛み合う**: `--urls-only` の出力をそのまま `zrawl auto --stdin` へ流せる。
- **BSD-3-Clause・外部依存ゼロ**: GPL/LGPL/AGPL を含めず、glibc 2.17+・SQLite 静的リンクの単一バイナリで配布可能にする。

## 使い方

```sh
# 検索結果を JSON で受け取る
zigxng search "Zig 0.17 std.Io 使い方" --max-results 10

# 上位ページの本文まで Zrawl で取る
zigxng search "確定申告 医療費控除 やり方" --max-results 5 --urls-only \
  | zrawl auto --stdin --public-only --query "控除額の計算"

# サイトと期間を絞る
zigxng search "tokio runtime" --include-domains tokio.rs,docs.rs
zigxng search "日銀 政策金利" --freshness day

# RustXNG の代わりに使う HTTP サーバー(GET /search?q=...&format=json)
zigxng serve --bind 127.0.0.1 --port 29484

# エージェント用の MCP サーバー(検索だけ。本文は zrawl を直接呼ぶ)
zigxng mcp

# すべての検索先を 1 回ずつ試す
zigxng check-engines --json
```

終了コードは、結果があれば 0、0 件なら 1、引数の誤りは 2 です。

## ビルドと配備

C ライブラリは Zrawl と共用します。先に Zrawl で `./scripts/fetch-zig-deps.sh --build-no-idn2` を実行してください。

```sh
cd zig-core
../scripts/zig-safe build test                    # すべてのテスト
../scripts/zig-safe build -Doptimize=ReleaseFast  # zig-out/bin/zigxng
cd ..
scripts/check-shared                              # Zrawl から写したコードのずれを調べる
scripts/deploy-local                              # zigxng と zrawl を手元のリサーチスタックに置く
```

## ドキュメント構成

作業を始める前に、まず [docs/README.md](docs/README.md) から順に読んでください。

- [docs/PRINCIPLES.md](docs/PRINCIPLES.md) — 設計の原則と譲れないルール
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) — 検索先の構成・ルーティング・順位付け・キャッシュ・共有コード
- [docs/ZRAWL_INTEGRATION.md](docs/ZRAWL_INTEGRATION.md) — Zrawl とのパイプ契約と JSONL スキーマ
- [docs/DECISIONS.md](docs/DECISIONS.md) — 主要な設計判断の記録（ADR）
- [docs/ROADMAP.md](docs/ROADMAP.md) — 段階的な実装ロードマップと合格指標

## ライセンス

BSD-3-Clause（予定）。GPL / LGPL / AGPL コードを実行ファイルに含めません。
