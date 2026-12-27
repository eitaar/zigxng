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
  │   ├─ Deadline: 結果がそろったら、遅い検索先を打ち切る
  │   └─ Fallback: 結果が足りなければ控えの検索先へ
  ▼
[4. Post-Process Pipeline]      ← 純粋関数（URL正規化 → 加重RRF → ドメイン上限・ノイズ減点）
  │
  ▼
[5. Destinations]               ← 残った Brave と Google の中継リンクだけ、行き先を調べる
  │
  ▼
[6. Output Formatter]           ← JSONL / JSON / Compact Agent Text / URLs-only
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

`router.plan` が、クエリの文字とキーワードから分類を決めます。最初の検索先に並列で問い合わせ、次のどちらかなら控えにも問い合わせます。

- 順位付けの後に 6 件(`--max-results` がそれより少なければその件数)に届かない。
- Web 全体を探す検索先(Yahoo! JAPAN、Brave、Startpage、DuckDuckGo など)が 1 つも答えなかった。専門の検索先だけで件数がそろっても、Web 全体の検索の代わりにはなりません。

Web 全体を探す最初の検索先がすべて休止中だと分かっているときは、控えにも初めから同時に問い合わせます。

| 分類 | 最初の検索先 | 控え |
|---|---|---|
| 日本語の一般 | Yahoo! JAPAN、カタログ、Wikipedia(法令名や条文の語があれば e-Gov も) | Startpage、Brave、DuckDuckGo、Google News、Mwmbl |
| 英語の一般 | Yahoo! JAPAN、Brave、Wikipedia、カタログ | Startpage、DuckDuckGo、Mwmbl、Google News |
| 日本語の技術 | Yahoo! JAPAN、Brave、Zenn、MDN、カタログ | Startpage、DuckDuckGo、Qiita、Stack Exchange、Mwmbl、GitHub |
| 英語の技術 | Yahoo! JAPAN、Brave、MDN、カタログ | Startpage、DuckDuckGo、Stack Exchange、Mwmbl、GitHub |
| 日本語の論文 | Yahoo! JAPAN、arXiv、OpenAlex、Europe PMC | Startpage、Brave、DuckDuckGo、Wikipedia |
| 英語の論文 | Yahoo! JAPAN、Brave、arXiv、OpenAlex、Europe PMC、DBLP | Startpage、DuckDuckGo、Wikipedia |
| サイト限定 | Yahoo! JAPAN、Brave | Startpage、DuckDuckGo、Google News、Mwmbl |

Startpage は結果の質が高い一方で、計算課題を解くぶん答えが遅くなります。最初に聞いても待ち切れずに打ち切ることが多いので、控えの先頭に置いています。

キーワードは単語の単位で比べます。`rust` は「Rustの所有権」に一致しますが、`trust` には一致しません。

### 2 本目の検索

Yahoo! JAPAN には、次のどちらかのときに言葉を変えてもう 1 本聞きます。

- **技術の質問。** 同じ質問に「公式ドキュメント」(英語なら `documentation`)を足します。検索先は解説記事を先に返しやすく、公式の文書が埋もれるためです。期間の指定があるときと、質問に「公式」や `docs` があるときは出しません。
- **長い英語の質問で、Brave に聞けないとき。** 質問を 7 語に縮めます。理由は次の節にあります。

Yahoo! JAPAN への問い合わせが直近の 5 分で 40 回に達したら、断られるのを避けるために 2 本目を止めます。`--no-second-query` を付けると、いつも出しません。

### 長い英語の質問

エージェントは、調べたいことを 8 語も 10 語も並べて検索します。その全部を含むページはまずないので、語の一致で探す検索先は、一部の語だけが合う別の話題のページを返します。`words.zig` が `the` や `how` のような語を除いて数え、英数字の語だけで 8 語以上なら長い質問として扱います。

- Brave は長い質問でも主題を外しにくいので、Brave の順位を 2 倍に数えます。
- ほかの検索先の順位には、質問の語のうち何割が結果に出てくるかを掛けます。0 割なら 0.5 倍、全部なら 1.5 倍です。
- Brave が休んでいるか、間隔が空いていなければ、Yahoo! JAPAN に短い質問も出します。名前らしい語(大文字や数字を含む語)を 5 つまで選び、残りを先頭の語で埋めて 7 語にします。
- arXiv には「どれかの語を含む論文」を聞きます。短い質問では、すべての語を含む論文を聞きます。
- 質問に出てくる名前のサイトや、大学と官公庁のサイトを上げる係数は使いません。語が多いと、偶然の一致が増えるためです。

### 遅い検索先の打ち切り

いちばん遅い検索先に全体を合わせると、応答の時間がその検索先で決まります。`runner.zig` の `Batch` が次のように打ち切ります。

- 6 件(`--max-results` がそれより少なければその件数)がそろったら、250 ミリ秒だけ待って残りを止めます。開始から 900 ミリ秒までは止めません。控えに問い合わせているときは 1,400 ミリ秒まで待ちます。
- 2 本目の検索の結果は、この件数に数えません。先に返ってきて、本命の検索を止めてしまうためです。
- 止めた検索先は、`timeout` と「ほかの検索先が答えたので止めた」という説明を付けて報告します。0 件とは区別します。
- `--engines` で名指しした検索先は、最後まで待ちます。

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
   - 各結果のスコアを次式で計算する。$k = 6$ とする。
     $$\text{score}(d) = \sum_{e \in E(d)} \frac{w_e}{k + \text{rank}_e(d)}$$
   - $w_e$ は検索先の重み。Web 全体を探す検索先は 1.0、論文は 0.5、ニュースと、1 つのサイトや小さな索引だけを探す検索先は 0.25 とする。
   - 複数の検索先が返した URL は点が足され、抜粋もつながる。2 本目の検索の結果も、別の一覧として足す。
3. **サイトの性質による係数**
   - 質問に名前が出ているサイト(`postgresql` を含む質問での `postgresql.org` など)は 2.0 倍。
   - 公的機関、自治体、公式の参照文書は 1.5 倍。
   - 質問に日本語がないとき、日本語のページは 0.5 倍。
   - 長い英語の質問では、参照文書の 1.5 倍だけを残し、代わりに検索先ごとの順位を増減する(「長い英語の質問」の節)。
   - 質問掲示板は 0.5 倍、内容の薄いサイトは 0.3 倍。
4. **ドメインの上限**
   - 同じドメインは 2 件まで。`--include-domains` を指定したときは外す。

### 中継リンク

Brave と Google の結果には、行き先の URL が `search.brave.com/go/...` や `www.google.com/goto?...` の中に隠れているものがあります。画面のパンくずから URL を組み立てると、実在しないページになることがありました。

- 同じホストと同じ題名の結果がほかの検索先にあれば、そちらへまとめます。
- 残ったものは、上位の 8 件までに限って中継の行き先を読みます。1 本の接続で上から 1 つずつ読み、1,200 ミリ秒で打ち切ります。
- 断られたらすぐにやめ、その検索先を休止に入れます。
- 分かった行き先は、ホストと題名を鍵にして 24 時間残します。中継リンクは検索のたびに変わるので、鍵にはなりません。
- 休止している検索先には何も送りません。覚えている行き先だけを使います。

### 名乗りの切り替え

検索先に断られたら、別のブラウザ(Chrome 154、Firefox 160、Safari 27 の順)を名乗り、新しい接続でその場で 1 回聞き直します。答えた名乗りは検索先ごとに覚えます。2 回とも断られたら休止に入れます。詳しくは [GOOGLE_ESCALATION.md](GOOGLE_ESCALATION.md) にあります。

### 接続の使い回し

`http_client.zig` は、終わった接続を 16 本まで残し、同じサイトへの次の要求で使います。429、403、202 が返ったときと、途中で失敗したときは閉じます。`zigxng serve` と `zigxng mcp` では、次の検索にも残ります。

## SQLite の保存先

`$XDG_CACHE_HOME/zigxng/state-v1.sqlite3`(なければ `~/.cache/zigxng/`)に置きます。`--state-dir` か `ZIGXNG_STATE_DIR` で変えられます。

- `query_cache`: 検索先、言語、期間、クエリごとの結果を 10 分間残します。中継リンクの行き先は 24 時間残します。`--no-cache` は読み出しだけを飛ばします。
- `engine_state`: 最後に問い合わせた時刻、休止の期限、続けて断られた回数。
- `engine_identities`: 検索先ごとに、最後に断られなかったブラウザの名乗り。
- `engine_cookies` とセッションのトークン: 期限付きで残します。断られたら捨て、次は新しく取り直します。

休止と間隔の記録がないと、続けて聞きすぎて断られる時間が長引きます。同じ回線で動かす ZigXNG は開発版も配備版も同じ保存先を使います。別の `--state-dir` を使うのは、短い確認だけにします。

## モジュール

```text
src/
  main.zig, cli.zig   入口と引数
  server.zig          HTTP サーバー(RustXNG の /search と互換)
  mcp.zig             MCP サーバー(検索だけ)
  words.zig           質問の語を数え、長い質問を縮める(純粋関数)
  router.zig          分類と検索先の選択(純粋関数)
  dates.zig, text.zig 日付と文字列の共通処理(純粋関数)
  runner.zig          並列実行、打ち切り、控えへの切り替え
  rank.zig            URL の正規化、加重 RRF、ドメインの上限(純粋関数)
  output.zig          JSON、JSONL、URL だけ、テキストの出力
  guard.zig           休止、間隔、キャッシュ、Cookie(SQLite)
  http_client.zig     libcurl-impersonate の呼び出し
  js_runner.zig       Google と Brave の結果が HTML にないときに、ページのスクリプトを実行する
  engines/            検索先ごとの取得と読み取り
  shared/             Zrawl の src/ の写し
```

`shared/` は Zrawl の写しです。直すときは Zrawl で直し、`scripts/check-shared --sync` で写します。
