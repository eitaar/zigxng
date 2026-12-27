# 現在地とこれから

手元のリサーチスタックで、RustXNG と RustScrapling を ZigXNG と Zrawl に置き換えるのが目標です。

## 済んだこと（2026-12-27）

- 検索先 23 個、分類と順位付け、控えへの切り替え、SQLite による休止と 10 分のキャッシュ。
- `search`、`check-engines`、`mcp`、RustXNG と互換の `serve`。
- 期間とドメインの指定、失敗と 0 件の区別、同時の検索での間隔の制御。
- `scripts/deploy-local` による配備。RustXNG と RustScrapling も残し、並べて使える。
- 正解の URL を付けた 120 問での RustXNG との比較。結果は [BENCHMARK.md](BENCHMARK.md) にある。

## 次に考えること

- 切り替え: 呼び出す側のスキルと `research-rag` の既定を ZigXNG と Zrawl にする。
- 抜粋の長さ: 検索先が返す抜粋だけを使っているので、本文の長い引用は Zrawl で読む必要がある。
- SQLite FTS5 によるローカル索引と、有料 API への対応。必要になったときに作る。
- Zrawl との共通パッケージ。いまは写しを `scripts/check-shared` で合わせている。
