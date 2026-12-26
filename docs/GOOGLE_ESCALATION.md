# 脱 Chrome 原則と利用者リスク保護設計（Zero-Chrome & Guard Core）

## 1. 脱 Chrome 原則（Zero-Chrome Policy）

ZigXNG は **Chrome / ヘッドレスブラウザを一切起動しない**。

- **理由 1（軽さ・メモリ消費）**: 検索1回のために数百 MiB のブラウザプロセスを回すのは、Zrawl / ZigXNG 共通の3軸（取得率・速さ・軽さ）に反する。
- **理由 2（利用者 IP の保護）**: JS チャレンジや `/sorry/` を無理に突破・連打すると、利用者の回線 IP 全体がフラグ立て・CAPTCHA 化・レート制限されるリスクが高い。
- **実行層の上限**: 純 Zig + `libcurl-impersonate`（TLS/HTTP2/HTTP3 模倣）+ `lexbor` + SQLite 状態管理に限定する。素の HTTP で越えられない壁（Google の `/httpservice/retry/enablejs` や DDG の `anomaly-modal`）は、即座に型付き失敗（`blocked`）として退き、サーキットブレーカーでクールダウンに入れる。

## 2. 利用者リスクを最小化する 4 層防御（`zig-core/src/guard.zig`）

単一の SQLite DB（`$XDG_CACHE_HOME/zigxng/state-v1.sqlite3`、フォールバック `$HOME/.cache/zigxng/state-v1.sqlite3`）で、プロセスをまたいだ保護状態を一元管理する。

### 層 1: 永続サーキットブレーカー ＋ 指数バックオフ
- `rate_limited`（HTTP 429）または `blocked`（403 / チャレンジ画面）を1回でも検知したら、即座にそのエンジンをクールダウンに入れる。
- ブロック時のクールダウン時間：
  - `Retry-After` 指定あり：`30s〜3600s` にクランプして尊重
  - `rate_limited`：`60s → 120s → 240s → 480s → 960s`（上限 `1800s`）
  - `blocked`：`180s → 360s → 720s → 1440s`（上限 `3600s`）
- クールダウン中のエンジンには **1バイトも通信を送らず** `kind=cooldown` を返す（`check-engines` も同様）。

### 層 2: ブロック時のゼロ・リトライ原則
- 429 / 403 / チャレンジ検知に対して自動リトライを一切行わない。健全な他エンジン（Bing / Yahoo! JAPAN / 専門ソース）の結果だけで即座に返す。

### 層 3: エンジン別最小リクエスト間隔（バースト防止）
- 短時間の連打によるレート制限（特に Brave 429）を防ぐため、エンジンごとに最小間隔を強制する：
  - `google`: 5,000ms
  - `brave` / `ddg`: 3,000ms
  - `bing` / `yahoo_jp`: 1,000ms
  - `github`: 500ms
  - `wikipedia`: 300ms

### 層 4: 短時間クエリ結果キャッシュ（10分 TTL）
- `engine|lang|time_range|query` をキーに、正常取得した生結果を10分間 SQLite にキャッシュする。
- エージェントや利用者が短時間に同一クエリを再実行しても外部へ通信を飛ばさない（`--no-cache` で読み出しのみバイパス可能、サーキットブレーカーは常に有効）。

## 3. 上位エンジンの位置づけ

| エンジン | 1リクエスト標準件数 | 脱 Chrome での立ち位置 |
| :--- | :--- | :--- |
| **Bing** | 10件（`ck/a` 展開済み） | 最速（~250ms）・安定の主力 |
| **Brave** | 15〜20件（`div.snippet[data-type="web"]`） | 高鮮度・高密度の主力（3,000ms 間隔＋429 クールダウン厳守） |
| **Yahoo! JAPAN** | 9〜10件（`/RU=` 展開済み） | 日本語クエリ特化の安定主力 |
| **Google** | HTTP 通過時 10件 | JS 壁検知時は即 `blocked` → クールダウンで IP を保護 |
| **Wikipedia / GitHub** | 15件（API 上限はさらに大） | 技術・一次情報補完枠 |
