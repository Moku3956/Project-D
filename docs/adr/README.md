# ADR（Architecture Decision Record）

設計上の重要な決定を記録する場所。「何を決めたか」だけでなく「当時どういう選択肢があり、なぜそれを選んだか」を残す。コードやPRの差分だけでは失われる情報（検討した代替案、却下した理由）を残すことが目的。

## いつ書くか

以下のような、後から「なぜこうなっているんだっけ」と聞かれそうな決定をしたとき。

- 複数の実装方針で迷い、どれかを選んだとき
- 一度採用した方針を変更したとき（古いADRは残したまま、新しいADRで上書きする）
- 「あえてやらないことにした」という判断をしたとき

逆に、設計方針から素直に導かれる実装の詳細（関数名・内部ロジックの細部など）はADRにしない。各パッケージの`docs/spec.md`に書く。

## ルール

- ファイル名: `NNNN-短い説明.md`（`NNNN`は4桁の連番、既存の最大値+1）
- 一度書いたADRの本文は基本的に編集しない。方針が変わったら新しいADRを作り、古い方のStatusを`Superseded by NNNN`に変更する
- `docs/architecture.md`の「設計上の選択」セクションには要約だけを置き、詳細はADR本体にリンクする

## テンプレート

[template.md](template.md)を元に新しいADRを作る。

## 一覧

| # | タイトル | Status |
|---|---|---|
| [0001](0001-component-split-architecture.md) | コンポーネント分割＋境界インターフェースを採用する | Accepted |
| [0002](0002-visualization-protocol-rest.md) | 可視化データの配信にRESTを使う（WebSocketは不採用） | Accepted |
| [0003](0003-visualization-events-separate-from-core.md) | 可視化のイベント捕捉をDBコアから分離する | Accepted |
| [0004](0004-storage-as-top-level-package.md) | storageをinfrastructureから独立したトップレベルパッケージにする | Accepted |
| [0005](0005-terraform-import-existing-resources.md) | 既存AWSリソースはrecreateせずterraform importで取り込む | Accepted |
| [0006](0006-interface-only-when-multiple-implementations-needed.md) | インターフェースは複数実装が必要な境界にのみ定義する | Accepted |
