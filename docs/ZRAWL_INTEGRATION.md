# ZigXNG × Zrawl 連携設計

ZigXNG（検索）と Zrawl（本文抽出）を最小オーバーヘッド・最小トークンで直結させるためのインターフェース契約です。

## 基本思想：2 段階の段階的開示（Progressive Disclosure）

AI エージェントのコンテキストを浪費しないため、検索と本文取得を明確に 2 段階に分けます。

1. **第 1 段（ZigXNG）**: 上位 5〜10 件の「URL・タイトル・高密度スニペット・出典エンジン・スコア・日付」だけを低レイテンシで返す。
2. **第 2 段（Zrawl）**: エージェント（またはパイプライン）が本当に読むべき 1〜4 件を選び、`zrawl auto --stdin --public-only`（必要に応じて `--query` や `--outline` 付き）で本文をピンポイント抽出する。

RustXNG の `include_raw_content=1` のように全検索結果の本文を無差別に抱え込むとトークン量が約 8 倍に膨らみますが、この 2 段分離により**精度を上げつつトークン消費を抑えられます**。

## 1. CLI パイプ契約（Unix 連携）

### URL リスト連携（最速・現行 Zrawl とそのまま接続）
現行の `zrawl auto --stdin` は 1 行 1 URL を受け取り、最大 4 並列＋共有 Chrome で JSONL を返します。

```sh
zigxng search "確定申告 医療費控除 やり方" \
  --max-results 4 \
  --urls-only \
  | zrawl auto --stdin --public-only --max-chars 6000
```

- `zigxng` は `--urls-only` 指定時、正規化・重複排除・RRF 順位付け済みの URL のみを 1 行 1 件で `stdout` に出力する。
- 検索エラーや警告（`parser_broken` 等）は `stderr` に構造化ログとして出し、`stdout` のパイプを汚さない。
- Zrawl 側には常に `--public-only` を渡すことを推奨し、検索結果経由の SSRF（ローカルネットワークへの到達）を遮断する。

### JSONL 連携（メタデータ引き継ぎ）
`zigxng search --jsonl` は、1 行 1 検索結果の JSON オブジェクトを出力します。

```json
{
  "type": "result",
  "rank": 1,
  "url": "https://www.nta.go.jp/taxes/shiraberu/taxanswer/shotoku/1120.htm",
  "title": "No.1120 医療費を支払ったとき（医療費控除）｜国税庁",
  "snippet": "その年の1月1日から12月31日までの間に自己又は自己と生計を一にする配偶者やその他の親族のために医療費を支払った場合...",
  "engines": ["google", "yahoo_jp"],
  "score": 0.0327,
  "domain": "www.nta.go.jp",
  "published_at": null,
  "lang": "ja"
}
```

末尾に 1 行のサマリーレコード（`--include-meta` 指定時）を付けられるようにします。

```json
{
  "type": "meta",
  "query": "確定申告 医療費控除 やり方",
  "category": "ja_general",
  "elapsed_ms": 480,
  "cache_hit": false,
  "engines_ok": ["google", "yahoo_jp"],
  "engines_failed": []
}
```

将来的に Zrawl 側の `--stdin` が JSONL の `url` フィールドを直接読めるようになれば、URL だけでなく検索時の `title` / `snippet` / `rank` を保持したままマージ出力できます。

## 2. MCP 統合サーバー設計（`zigxng mcp`）

AI エージェント（Claude Code / Cursor / 各種 MCP クライアント）からは、**1 つの MCP サーバーとして「検索＋本文取得」を完結**できるようにします。

### 公開ツール（最小の 4 ツール）

| ツール名 | 実体 | 役割 |
|---|---|---|
| `search` | ZigXNG 本体 | ルーティング＋並列検索＋RRF 済みの上位結果（既定 5 件・最大 10 件、スニペット上限 500 文字）を返す |
| `read_page` | `zrawl auto` 呼び出し | URL の本文を Markdown で取得（既定 `--public-only --max-chars 6000`、`query` 指定時は `--query` で関連セクションのみ抽出） |
| `outline_page` | `zrawl auto --outline` | 長文ページの目次（見出し＋サイズ）だけを取得し、読むべき `--section N` を選ばせる |
| `map_site` | `zrawl map` | 特定公式サイト内の URL 一覧をサイトマップとリンクから収集する |

### RustXNG の MCP との決定的な違い

- **本文取得の突破力が段違い**: `read_page` の裏側が素の HTTP ではなく **Zrawl（5 段エスカレーション・PDF/Office・SNS 対応）** なので、検索で引いた URL が SPA でも PDF でも Cloudflare 配下でも高確率で読める。
- **任意 URL の読み取りにも対応可能**: 設定フラグで「同一セッションの検索 URL のみに制限（安全優先）」と「公開アドレスなら任意 URL 許可（`--public-only` 強制）」を切り替えられる。
- **トークン予算制御**: `max_chars` に加え、`max_tokens`（概算またはトークナイザ指定）でレスポンス全体のサイズ上限を保証する。
- **偽成功の透過伝達**: Zrawl が `blocked` や `thin` を返した場合、MCP レスポンスも「取得失敗（理由付き）」として正確に返し、エージェントに別の候補 URL を選ばせる。

## 3. エラー契約の統一

ZigXNG と Zrawl で終了コードとエラー語彙を揃えます。

- **終了コード**: `0` = 成功、`1` = 取得/検索の失敗、`2` = 引数・設定エラー
- **共通エラー語彙**: `blocked`, `rate_limited`, `timeout`, `thin`, `parser_broken`, `unsupported_type`, `network`, `public_only_violation`
