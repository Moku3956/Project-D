# 0003. 可視化のイベント捕捉をDBコアから分離する

## Status

Accepted

## Context

SQL実行の各ステップ（lex, parse, plan, execute, storage書き込み）を可視化イベントとして捕捉する処理を、`sql/`や`executor/`などDBコアのパッケージに直接埋め込むか、`db-internal-app/`側に分離するかを検討した。

## Decision

可視化イベントの捕捉はDBコアのパッケージに埋め込まず、`db-internal-app/`側に分離する。

DBコア（`sql/`, `executor/`, `storage/`など）は可視化の有無に関わらず単体で動作するMokuDBそのものであり、可視化用のイベント発行ロジックを混在させると、コアパッケージの責務が「SQLを実行すること」と「実行過程を外部に通知すること」の2つになってしまい不明確になる。

## Consequences

- MokuDBコアは`db-internal-app`の存在を知らなくてよい（`client`パッケージ経由で使われる他のGoプログラムと同じ扱い）。
- 可視化に必要な情報（各ステップの中間状態など）を、コア側のインターフェースを変えずにどこまで取得できるかは可視化側の実装上の制約になる。
