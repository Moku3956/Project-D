# アーキテクチャ

## 概要

MokuDBは、SQLがパースされてからディスクに書き込まれるまでの全工程を可視化するために、スクラッチで実装しているDBMSである。DBMSの構造はパイプラインそのものなので、Clean Architecture・DDDのような層分割ではなく、**処理の役割（コンポーネント）で分割し、コンポーネント間をインターフェースで結合する**方針を採用している（ヘキサゴナルアーキテクチャと同じ考え方）。

---

## データフロー

```
SQL文字列 → sql/（lex → parse → plan）→ executor/ → storage/
                                      ↗
                                 catalog/
```

依存関係を境界の種類(直接依存かインターフェース越しの依存)まで含めて図示すると以下のようになる。

```mermaid
flowchart LR
    SQL[SQL文字列]

    subgraph interp[SQL解釈]
        direction LR
        Lexer[sql/lexer]
        Parser[sql/parser]
        Planner[sql/planner]
        Lexer --> Parser --> Planner
    end

    Executor[executor]
    Txn[txn]
    Infra[infrastructure]
    Storage[storage]
    Catalog[catalog]

    SQL --> Lexer
    Planner -.->|catalogReader| Catalog
    Planner --> Executor
    Executor -.->|txnController| Txn
    Executor -.->|TableRepository| Infra
    Infra --> Storage
```

- 実線（`→`）: 直接依存。
- 点線（`-.->`）: インターフェース越しの依存。

---

## コードマップ

リポジトリルートのパッケージがMokuDB本体（コア）で、`db-internal-app/`がそれを使うアプリケーション。

### MokuDB コア

| ディレクトリ | 役割 |
|---|---|
| `types/` | 全コンポーネントが共有する型のみを置く（`Value` / `Row` / `Column` / `Schema`）。ロジックは持たない |
| `catalog/` | テーブルのスキーマ管理。起動時に`catalog.json`をメモリへ読み込み、DDL実行時にファイルへ書き戻す |
| `sql/lexer/` | 字句解析（SQL文字列 → トークン列） |
| `sql/parser/` | 構文解析（トークン列 → AST）。構文エラーはここで検出する |
| `sql/ast/` | ASTのノード型定義のみ |
| `sql/planner/` | AST → プランツリー。`WHERE`がPKの等価条件ならIndexScanを選ぶ、など実行方針の決定もここで行う |
| `executor/` | プランツリーをVolcano（Iterator）モデルで実行する。`TableRepository`・`txnController`インターフェースの定義もここに置く |
| `txn/` | トランザクション管理。テーブル単位の`RWMutex`ロックとWAL連携を担う |
| `storage/page/` | ページフォーマット（スロット配列＋セルデータ）とディスクI/O |
| `storage/btree/` | B+Tree実装。全テーブルの行を1つのB+Treeファイルに格納する（キーに`tableID`を含む複合キー方式） |
| `storage/buffer/` | バッファプール（LRU、No-Steal） |
| `storage/wal/` | Write-Ahead Log（Redoのみ、No-Force） |
| `infrastructure/` | `executor.TableRepository`をB+Treeで実装する層。executorとstorageを接着する |
| `client/` | 外部のGoプログラムがMokuDBを使うための公開API。`executor`/`planner`/`txn`などの内部パッケージは公開しない |
| `api/` | MokuDB単体のHTTPハンドラ（`POST /query`、`GET /health`） |
| `cmd/server/` | 上記`api/`のエントリポイント |

### アプリケーション

| ディレクトリ | 役割 |
|---|---|
| `db-internal-app/` | MokuDBをバックエンドに、SQL実行の内部動作（lexからstorage書き込みまで）をブラウザでリアルタイムに可視化する学習サイト。AWS上のstaging/production環境にCI/CDでデプロイ済み（`db-internal-app/internal/api/`がHTTPハンドラ、`db-internal-app/internal/dbsession/`がブラウザセッションごとのDBインスタンス管理、`db-internal-app/frontend/`がReactフロントエンド） |

### その他

| ディレクトリ | 役割 |
|---|---|
| `docs/` | 設計ドキュメント一式（ADRディレクトリ、本ファイル、`storage.md`、`deployment.md`、`spec.md`、AWS構成図） |
| `terraform/` | staging/production AWS環境のIaC |

---

## 横断的関心事・不変条件

コードを読むだけでは分かりにくい、意図的な制約・設計判断を挙げる。

- **1トランザクション=1HTTPリクエスト**: `executor.Engine.Execute`はSELECT/INSERT/UPDATE/DELETEを1文ごとに`Begin → ロック → 実行 → Commit/Rollback`で自動的に包む。HTTPがステートレスなため、リクエストをまたぐ明示的トランザクションはサポートしていない。
- **SQL文としての`BEGIN`/`COMMIT`/`ROLLBACK`はno-op**: パース・実行はできるが何もしない。実際に動く明示的・複数文トランザクションは、Goプログラムから`client.DB.Begin()` / `client.Tx.Commit()` / `Rollback()`を呼ぶ経路のみで提供される（SQL文としては打てない）。
- **No-Steal / No-Force**（`txn/docs/spec.md`、`storage/wal/docs/spec.md`参照）: 未コミットのdirtyページはディスクに書かない（No-Steal、Undoが不要になる）。コミット時にページを強制的にディスクへ書かない（No-Force、クラッシュ後にRedoが必要になる）。
- **PRIMARY KEYは単一カラムのみ**: 複合主キー（複数カラムの組み合わせ）は未対応（issue #14）。
- **IndexScanはPKの等価条件に対するSELECTのみ**: JOIN・UPDATE・DELETEはPK条件があっても常に全件スキャンにフォールバックする（既知のギャップ、未修正）。
- **学習サイトではバッファプールを無効化する**: `db-internal-app`からは全アクセスをそのままディスクI/Oにして、ノードアクセスの可視化を優先する。
- **ページ削除は空き領域を回収しない**: `DeleteCell`は論理削除のみで、物理的な空き領域はページ再構築まで回収されない（issue #22）。

---

## 設計上の選択（採用しなかった選択肢）

| 項目 | 却下した選択肢 | 理由 |
|------|--------------|------|
| アーキテクチャ | Clean Architecture + DDD | DBMSはパイプライン構造であり、DDDのドメインモデルが活きる場面がない。コンポーネント分割＋境界インターフェースで十分 |
| 可視化のプロトコル | WebSocket | SQL処理はミリ秒単位で完了するためストリーミング不要。1リクエストで全ステップをまとめて返すREST APIで十分 |
| 可視化イベントの配置 | `sql/`や`executor/`に直接埋め込む | DBコアと可視化を混在させると責務が不明確になるため、`db-internal-app/`側に分離 |
| ストレージの配置 | `infrastructure/`に統合 | ストレージエンジン自体がこのプロジェクトのコア製品であるため、`storage/`として独立させた |

---

## 各コンポーネントのより詳しい設計

`storage/`, `catalog/`, `txn/`, `executor/`, `types/`, `sql/`配下は、それぞれのディレクトリに`docs/spec.md`（`sql/`は`sql/docs/*.md`）を持つ。「なぜその設計にしたか」の詳細はそちらが一次情報源であり、挙動がコードから読み取りにくい・バグに見える場合は、まず対応する`spec.md`を確認する。
