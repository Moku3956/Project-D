# 0005. 既存AWSリソースはrecreateせずterraform importで取り込む

## Status

Accepted

## Context

staging/production環境のAWSリソース（VPC, EC2, S3, CloudFront, IAM, Route53, ACMなど）は、これまで手動でAWSコンソールから構築してきた。これをTerraformでコード化（IaC化）する際、大きく2つの方針があった。

1. 今動いているリソースをいったん全て削除し、Terraformコードから新規に作り直す
2. 今動いているリソースはそのまま残し、`terraform import`で既存リソースをTerraformのstateに取り込む

## Decision

方針2（`terraform import`での取り込み）を採用する。

本番で実際にユーザーがアクセスできる状態のドメイン・CloudFront・EC2などを一度壊して作り直すのはダウンタイムと失敗リスクが大きい。既存リソースをそのまま使い、「`import`→HCLを書く→`terraform plan`で差分ゼロを確認→初めて`apply`する」という手順を徹底することで、実際のインフラに触れずに安全にコード化できる。

`aws_default_route_table`のように`import`非対応のリソースタイプに当たった場合は、代替のリソースタイプ（`aws_route_table`）に切り替えるか、管理対象から意図的に外す（例: `aws_main_route_table_association`はそもそも実態を変更しないため管理しない）ことで対応する。

## Consequences

- 既存の本番環境に対して無停止でIaC化を完了できた（EC2インスタンスタイプの変更など、意図した変更のみ短時間のダウンタイムを伴う）。
- 一方で、`import`前に実際のリソース設定（タグ・ポリシー等）をAWS CLIで1つずつ確認してHCLに反映する必要があり、ゼロから作るより手順は多い。HCLとAWS上の実態が1つでもずれていると`plan`が意図しない差分（最悪の場合destroy&recreate）を示すため、`apply`前に必ず差分の内容を確認する運用とした。
