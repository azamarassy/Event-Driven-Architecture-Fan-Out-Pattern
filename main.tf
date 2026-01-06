terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 5.0"
    }
  }
  required_version = ">= 1.3"
}

provider "aws" {
  region = "ap-northeast-1"
}

variable "source_bucket_name" {
  type = string
  default = "example-bucket1"
}

variable "output_bucket_name" {
  type = string
  default = "example-bucket2"
}

# -----------------------------
# S3 バケット
# -----------------------------
resource "aws_s3_bucket" "source_bucket" {
  bucket = var.source_bucket_name
  force_destroy = true
}

resource "aws_s3_bucket" "lambda_output" {
  bucket = var.output_bucket_name
  force_destroy = true
}

# -----------------------------
# DynamoDB テーブル
# -----------------------------
resource "aws_dynamodb_table" "fanout_files" {
  name           = "fanout-files"
  billing_mode   = "PAY_PER_REQUEST"
  hash_key       = "file_name"

  attribute {
    name = "file_name"
    type = "S"
  }

  tags = {
    Name = "fanout-files-table"
  }
}

# -----------------------------
# SNS Topic
# -----------------------------
resource "aws_sns_topic" "fanout_topic" {
  name = "fanout-sns-topic"
}

# -----------------------------
# SQS キュー
# -----------------------------
resource "aws_sqs_queue" "dynamo_queue" {
  name = "fanout-dynamo-queue"
}

resource "aws_sqs_queue" "s3_queue" {
  name = "fanout-s3-queue"
}

# SQS キューポリシー（S3とSNSからのメッセージ送信を許可）
resource "aws_sqs_queue_policy" "dynamo_queue_policy" {
  queue_url = aws_sqs_queue.dynamo_queue.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Principal = { Service = "sns.amazonaws.com" }
        Action = "sqs:SendMessage"
        Resource = aws_sqs_queue.dynamo_queue.arn
        Condition = {
          ArnEquals = {
            "aws:SourceArn" = aws_sns_topic.fanout_topic.arn
          }
        }
      }
    ]
  })
}

resource "aws_sqs_queue_policy" "s3_queue_policy" {
  queue_url = aws_sqs_queue.s3_queue.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Principal = { Service = "sns.amazonaws.com" }
        Action = "sqs:SendMessage"
        Resource = aws_sqs_queue.s3_queue.arn
        Condition = {
          ArnEquals = {
            "aws:SourceArn" = aws_sns_topic.fanout_topic.arn
          }
        }
      }
    ]
  })
}

# -----------------------------
# SNS -> SQS サブスクリプション
# -----------------------------
resource "aws_sns_topic_subscription" "dynamo_sub" {
  topic_arn = aws_sns_topic.fanout_topic.arn
  protocol  = "sqs"
  endpoint  = aws_sqs_queue.dynamo_queue.arn
}

resource "aws_sns_topic_subscription" "s3_sub" {
  topic_arn = aws_sns_topic.fanout_topic.arn
  protocol  = "sqs"
  endpoint  = aws_sqs_queue.s3_queue.arn
}

# SNSトピックポリシー（S3バケットからの通知を許可）
resource "aws_sns_topic_policy" "fanout_topic_policy" {
  arn = aws_sns_topic.fanout_topic.arn

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Principal = { Service = "s3.amazonaws.com" }
        Action = "SNS:Publish"
        Resource = aws_sns_topic.fanout_topic.arn
        Condition = {
          ArnEquals = {
            "aws:SourceArn" = aws_s3_bucket.source_bucket.arn
          }
        }
      }
    ]
  })
}

# -----------------------------
# S3 -> SNS イベント通知
# -----------------------------
resource "aws_s3_bucket_notification" "source_bucket_notification" {
  bucket = aws_s3_bucket.source_bucket.id

  topic {
    topic_arn = aws_sns_topic.fanout_topic.arn
    events    = ["s3:ObjectCreated:*"]
  }

  depends_on = [
    aws_sns_topic_policy.fanout_topic_policy,
    aws_sns_topic_subscription.dynamo_sub,
    aws_sns_topic_subscription.s3_sub,
    aws_sqs_queue_policy.dynamo_queue_policy,
    aws_sqs_queue_policy.s3_queue_policy
  ]
}

# -----------------------------
# IAM ロール & ポリシー
# -----------------------------
resource "aws_iam_role" "lambda_role" {
  name = "fanout-lambda-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action = "sts:AssumeRole"
      Effect = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy" "dynamo_lambda_policy" {
  name = "fanout-dynamo-lambda-policy"
  role = aws_iam_role.lambda_role.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect: "Allow", Action: ["dynamodb:PutItem"], Resource: aws_dynamodb_table.fanout_files.arn },
      { Effect: "Allow", Action: ["logs:CreateLogGroup","logs:CreateLogStream","logs:PutLogEvents"], Resource: "*" }
    ]
  })
}

resource "aws_iam_role_policy" "s3_lambda_policy" {
  name = "fanout-s3-lambda-policy"
  role = aws_iam_role.lambda_role.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect: "Allow", Action: ["s3:PutObject"], Resource: "${aws_s3_bucket.lambda_output.arn}/*" },
      { Effect: "Allow", Action: ["logs:CreateLogGroup","logs:CreateLogStream","logs:PutLogEvents"], Resource: "*" }
    ]
  })
}

# SQS権限をLambda実行ロールに追加
resource "aws_iam_role_policy" "lambda_sqs_policy" {
  name = "fanout-lambda-sqs-policy"
  role = aws_iam_role.lambda_role.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "sqs:ReceiveMessage",
          "sqs:DeleteMessage",
          "sqs:GetQueueAttributes"
        ]
        Resource = [
          aws_sqs_queue.dynamo_queue.arn,
          aws_sqs_queue.s3_queue.arn
        ]
      }
    ]
  })
}

# -----------------------------
# Python コードを local_file で作成
# -----------------------------
resource "local_file" "dynamo_lambda_py" {
  filename = "${path.module}/dynamo_lambda.py"
  content  = <<-EOT
    import json
    import boto3
    import os

    DYNAMO_TABLE = os.environ.get("DYNAMO_TABLE", "fanout-files")
    dynamodb = boto3.resource("dynamodb")
    table = dynamodb.Table(DYNAMO_TABLE)

    def lambda_handler(event, context):
        print(f"Received event: {json.dumps(event)}")
        
        for record in event["Records"]:
            try:
                sns_message = json.loads(record["body"])
                message = json.loads(sns_message["Message"])
                
                for s3_record in message["Records"]:
                    bucket = s3_record["s3"]["bucket"]["name"]
                    key = s3_record["s3"]["object"]["key"]
                    
                    print(f"Processing file: bucket={bucket}, key={key}")
                    
                    table.put_item(Item={"file_name": key, "bucket": bucket})
                    print(f"DynamoDB put_item succeeded for key={key}")
                    
            except Exception as e:
                print(f"Error processing record: {e}")
                raise e
        
        return {"statusCode": 200, "body": "Processing completed"}
  EOT
}

resource "local_file" "s3_lambda_py" {
  filename = "${path.module}/s3_lambda.py"
  content  = <<-EOT
    import json
    import boto3
    import os

    OUTPUT_BUCKET = os.environ.get("OUTPUT_BUCKET", "fanout-output-bucket-example")
    s3 = boto3.client("s3")

    def lambda_handler(event, context):
        print(f"Received event: {json.dumps(event)}")
        
        for record in event["Records"]:
            try:
                sns_message = json.loads(record["body"])
                message = json.loads(sns_message["Message"])
                
                for s3_record in message["Records"]:
                    bucket = s3_record["s3"]["bucket"]["name"]
                    key = s3_record["s3"]["object"]["key"]
                    
                    print(f"Processing file: bucket={bucket}, key={key}")
                    
                    output_data = {"source_bucket": bucket, "source_key": key}
                    s3.put_object(
                        Bucket=OUTPUT_BUCKET, 
                        Key=f"processed/{key}.json", 
                        Body=json.dumps(output_data),
                        ContentType="application/json"
                    )
                    print(f"S3 put_object succeeded for {OUTPUT_BUCKET}/processed/{key}.json")
                    
            except Exception as e:
                print(f"Error processing record: {e}")
                raise e
        
        return {"statusCode": 200, "body": "Processing completed"}
  EOT
}

# -----------------------------
# Lambda Function (inline ZIP)
# -----------------------------
data "archive_file" "dynamo_zip" {
  type        = "zip"
  source_file = local_file.dynamo_lambda_py.filename
  output_path = "${path.module}/dynamo_lambda.zip"
}

data "archive_file" "s3_zip" {
  type        = "zip"
  source_file = local_file.s3_lambda_py.filename
  output_path = "${path.module}/s3_lambda.zip"
}

resource "aws_lambda_function" "dynamo_lambda" {
  function_name = "fanout-dynamo-lambda"
  runtime       = "python3.9"
  handler       = "dynamo_lambda.lambda_handler"
  role          = aws_iam_role.lambda_role.arn
  filename      = data.archive_file.dynamo_zip.output_path

  environment {
    variables = { DYNAMO_TABLE = aws_dynamodb_table.fanout_files.name }
  }
}

resource "aws_lambda_function" "s3_lambda" {
  function_name = "fanout-s3-lambda"
  runtime       = "python3.9"
  handler       = "s3_lambda.lambda_handler"
  role          = aws_iam_role.lambda_role.arn
  filename      = data.archive_file.s3_zip.output_path

  environment {
    variables = { OUTPUT_BUCKET = aws_s3_bucket.lambda_output.bucket }
  }
}

# -----------------------------
# SQS Event Source Mapping
# -----------------------------
resource "aws_lambda_event_source_mapping" "dynamo_mapping" {
  event_source_arn = aws_sqs_queue.dynamo_queue.arn
  function_name    = aws_lambda_function.dynamo_lambda.arn
  batch_size       = 10
  enabled          = true
}

resource "aws_lambda_event_source_mapping" "s3_mapping" {
  event_source_arn = aws_sqs_queue.s3_queue.arn
  function_name    = aws_lambda_function.s3_lambda.arn
  batch_size       = 10
  enabled          = true
}
