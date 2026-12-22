# Project-D

Project-D は、Go でゼロから作っているデータベース「**MokuDB**」と、それを使ってデータベースの内部を可視化するアプリケーションをまとめたモノレポです。

## 自己紹介

経済学部の3年生です。専攻は経済学ですが、この2〜3年は独学で CS も学んでいます。
データベースが大好きです！
連絡は [メール](mailto:moku3956@icloud.com) からどうぞ。


## MokuDB について

**MokuDB** は、本番環境で使うためではなく、**データベースの内部で何が起きているかを可視化する**ためにゼロから作っているデータベースです。

データベースの本は内容がとても濃く、高度な前提知識を求められるので、読み切るにはかなりの根気が必要です。その大きな理由は、文章だけでは実際に何が起きているかを具体的に思い描けないことだと考えています。そこで、クエリを実行した後にデータベースの内部で起きることを可視化することが大切だと考え、SQL の解析からディスクへの書き込みまでのすべての段階を可視化して体験できるように、Go で MokuDB をゼロから作りました。ゼロから作ったもう1つの理由は、既存の DBMS の内部を細かく読み解くよりも、自分で実装するほうが簡単だと感じたからです。

---

## MokuDB の機能

### 対応している SQL

- **DDL**: `CREATE TABLE`、`DROP TABLE`
- **DML**: `SELECT`、`INSERT`、`UPDATE`、`DELETE`
- **トランザクション**: `BEGIN`、`COMMIT`、`ROLLBACK`
- **データ型**: `INT`、`VARCHAR(n)`、`BOOLEAN`、`NULL`
- **制約**: `PRIMARY KEY`、`NOT NULL`
- **句**: `WHERE`、`INNER JOIN`、`ORDER BY`、`LIMIT`
- **演算子**: 比較演算子、論理演算子、`IS NULL` / `IS NOT NULL`

### ストレージエンジン

- B+Tree によるディスクへの保存
- WAL（Write-Ahead Log）によるクラッシュからの復旧
- LRU のバッファプール
- テーブル単位の並行制御（RWMutex）

---

## アーキテクチャ

MokuDB の内部では、SQL の処理をパイプラインとして実装しています。

```
SQL 文
  → Lexer   : トークン列に分割する
  → Parser  : AST に変換する
  → Planner : プランの木を作る（実行計画もここで選ぶ）
  → Executor: データを読み書きして結果を返す（Volcano モデル）
  → Storage : B+Tree / WAL / バッファプール
```

`sql-monster` のような外部の Go プログラムは、`executor`、`planner`、`txn` などの内部パッケージを直接 import しません。MokuDB は `client` パッケージを通してだけ使います。

```go
db, err := client.Open(dir)
result, err := db.Exec(sql)   // 1文 = 1トランザクションで、自動でコミットする

tx := db.Begin()
result, err := tx.Exec(sql)
err = tx.Commit()             // または tx.Rollback()
```

---

## リポジトリの構成

リポジトリの中心は MokuDB 本体（リポジトリ直下のパッケージ）で、それを使うアプリケーションが並んでいます。

- **MokuDB 本体**（リポジトリ直下のパッケージ）: SQL の実行とデータの永続化を担う。Go のプログラムからは `client` パッケージで使える
- **`db-internal-app/`**: MokuDB をバックエンドに使い、SQL 実行の内部（字句解析からストレージへの書き込みまで）をブラウザでリアルタイムに可視化する学習サイト（設計中）


### ディレクトリ構成

```
├── types/           # 共通の型（Value / Row / Column / Schema）
├── catalog/         # スキーマの管理（catalog.json）
├── sql/             # Lexer / Parser / AST / Planner
├── executor/        # 実行エンジン（Volcano モデル）
├── txn/             # トランザクションの管理（ロック、WAL との連携）
├── storage/         # B+Tree / WAL / バッファプール
├── infrastructure/  # executor の TableRepository を B+Tree で実装する
├── client/          # 外部のプログラム向けの公開 API
├── api/             # HTTP ハンドラ（POST /query、GET /health）
├── cmd/server/      # HTTP サーバーのエントリーポイント
├── db-internal-app/ # MokuDB の内部を可視化するアプリ（設計中）
├── docs/            # 全体の仕様、アーキテクチャ、デプロイの設計
├── terraform/       # AWS（staging / production）の構成
```

---

## セットアップ

### 必要なもの

- Go 1.25 以上
- Node.js と npm（`db-internal-app` のフロントエンドを動かす場合のみ）
- Docker（コンテナで動かす場合のみ）

### 取得とビルド

```bash
git clone https://github.com/Moku3956/Project-D.git
cd Project-D
go build ./...
```

### テスト

```bash
go test ./...          # すべてのテスト
go test ./... -race    # データ競合の検出つき
```

## 使い方

### HTTP サーバーとして動かす

```bash
go run ./cmd/server
```

既定では `:8080` で起動し、実行したディレクトリの `data/` にデータを保存します。起動時に WAL からクラッシュ復旧を行います。

環境変数で設定を変えられます。すべて省略できます。

| 環境変数 | 内容 | 既定値 |
|---|---|---|
| `DB_PATH` | データファイルのパス | `data/mydb.db` |
| `WAL_PATH` | WAL ファイルのパス | `data/mydb.wal` |
| `CATALOG_PATH` | カタログ（スキーマ）ファイルのパス | `data/catalog.json` |
| `ADDR` | 待ち受けるアドレス | `:8080` |

### SQL を実行する

`POST /query` に、JSON で SQL を1文ずつ送ります。1リクエストが1トランザクションです。

```bash
curl -X POST localhost:8080/query \
  -H 'Content-Type: application/json' \
  -d '{"sql": "CREATE TABLE users (id INT PRIMARY KEY, name VARCHAR(50) NOT NULL)"}'

curl -X POST localhost:8080/query \
  -H 'Content-Type: application/json' \
  -d "{\"sql\": \"INSERT INTO users VALUES (1, 'Alice')\"}"

curl -X POST localhost:8080/query \
  -H 'Content-Type: application/json' \
  -d '{"sql": "SELECT * FROM users WHERE id = 1"}'
# {"columns":["id","name"],"rows":[[1,"Alice"]]}
```

エラーのときは `{"error": "..."}` を返します。サーバーが動いているかは `GET /health` で確かめられます。

```bash
curl localhost:8080/health
# {"status":"ok"}
```

### Docker で動かす

```bash
docker build -t mokudb .
docker run -p 8080:8080 mokudb
```

### Go のプログラムから使う

`client` パッケージを使います。`client.Open` に渡したディレクトリにデータを保存します（使い方は「アーキテクチャ」の例を参照）。

### 可視化アプリ（db-internal-app）を動かす

バックエンドとフロントエンドを別々に起動します。

```bash
# バックエンド（リポジトリ直下で実行。:8082 で起動）
go run ./db-internal-app/cmd/server

# フロントエンド（:5173 で起動。/api をバックエンドに転送する）
cd db-internal-app/frontend
npm install
npm run dev
```

ブラウザで http://localhost:5173 を開きます。
