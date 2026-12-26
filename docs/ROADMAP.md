# 実装ロードマップと合格基準

ZigXNG を最小構成から段階的に立ち上げ、実測ベンチマークで RustXNG を明確に上回るまでの計画です。

## Phase 0: 骨格・純粋ロジック・テスト基盤

- Zig 0.17.1 プロジェクト初期化（`zig-core/build.zig`、`scripts/zig-safe` 相当のメモリ上限ビルドスクリプト）。
- I/O なしの純粋モジュールを先に完成させ、`std.testing.allocator` でリークゼロ検証を通す:
  - `types.zig`（`SearchRequest`, `SearchResult`, `EngineOutcome`, `EngineErrorKind`）
  - `router.zig`（日本語・英語・技術・学術・地域・ドメイン限定の分類テスト）
  - `rank.zig`（URL 正規化、加重 RRF、ドメイン上限キャップ、ノイズ減点）
  - `output.zig`（JSONL / JSON / `--urls-only` 出力）

**完了条件**: 単体テスト全通過、メモリリーク 0 件。

## Phase 1: 通信基盤＋Tier 1 主力エンジン（MVP）

- `libcurl-impersonate` + `lexbor` + `proxy.zig` を組み込み、単一バイナリで HTTP 取得＋HTML 解析が動く状態にする。
- Tier 1 の最初の 3 本を実装:
  1. **Google**（`ja` / `en`、鮮度・`site:` 対応）
  2. **Yahoo! JAPAN**（日本語一般・地域・ニュース）
  3. **Brave** または **Bing**（英語・技術・フォールバック軸）
- `runner.zig` で並列実行・タイムアウト・同一クエリ内フォールバックを実装。
- `zigxng search ... --urls-only | zrawl auto --stdin --public-only` の E2E パイプライン開通。

**完了条件**:
- 日本語一般・地域クエリで偽成功 0 件、実用的な上位 5 件が返ること。
- `zigxng check-engines --json` で各エンジンの疎通と `parser_broken` 検知が動くこと。

## Phase 2: SQLite キャッシュ・サーキットブレーカー・Tier 2 拡張

- 静的リンク SQLite 3.55.0 を組み込み、`query_cache`（意図別 TTL）と `engine_health`（短いサーキットブレーカー）を実装。
- Tier 2 アダプタを追加: **GitHub** / **arXiv** / **Wikipedia**。
- Tier 1 残り（**DuckDuckGo**、未実装側の **Bing / Brave**）を補完。
- 固定ベンチマークセット（日本語一般 30 問・日本語地域 20 問・技術文書 50 問）を作成し、RustXNG（`standard` / `full`）と同一条件で実測比較する。

**目標ベンチマーク（RustXNG 超えの基準）**:
- 技術文書セット: Hit@5 **90% 以上**（RustXNG `standard` の 67–69% を大幅超過）
- 日本語一般・地域セット: Hit@5 **85% 以上**、0 件・偽成功 **0%**
- キャッシュミス時の応答中央値: **1.5 秒以下**（キャッシュヒット時 **10 ms 以下**）
- 待機時常駐メモリ: **20 MiB 以下**

## Phase 3: MCP 統合・HTTP サーバー・ローカル索引（FTS5）

- `zigxng mcp` を実装し、`search`（ZigXNG）＋ `read_page` / `outline_page` / `map_site`（Zrawl 呼び出し）を統合提供。
- `zigxng serve`（`127.0.0.1` 既定バインド、`/search`, `/healthz`, `/readyz`）を実装。
- `local_fts.zig`（SQLite FTS5 + BM25）と `zigxng index` を追加し、`--offline` 検索に対応。
- オプトインの公式 API アダプタ（Exa / Serper 等、キー設定時のみ有効）を追加。

## Phase 4: Zrawl との共通基盤抽出・配布整備

- `c_curl.zig` / `c_lexbor.zig` / `c_sqlite.zig` / `proxy.zig` / `url_util.zig` を共通 Zig パッケージへ切り出し、Zrawl と ZigXNG の二重保守を解消。
- glibc 2.17+ 互換ビルド・`NOTICE`・`licenses/`・ドキュメント整合チェック（`check_docs.py` 相当）を整備。
