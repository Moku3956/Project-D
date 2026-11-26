# アーキテクチャ

## 概要

MokuDBは、SQLのパースからディスクへの書き込みまでの全工程を可視化するために、スクラッチで実装したDBMSである。DBMSの構造はパイプラインそのものなので、Clean Architecture・DDDのような層分割ではなく、処理の役割ごとにコンポーネントを分割し、コンポーネント間をインターフェースで結合する方針を採用している。この判断の詳細はADR 0001を参照。

---

## データの流れ

SQLが実行されるとき、データはこの順に流れる。

```
SQL文字列 → sql/（lex → parse → plan）→ executor/ → storage/
                                      ↗
                                 catalog/
```

## 依存関係

データの流れと、コードの依存（どのパッケージがどのパッケージをimportしているか）は方向が違う。例えば`executor`は`sql/planner`をimportしているので、依存の矢印はデータの流れと同じ向きになる。一方`infrastructure`や`catalog`は、`executor`や`sql/planner`を一切importしていない。これらは`executor`・`sql/planner`が自分で定義したインターフェースを実装するだけで、結びつけているのは構築する側の`client`パッケージだけである。

```mermaid
flowchart LR
    subgraph interp[SQL解釈]
        Lexer[sql/lexer]
        Parser[sql/parser]
        Planner[sql/planner]
    end

    Executor[executor]
    Txn[txn]
    Infra[infrastructure]
    Storage[storage]
    Catalog[catalog]

    Executor --> interp
    Planner -.->|catalogReader| Catalog
    Executor -.->|txnController| Txn
    Executor -.->|TableRepository| Infra
    Infra --> Storage
```

- 実線（`→`）: 具体型への直接依存
- 点線（`-.->`）: インターフェース越しの依存。矢印の出発側がインターフェースを定義する

---

## コードマップ

リポジトリルートのパッケージがMokuDB本体で、`db-internal-app/`がそれを使うアプリケーション。

### MokuDB 本体

| ディレクトリ | 役割 |
|---|---|
| `types/` | 全コンポーネントが共有する型だけを置く。`Value`・`Row`・`Column`・`Schema`。ロジックは持たない |
| `catalog/` | テーブルのスキーマ管理。起動時に`catalog.json`をメモリへ読み込み、DDL実行時にファイルへ書き戻す |
| `sql/lexer/` | 字句解析。SQL文字列をトークン列に変換する |
| `sql/parser/` | 構文解析。トークン列をASTに変換する。構文エラーはここで検出する |
| `sql/ast/` | ASTのノード型定義だけを置く |
| `sql/planner/` | ASTをプランツリーに変換する。`WHERE`がPKの等価条件ならIndexScanを選ぶなど、実行方針もここで決める |
| `executor/` | プランツリーをVolcano（Iterator）モデルで実行する。`TableRepository`・`txnController`インターフェースの定義もここに置く |
| `txn/` | トランザクション管理。テーブル単位の`RWMutex`ロックとWAL連携を担う |
| `storage/page/` | ページフォーマットとディスクI/O |
| `storage/btree/` | B+Tree実装。全テーブルの行を1つのB+Treeファイルに格納する |
| `storage/buffer/` | バッファプール。LRU、No-Steal |
| `storage/wal/` | Write-Ahead Log。Redoのみ、No-Force |
| `infrastructure/` | `executor.TableRepository`をB+Treeで実装する層。executorとstorageをつなぐ |
| `client/` | 外部のGoプログラムがMokuDBを使うための公開API。`executor`・`planner`・`txn`などの内部パッケージは公開しない |
| `api/` | MokuDB単体のHTTPハンドラ。`POST /query`、`GET /health` |
| `cmd/server/` | 上記`api/`のエントリポイント |

### アプリケーション

| ディレクトリ | 役割 |
|---|---|
| `db-internal-app/` | MokuDBをバックエンドに、SQL実行の内部動作をブラウザでリアルタイムに可視化する学習サイト。AWSのstaging/production環境にCI/CDでデプロイ済み |

### その他

| ディレクトリ | 役割 |
|---|---|
| `docs/` | 設計ドキュメント一式。ADRディレクトリ、本ファイル、`storage.md`、`deployment.md`、`spec.md`、AWS構成図を含む |
| `terraform/` | staging/production AWS環境のIaC |

---

## 横断的関心事・不変条件

コードを読むだけでは分かりにくい、意図的な制約を挙げる。

- **1トランザクション=1HTTPリクエスト**: `executor.Engine.Execute`はSELECT/INSERT/UPDATE/DELETEを1文ごとに`Begin → ロック → 実行 → Commit/Rollback`で自動的に包む。HTTPはステートレスなので、リクエストをまたぐ明示的トランザクションはサポートしていない。
  
- **SQL文としての`BEGIN`/`COMMIT`/`ROLLBACK`はno-op**: パース・実行はできるが何もしない。実際に動く明示的トランザクションは、Goプログラムから`client.DB.Begin()`・`client.Tx.Commit()`・`Rollback()`を呼ぶ経路だけで提供される。SQL文としては打てない。
  
- **No-Steal / No-Force**: 未コミットのdirtyページはディスクに書かない。No-Stealと呼ぶ。Undoが不要になる。コミット時にページを強制的にディスクへ書くこともしない。No-Forceと呼ぶ。クラッシュ後にRedoが必要になる。詳細は`txn/docs/spec.md`と`storage/wal/docs/spec.md`を参照。
  
- **PRIMARY KEYは単一カラムのみ**: 複数カラムからなる複合主キーは未対応。issue #14。
  
- **IndexScanはPKの等価条件に対するSELECTのみ**: JOIN・UPDATE・DELETEはPK条件があっても常に全件スキャンにフォールバックする。既知のギャップで、まだ修正していない。
  
- **学習サイトではバッファプールを無効化する**: `db-internal-app`からは全アクセスをそのままディスクI/Oにして、ノードアクセスの可視化を優先する。
  
- **ページ削除は空き領域を回収しない**: `DeleteCell`は論理削除のみで、物理的な空き領域はページ再構築まで回収されない。issue #22。

---

## 設計上の選択

| 項目 | 却下した選択肢 | 理由 |
|------|--------------|------|
| アーキテクチャ | Clean Architecture + DDD | DBMSはパイプライン構造であり、DDDのドメインモデルが活きる場面がない。コンポーネント分割＋境界インターフェースで十分 |
| 可視化のプロトコル | WebSocket | SQL処理はミリ秒単位で完了するためストリーミング不要。1リクエストで全ステップをまとめて返すREST APIで十分 |
| 可視化イベントの配置 | `sql/`や`executor/`に直接埋め込む | DBコアと可視化を混在させると責務が不明確になる。`db-internal-app/`側に分離した |
| ストレージの配置 | `infrastructure/`に統合 | ストレージエンジン自体がこのプロジェクトのコア製品である。`storage/`として独立させた |

---

## 各コンポーネントのより詳しい設計

`storage/`・`catalog/`・`txn/`・`executor/`・`types/`・`sql/`配下は、それぞれ`docs/spec.md`を持つ。`sql/`だけは`sql/docs/*.md`に分かれている。なぜその設計にしたかはspec.mdに書かれている。挙動がコードから読み取りにくいときは、まず対応するspec.mdを確認する。
