import json
import boto3
import os

# 環境変数でテーブル名と出力バケット名を設定すると便利
DYNAMO_TABLE = os.environ.get("DYNAMO_TABLE", "fanout-files")
OUTPUT_BUCKET = os.environ.get("OUTPUT_BUCKET", "fanout-output-bucket-example")

dynamodb = boto3.resource("dynamodb")
table = dynamodb.Table(DYNAMO_TABLE)

s3 = boto3.client("s3")

def lambda_handler(event, context):
    """
    SNS -> SQS -> Lambda ファンアウト処理
    S3 にアップロードされたファイル名を DynamoDB に登録
    JSON として別 S3 バケットに保存
    """
    for record in event["Records"]:
        # SQS メッセージの body に SNS メッセージが格納されている
        sns_message = json.loads(record["body"])
        message_str = sns_message["Message"]
        message = json.loads(message_str)

        bucket = message.get("Bucket")
        key = message.get("Key")  # S3 のオブジェクトキー

        if not bucket or not key:
            print("Warning: Bucket or Key not found in message, skipping")
            continue

        print(f"Processing file: bucket={bucket}, key={key}")

        # DynamoDB に登録
        try:
            table.put_item(
                Item={
                    "file_name": key,
                    "bucket": bucket
                }
            )
            print(f"DynamoDB put_item succeeded for key={key}")
        except Exception as e:
            print(f"Error writing to DynamoDB: {e}")

        # S3 に JSON 保存
        try:
            s3.put_object(
                Bucket=OUTPUT_BUCKET,
                Key=f"{key}.json",
                Body=json.dumps({"bucket": bucket, "key": key})
            )
            print(f"S3 put_object succeeded for {OUTPUT_BUCKET}/{key}.json")
        except Exception as e:
            print(f"Error writing to S3: {e}")
