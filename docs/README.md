# docs の案内

作業を始める前に [PRINCIPLES.md](PRINCIPLES.md)、[ARCHITECTURE.md](ARCHITECTURE.md)、[ZRAWL_INTEGRATION.md](ZRAWL_INTEGRATION.md) の順に読みます。設計や方針を変えるときは、先に [DECISIONS.md](DECISIONS.md) を確認し、決まっていることを覆す場合は新しい決定番号で追記します。

## 文書一覧

| 文書 | 内容 | 更新タイミング |
|---|---|---|
| [PRINCIPLES.md](PRINCIPLES.md) | 設計の原則、4 つの評価軸、非目標 | 方針が変わったとき |
| [ARCHITECTURE.md](ARCHITECTURE.md) | 検索先、ルーティング、順位付け、失敗の種類、SQLite、モジュール | 構成・モジュール設計を変えたとき |
| [ZRAWL_INTEGRATION.md](ZRAWL_INTEGRATION.md) | `zigxng` と `zrawl` のパイプ契約、JSONL の形、終了コード | インターフェース契約を変えたとき |
| [DECISIONS.md](DECISIONS.md) | 設計判断の記録（D-001〜） | 重要な判断をしたとき |
| [BENCHMARK.md](BENCHMARK.md) | RustXNG と比べた結果と測り方 | 順位や検索先の選び方を変えたとき |
| [ROADMAP.md](ROADMAP.md) | 現在地と、次に考えること | 作業を終えたとき、目標を見直したとき |
| [GOOGLE_ESCALATION.md](GOOGLE_ESCALATION.md) | Chrome を使わない方針と、利用者の IP を守る仕組み | 休止・間隔・キャッシュを変えたとき |

## 記述ルール

- 個人の環境パス、認証情報、API キー、Cookie は文書・ログ・テストに含めない。
- 仕様と実装がずれたら、同じ変更の中で文書も更新する。
