# docs の案内

作業を始める前に [PRINCIPLES.md](PRINCIPLES.md)、[ARCHITECTURE.md](ARCHITECTURE.md)、[ZRAWL_INTEGRATION.md](ZRAWL_INTEGRATION.md) の順に読みます。設計や方針を変えるときは、先に [DECISIONS.md](DECISIONS.md) を確認し、決まっていることを覆す場合は新しい決定番号で追記します。

## 文書一覧

| 文書 | 内容 | 更新タイミング |
|---|---|---|
| [PRINCIPLES.md](PRINCIPLES.md) | 設計の原則、4 つの評価軸、非目標 | 方針が変わったとき |
| [ARCHITECTURE.md](ARCHITECTURE.md) | Tier 構成、ルーティング、RRF、型付き失敗、SQLite キャッシュ、Zrawl との共有基盤 | 構成・モジュール設計を変えたとき |
| [ZRAWL_INTEGRATION.md](ZRAWL_INTEGRATION.md) | `zigxng` × `zrawl` の JSONL/パイプ契約、MCP 統合仕様、トークン予算制御 | インターフェース契約を変えたとき |
| [DECISIONS.md](DECISIONS.md) | 設計判断の記録（D-001〜） | 重要な判断をしたとき |
| [ROADMAP.md](ROADMAP.md) | フェーズ別の実装計画とベンチマーク合格ライン | フェーズ完了・目標見直し時 |

## 記述ルール

- 個人の環境パス、認証情報、API キー、Cookie は文書・ログ・テストに含めない。
- 仕様と実装がずれたら、同じ変更の中で文書も更新する。
