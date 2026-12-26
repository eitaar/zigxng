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
  "engines": ["yahoo_jp", "doc_catalog"],
  "score": 0.0327,
  "domain": "www.nta.go.jp"
}
```

末尾に 1 行のサマリーレコード（`--explain` 指定時）を付けられます。

```json
{
  "type": "meta",
  "query": "確定申告 医療費控除 やり方",
  "category": "ja_general",
  "elapsed_ms": 480,
  "engines_ok": ["yahoo_jp", "doc_catalog", "wikipedia"],
  "engines_failed": [{"engine": "egov_laws", "kind": "timeout", "detail": "Timeout"}]
}
```

`published_at` は日付が分かる結果にだけ付きます。JSON のほかの形式では失敗した検索先を標準エラーにも書きます。

Zrawl の `--stdin` が受け取るのは、1 行に 1 つの URL だけです。検索の題名や順位と本文を対応させるには、両方の `url` を突き合わせます。Zrawl は終わった順に結果を返します。

## 2. MCP

`zigxng mcp` のツールは `zigxng_search` と `zigxng_list_engines` です。本文は `zrawl auto` を直接呼んで取ります。本文を返すツールは持ちません(D-009)。

## 3. 終了コードと失敗の名前

終了コードはどちらも、0 が成功、1 が検索か取得の失敗、2 が引数の誤りです。ZigXNG では 0 件も 1 です。

失敗の名前は次のとおりです。同じ意味のものは同じ名前にしていますが、通信の失敗だけは違います。

| 意味 | ZigXNG | Zrawl |
|---|---|---|
| 断られた | `blocked` | `blocked` |
| 時間切れ | `timeout` | `timeout` |
| 中身がない | `empty` | `empty`、`thin` |
| 通信の失敗 | `network` | `network_error`、`http_error` |
| 扱えない | `unsupported` | `unsupported_type`、`invalid_url` |
| 回数の制限 | `rate_limited`、`cooldown` | `blocked` か `http_error` |
| 読み取りの故障 | `parser_broken` | なし |
