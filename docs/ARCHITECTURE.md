# ZigXNG アーキテクチャ設計

ZigXNG の内部構成、エンジン階層、ルーティング、ランキング、キャッシュ、および Zrawl との基盤共有方針を定義します。

## 全体データフロー

```text
Query (CLI / HTTP / MCP)
  │
  ▼
[1. Query Parser & Classifier]  ← 純粋関数（言語・意図・演算子・鮮度・ドメイン指定を抽出）
  │
  ▼
[2. SQLite TTL Cache Check]     ← 意図別 TTL で即返し（0ms）
  │ (miss)
  ▼
[3. Smart Router & Engine Pool] ← 最適 2〜3 エンジンを選定・並列実行（Circuit Breaker 考慮）
  │   ├─ Transport: libcurl-impersonate + Proxy Rotation
  │   ├─ Parser: lexbor 専用 SERP パーサー
  │   └─ Fallback: 型付き失敗時に次点エンジン / 任意 API へ自動切替
  ▼
[4. Post-Process Pipeline]      ← 純粋関数（URL正規化 → 加重RRF → ドメイン上限・ノイズ減点）
  │
  ▼
[5. Output Formatter]           ← JSONL / JSON / Compact Agent Text / URLs-only
  │
  ▼ (optional pipe / MCP read_page)
[Zrawl]                         ← 5 段エスカレーションで本文抽出（Markdown / JSON）
```

## エンジン階層（Tier 制）

全エンジンを均等に扱うのではなく、役割と優先度で 3 層に分けます。

### Tier 1: 主力 Web 検索（最大 5 エンジン）
汎用検索・日本語・地域情報・最新トピックの土台。パーサーの品質と到達率を最優先で保守します。

- **Google**（`ja` / `en`、鮮度指定・`site:` 対応）
- **Yahoo! JAPAN**（日本語の一般・地域・ニュースの強力な柱）
- **Bing**（英語・技術・一般の補助軸）
- **Brave**（独自インデックスによる多様性確保）
- **DuckDuckGo**（軽量な補助・フォールバック）

### Tier 2: 一次情報・専門ソース
クエリ意図が一致したときだけルーターが差し込む高精度ソース。

- **GitHub**（リポジトリ・Issue・コード関連）
- **arXiv / Crossref**（論文・学術）
- **Wikipedia / Wikidata**（定義・公式サイトの一次 URL 補完）
- **パッケージレジストリ**（crates.io / npm / PyPI）

### Tier 3: ローカル索引＆任意 API（オプトイン）
- **SQLite FTS5 ローカル索引**: 社内ドキュメントや事前クロール済みサイト、Wikipedia ダンプを外部通信ゼロで検索。別途 Tantivy 等を増やさず、静的リンク済みの SQLite FTS5 + BM25 でバイナリ肥大を防ぐ。
- **公式有料 API アダプタ（API キー設定時のみ有効）**: Exa / Serper / Brave Search API 等。Tier 1 がブロックされた際の最終フォールバック先、または規約上クリーンな商用運用モードの主力として利用可能にする。

## 軽量クエリルーティング

入力クエリを純粋関数 `router.classify(query, opts)` で分類し、投げるエンジンを 2〜3 本に絞ります。

| 判定カテゴリ | 判定シグナル（例） | 既定の実行エンジン（優先順） | フォールバック |
|---|---|---|---|
| **日本語一般・地域** | ひらがな/カタカナ含有、駅名・自治体語 | Google (ja), Yahoo! JAPAN | Bing (ja), Brave |
| **技術・コード・エラー** | スタックトレース、記号、ライブラリ名、`docs` | Google, Brave, GitHub | Bing, StackExchange |
| **学術・論文** | `paper`, `arxiv`, `doi`, 学術語 | Google, arXiv, Wikipedia | Crossref |
| **ニュース・速報** | `--freshness day/week`, 時事語 | Google (news/fresh), Yahoo! JAPAN | Bing News |
| **ドメイン限定** | `site:`, `--include-domains` | Google（単発優先）, ローカル索引 | Bing, Brave |
| **オフライン指定** | `--offline` | ローカル索引（SQLite FTS5）のみ | なし |

ユーザーが `--engines google,yahoo_jp` のように明示した場合はルーターを上書きします。

## 型付き失敗とサーキットブレーカー

各エンジンアダプタの戻り値は `EngineOutcome`（Tagged Union）に統一します。

```zig
pub const EngineErrorKind = enum {
    blocked,        // CAPTCHA・同意画面・WAF 遮断
    rate_limited,   // HTTP 429 / Retry-After
    parser_broken,  // HTTP 200 だが SERP 構造不一致・抽出 0 件
    empty,          // 正常応答で該当結果なし
    timeout,        // 接続・応答タイムアウト
    network,        // DNS / TLS / ソケット失敗
};
```

- **偽成功の排除**: HTTP 200 でも「検索フォームや同意文言だけ」「URL が 0 件」「既知のチャレンジマーカー検出」の場合は `blocked` または `parser_broken` を返す。
- **短いサーキットブレーカー**: RustXNG の最大 7 日休止は長すぎるため、ZigXNG では失敗種別ごとに制御を分ける。
  - `rate_limited`: `Retry-After` 優先、未指定なら 60 秒 → 5 分 → 15 分（上限 1 時間）。
  - `blocked`: プロキシ切替があれば即リトライ、なければ 5 分 → 30 分（上限 2 時間）。
  - `parser_broken`: 休止しつつ JSON 出力の `warnings` と `check-engines` に明示的に出す（運用者が即気づけるようにする）。
- **同一クエリ内フォールバック**: 予定したエンジンが失敗し、有効結果が目標件数（例: `max_results`）に満たない場合、同一リクエスト内で次点エンジンを追加実行する。

## ポストプロセス（正規化・加重 RRF・多様性）

すべて I/O なしの純粋関数として `rank.zig` に集約します。

1. **URL 正規化 (`url_norm.zig`)**
   - `utm_*`, `fbclid`, `gclid`, 検索エンジンのリダイレクトラッパー URL を除去。
   - 末尾スラッシュ・スキーム（`http`→`https` 正規化比較）・`m.` モバイルサブドメインの重複を検出し、代表 URL に統合する。
2. **加重 RRF（Weighted Reciprocal Rank Fusion）**
   - 各結果のスコアを次式で計算する（定数 $k = 60$ を既定値）。
     $$\text{score}(d) = \sum_{e \in E(d)} \frac{w_{e, c}}{k + \text{rank}_e(d)}$$
   - $w_{e, c}$ はクエリカテゴリ $c$ ごとのエンジン $e$ の重み。複数エンジンで上位に出た URL が自然に最上位へ集まる。
3. **ドメイン多様性＆ノイズ制御**
   - 同一ドメインの上限キャップ（既定: 上位 10 件中最大 2 件、`--include-domains` 指定時は解除）。
   - SEO まとめサイト・コピーサイト・スパムドメインの減点リスト（設定ファイルで上書き可能）。
   - 公式ドキュメント・自治体（`.go.jp` / `.lg.jp`）・学術（`.ac.jp` / `.edu`）・一次リポジトリへの軽い加点オプション。

## SQLite 永続層（単一 DB で完結）

`~/.cache/zigxng/state.sqlite`（`--cache-dir` で変更可能）に 3 つのテーブルを持ちます。

1. **`query_cache`**: 正規化クエリ＋オプションハッシュをキーに、統合済み結果を TTL 付きで保存。
   - 既定 TTL: `freshness=day` は 1〜5 分、一般クエリは 15 分、技術ドキュメント系は 6 時間。`--no-cache` / `--max-age-secs 0` でバイパス。
2. **`engine_health`**: エンジンごとの直近成功率、連続失敗回数、サーキットブレーカー解除時刻、平均レイテンシを記録。
3. **`local_fts`（FTS5）**: オプションのローカル索引。`zigxng index` で投入したドキュメントを BM25 で検索。

## モジュール構成案と Zrawl との基盤共有

Zrawl の `zig-core/src/` とモジュール粒度を揃え、将来的に共通 Zig パッケージ（例: `zfetch-common`）として切り出せる境界を最初から意識します。

```text
zig-core/
  build.zig
  src/
    main.zig            # エントリポイント（search / serve / mcp / check-engines / index）
    cli.zig             # 引数解析・ヘルプ
    types.zig           # SearchRequest / SearchResult / EngineOutcome / ErrorKind
    router.zig          # 純粋関数: クエリ分類・エンジン選定・重み決定
    rank.zig            # 純粋関数: URL正規化・加重RRF・ドメイン上限・ノイズ減点
    cache.zig           # SQLite（query_cache / engine_health / local_fts）
    runner.zig          # 並列実行・タイムアウト・同一クエリ内フォールバック
    output.zig          # JSONL / JSON / Compact Text / URLs-only フォーマッタ
    server.zig          # 127.0.0.1 HTTP API（/search, /healthz, /readyz）
    mcp.zig             # MCP サーバー（search + Zrawl 連携の read_page）
    engines/
      engine.zig        # 共通インターフェース・共通パーサー補助
      google.zig
      yahoo_jp.zig
      bing.zig
      brave.zig
      ddg.zig
      github.zig
      arxiv.zig
      wikipedia.zig
      local_fts.zig
      api_exa.zig       # オプトイン公式 API
    shared/             # Zrawl と共有可能（将来パッケージ化）
      c_curl.zig        # libcurl-impersonate バインディング
      c_lexbor.zig      # lexbor HTML パーサーバインディング
      c_sqlite.zig      # SQLite 3.55.0 バインディング
      http.zig          # HTTP クライアント・ヘッダ整合性
      proxy.zig         # プロキシローテーション（60秒クールダウン）
      url_util.zig      # URL パース・正規化・SSRF 公開 IP 検証
```

### 共有基盤の現実的な進め方
- **Phase 1**: Zrawl 側の `c_curl.zig` / `c_lexbor.zig` / `c_sqlite.zig` / `proxy.zig` / `url_util.zig` のインターフェースを参考に、独立ビルドできる最小構成で ZigXNG を立ち上げる（Zrawl のビルドを壊さない）。
- **Phase 2 以降**: 両者が安定した段階で、`shared/` 相当をローカル Zig パッケージ（`build.zig.zon` の path 依存）に抽出し、単一のソースから両バイナリをビルドする。
