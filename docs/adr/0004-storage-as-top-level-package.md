# 0004. storageをinfrastructureから独立したトップレベルパッケージにする

## Status

Accepted

## Context

`executor.TableRepository`インターフェースの実装（B+Tree・WAL・バッファプールなどストレージエンジンの実体）を、他の実装詳細と同様に`infrastructure/`配下にまとめるか、`storage/`として独立したトップレベルパッケージにするかを検討した。

## Decision

`infrastructure/`には`executor.TableRepository`を実装する接着層（`BTreeRepository`）だけを置き、B+Tree・ページ・バッファプール・WALの実装本体は`storage/`という独立したトップレベルパッケージにする。

ストレージエンジンの実装自体がこのプロジェクトの目的（DBの内部動作を可視化すること）における中核的な成果物であり、単なる「外部依存の実装詳細」ではないため、他の付随的なインフラ実装と同列の`infrastructure/`には置かない。

## Consequences

- `storage/`はB+Tree・ページ・バッファプール・WALというストレージエンジン自体の関心に閉じ、`infrastructure/`は「executorが要求するインターフェースをstorageで満たす」という接着の関心に閉じる。責務は分かれるが、依存関係は`infrastructure → storage`の一方向で単純。
