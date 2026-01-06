# Event-Driven Architecture Fan-Out Pattern

## 構成概要

S3へのファイルアップロードをトリガーに、SNS/SQS経由でファンアウトしてDynamoDBとS3に並列処理を行う構成です。

```
S3 (Source) → SNS Topic → SQS Queues → Lambda Functions
                    ↓
                ┌─────────┬─────────┐
                │         │         │
              SQS     SQS       SQS
            (Dynamo)  (S3)    (Future)
                │         │         │
            Lambda    Lambda    Lambda
           (Dynamo)   (S3)    (Future)
                │         │
           DynamoDB   S3 (Output)
```

![構成図](ファンアウト構成-S3-DynamoDB.jpg)

## 既存コードの問題点

1. **メッセージ形式の不一致**: SNSからのメッセージ形式とLambda関数の期待する形式が異なっていた
2. **インフラ設定の不備**: S3からSNSへのトリガー設定や権限設定が不完全
3. **エラーハンドリング不足**: 失敗時の処理が不十分

## デプロイ手順

### 1. Terraformによるデプロイ

```bash
# 初期化
terraform init

# 実行計画の確認
terraform plan

# デプロイ
terraform apply
```

### 2. Lambda関数のコードを更新（必要に応じて）

既存のPythonファイルを使用する場合：

```bash
# DynamoDB Lambda関数
zip dynamo-lambda.zip dynamo_lambda.py
aws lambda update-function-code \
  --function-name dynamo-fanout-function \
  --zip-file fileb://dynamo-lambda.zip

# S3 Lambda関数
zip s3-lambda.zip s3_lambda.py
aws lambda update-function-code \
  --function-name s3-fanout-function \
  --zip-file fileb://s3-lambda.zip
```

### 3. テスト

ソースS3バケットにファイルをアップロード：

```bash
aws s3 cp test-file.txt s3://your-source-bucket-name/
```

## 修正されたLambda関数

本リポジトリに含まれるLambda関数は正しいメッセージ形式に対応しています：

- SNS → SQS → Lambda の流れで正しいイベント構造を処理
- エラーハンドリングとログ出力を追加
- 環境変数による設定の分離

## 監視とトラブルシューティング

### CloudWatch Logsでの確認

```bash
# DynamoDB Lambda関数のログ
aws logs tail /aws/lambda/dynamo-fanout-function --follow

# S3 Lambda関数のログ
aws logs tail /aws/lambda/s3-fanout-function --follow
```

### よくある問題

1. **権限エラー**: IAMロールの権限設定を確認
2. **メッセージ形式エラー**: SNSメッセージの構造を確認
3. **SQS可視性タイムアウト**: Lambda関数の実行時間と合わせて調整

## 拡張性

新しい処理を追加する場合：
1. 新しいSQSキューを作成
2. SNSトピックに新しいサブスクリプションを追加
3. 新しいLambda関数を作成
4. EventSourceMappingでSQSキューと連携

これにより、既存の処理に影響を与えることなく新機能を追加できます。