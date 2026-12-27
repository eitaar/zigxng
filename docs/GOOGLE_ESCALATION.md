# 脱 Chrome 原則と利用者リスク保護設計（Zero-Chrome & Guard Core）

## 1. 脱 Chrome 原則（Zero-Chrome Policy）

ZigXNG は **Chrome / ヘッドレスブラウザを一切起動しない**。

- **理由 1（軽さ・メモリ消費）**: 検索1回のために数百 MiB のブラウザプロセスを回すのは、Zrawl / ZigXNG 共通の3軸（取得率・速さ・軽さ）に反する。
- **理由 2（利用者 IP の保護）**: JS チャレンジや `/sorry/` を無理に突破・連打すると、利用者の回線 IP 全体がフラグ立て・CAPTCHA 化・レート制限されるリスクが高い。
- **実行層の上限**: 純 Zig + `libcurl-impersonate`（TLS/HTTP2/HTTP3 模倣）+ `lexbor` + SQLite 状態管理に限定する。素の HTTP で越えられない壁（Google の `/httpservice/retry/enablejs` や DDG の `anomaly-modal`）は、即座に型付き失敗（`blocked`）として退き、サーキットブレーカーでクールダウンに入れる。

## 2. 利用者リスクを最小化する 4 層防御（`src/guard.zig`）

単一の SQLite DB（`$XDG_CACHE_HOME/zigxng/state-v1.sqlite3`、フォールバック `$HOME/.cache/zigxng/state-v1.sqlite3`）で、プロセスをまたいだ保護状態を一元管理する。

### 層 1: 永続サーキットブレーカー ＋ 指数バックオフ
- `rate_limited`（HTTP 429）または `blocked`（403 / チャレンジ画面）を1回でも検知したら、即座にそのエンジンをクールダウンに入れる。
- ブロック時のクールダウン時間：
  - `Retry-After` 指定あり：`30s〜3600s` にクランプして尊重
  - `rate_limited`：`60s → 120s → 240s → 480s → 960s`（上限 `1800s`）
  - `blocked`：`180s → 360s → 720s → 1440s`（上限 `3600s`）
- クールダウン中のエンジンには **1バイトも通信を送らず** `kind=cooldown` を返す（`check-engines` も同様）。

### 層 2: ブロック時のゼロ・リトライ原則
- 429 / 403 / チャレンジ検知に対して自動リトライを一切行わない。残りの検索先の結果だけで返す。
- 断られた検索先の Cookie とトークンは捨てる。古いものを使い続けると、休止が明けても断られるためである。
- ZigXNG が自分で打ち切った問い合わせは `timeout` と記録し、休止に入れない。

### 層 3: 検索先ごとの間隔と回数の上限
- 送る前に次の枠を予約するので、別のプロセスの検索とも間隔を分け合う（D-011）。
- 最小の間隔は次のとおり。実際の間隔は、これに 0〜30% を足してばらつかせる（D-020）。
  - 5,000 ミリ秒: `google`、`brave`
  - 3,000 ミリ秒: `google_news`、`arxiv`、`mojeek`、`marginalia`
  - 2,000 ミリ秒: `startpage`
  - 1,500 ミリ秒: `ddg`
  - 1,100 ミリ秒: `mwmbl`、`dblp`
  - 1,000 ミリ秒: `bing`、`wikipedia`、`stackexchange`、`openalex`、`europepmc`、`qiita`
  - 500 ミリ秒: `github`、`mdn`、`zenn`、`hackernews`、`egov_laws`
  - 200 ミリ秒: `yahoo_jp`
- 回数の上限: `brave` は 60 秒に 5 回、`google` は 60 秒に 4 回、`startpage` は 60 秒に 3 回、`yahoo_jp` は 10 秒に 10 回、`qiita` は 1 時間に 45 回。
- `yahoo_jp` への問い合わせが直近の 5 分で 30 回に達したら、2 本目の検索を出さない（D-018、D-019）。6 分で約 90 回問い合わせたときに 429 が返ったため、その 3 分の 1 ほどに抑える。

- 同じサイトへの要求は、開いている接続を使い回す。断られたら、その接続を閉じる。
- Brave の中継リンクは、1 本の接続で 1 つずつ読む。断られたら Brave を休止に入れる。

### 層 4: 短時間クエリ結果キャッシュ（10分 TTL）
- `engine|lang|time_range|query` をキーに、正常取得した生結果を10分間 SQLite にキャッシュする。
- エージェントや利用者が短時間に同一クエリを再実行しても外部へ通信を飛ばさない（`--no-cache` で読み出しのみバイパス可能、サーキットブレーカーは常に有効）。

## 3. Startpage の扱い

`startpage` は、Anubis の計算課題を解いて結果を受け取る。計算課題は人の確認ではなく、要求 1 回ごとに計算の手間を求める仕組みなので、解いて進むと決めた（D-013）。次の線は越えない。

- 難易度 4 までの課題だけを解く。それより難しい課題が出たら `blocked` として退く。
- CAPTCHA が出たら `blocked` として休止に入る。
- 60 秒に 3 回を超えて問い合わせない。
