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
[2. Router]                     ← 分類に合う検索先を選ぶ
  │
  ▼
[3. Engine Pool]                ← 並列実行。検索先ごとに 10 分のキャッシュと休止の記録を見る
  │   ├─ Transport: libcurl-impersonate + Proxy Rotation
  │   ├─ Parser: lexbor 専用 SERP パーサー
  │   └─ Fallback: 結果が足りなければ予備の検索先へ
  ▼
[4. Post-Process Pipeline]      ← 純粋関数（URL正規化 → 加重RRF → ドメイン上限・ノイズ減点）
  │
  ▼
[5. Output Formatter]           ← JSONL / JSON / Compact Agent Text / URLs-only
  │
  ▼ (パイプ)
[Zrawl]                         ← 5 段の取得で本文を抽出（Markdown / JSON）
```

## 検索先

検索先は 23 個です。一覧は `types.zig` の `EngineId` にあり、`zigxng check-engines` で状態を確かめられます。

| 役割 | 検索先 |
|---|---|
| Web 全般 | Yahoo! JAPAN、Startpage、Brave、DuckDuckGo、Mwmbl |
| ニュース | Google News(RSS) |
| 技術 | 公式文書の内蔵カタログ(`doc_catalog`)、MDN、Zenn、Qiita、Stack Exchange、GitHub |
| 論文 | arXiv、OpenAlex、Europe PMC、DBLP |
| 百科・法令 | Wikipedia、e-Gov 法令検索 |
| 自動では選ばない(`--engines` で指定したときだけ) | Google、Bing、Mojeek、Marginalia、Hacker News |

最後の行は、断られることが多いか、自動の選択で使っていない検索先です。

## ルーティング

`router.plan` が、クエリの文字とキーワードから分類を決めます。最初の検索先に並列で問い合わせ、順位付けの後に 6 件(`--max-results` がそれより少なければその件数)に届かなければ、予備にも問い合わせます。

| 分類 | 最初の検索先 | 予備 |
|---|---|---|
| 日本語の一般 | Yahoo! JAPAN、カタログ、Wikipedia(法令や税の語があれば e-Gov も) | Startpage、Brave、DuckDuckGo、Google News、Mwmbl |
| 英語の一般 | Startpage、Brave、Mwmbl、カタログ | DuckDuckGo、Wikipedia、Google News、MDN |
| 日本語の技術 | Yahoo! JAPAN、Zenn、Qiita、カタログ、MDN、Stack Exchange | Startpage、Brave、Mwmbl、GitHub、DuckDuckGo |
| 英語の技術 | Startpage、Brave、カタログ、MDN、Stack Exchange | Mwmbl、DuckDuckGo、GitHub、Wikipedia、DBLP |
| 日本語の論文 | Yahoo! JAPAN、arXiv、OpenAlex、Europe PMC | DBLP、Startpage、Wikipedia、DuckDuckGo、Mwmbl |
| 英語の論文 | arXiv、OpenAlex、Europe PMC、DBLP | Startpage、Brave、DuckDuckGo、Wikipedia、Mwmbl |
| サイト限定、日本語 | Yahoo! JAPAN、Startpage、Brave | DuckDuckGo、Google News、Mwmbl |
| サイト限定、英語 | Startpage、Brave、Mwmbl | DuckDuckGo、Google News |

### 期間とサイトの指定

- `--freshness` を守れる検索先だけに問い合わせます。Yahoo! JAPAN、Brave、DuckDuckGo、Startpage、Google、Google News は検索先の側で絞ります。arXiv、OpenAlex、Europe PMC、Zenn、Qiita、Hacker News は結果の日付を見て ZigXNG が古いものを捨てます。
- 期間で絞れない検索先を `--engines` で指定すると、通信せずに `unsupported` を返します。論文以外の分類では最初から Google News にも問い合わせます。
- `--include-domains` は、`site:` を受け付ける検索先にはクエリに足して渡します。6 個を超えるときと、クエリに `site:` があるときは足しません。どの検索先の結果も最後にドメインで絞ります。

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
    cooldown,       // 休止中か、間隔を空けるために見送った。通信していない
    unsupported,    // 頼まれた条件を守れない。通信していない
};
```

- **偽成功の排除**: HTTP 200 でも「検索フォームや同意文言だけ」「URL が 0 件」「既知のチャレンジマーカー検出」の場合は `blocked` または `parser_broken` を返す。
- **短いサーキットブレーカー**: RustXNG の最大 7 日の休止は長いので、失敗の種類ごとに短く休みます。時間は [GOOGLE_ESCALATION.md](GOOGLE_ESCALATION.md) にあります。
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

## SQLite の保存先

`$XDG_CACHE_HOME/zigxng/state-v1.sqlite3`(なければ `~/.cache/zigxng/`)に置きます。`--state-dir` か `ZIGXNG_STATE_DIR` で変えられます。

- `query_cache`: 検索先、言語、期間、クエリごとの結果を 10 分間残します。`--no-cache` は読み出しだけを飛ばします。
- `engine_state`: 最後に問い合わせた時刻、休止の期限、続けて断られた回数。
- `engine_cookies` とセッションのトークン: 期限付きで残します。

休止と間隔の記録は、利用者の IP を守るためのものです。同じ回線で動かす ZigXNG は開発版も配備版も同じ保存先を使います。別の `--state-dir` を使うのは、短い確認だけにします。

## モジュール

```text
zig-core/src/
  main.zig, cli.zig   入口と引数
  server.zig          HTTP サーバー(RustXNG の /search と互換)
  mcp.zig             MCP サーバー(検索だけ)
  router.zig          分類と検索先の選択(純粋関数)
  query_expand.zig    補助のクエリを作る(純粋関数)
  runner.zig          並列実行と予備への切り替え
  rank.zig            URL の正規化、加重 RRF、ドメインの上限(純粋関数)
  output.zig          JSON、JSONL、URL だけ、テキストの出力
  guard.zig           休止、間隔、キャッシュ、Cookie(SQLite)
  http_client.zig     libcurl-impersonate の呼び出し
  js_runner.zig       Google と Brave の結果が HTML にないときに、ページのスクリプトを実行する
  engines/            検索先ごとの取得と読み取り
  shared/             Zrawl の src/ の写し
```

`shared/` は Zrawl の写しです。直すときは Zrawl で直し、`scripts/check-shared --sync` で写します。
