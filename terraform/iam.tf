# Current account id, used to build resource ARNs instead of hardcoding it.
data "aws_caller_identity" "current" {}

# The operational deploy policy (netzero-deploy), the deploy roles and the
# workload permissions boundary all live in terraform-bootstrap, which an admin
# applies. This config used to create netzero-deploy, which let the deploy role
# rewrite a policy attached to itself. Forget it here without deleting it; the
# bootstrap config now owns it.
removed {
  from = aws_iam_policy.deploy

  lifecycle {
    destroy = false
  }
}

# Every role this config manages carries the admin-owned boundary. The deploy
# role may only create or edit roles that have it, so whatever a deploy writes
# into these roles can never exceed what the Lambdas and scheduler need.
locals {
  workload_boundary_arn = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:policy/netzero-workload-boundary"
}

# IAM role for Lambda functions
resource "aws_iam_role" "lambda_role" {
  name                 = "netzero-lambda-role"
  permissions_boundary = local.workload_boundary_arn

  lifecycle {
    ignore_changes = [name]
  }

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Action = "sts:AssumeRole"
        Effect = "Allow"
        Principal = {
          Service = "lambda.amazonaws.com"
        }
      }
    ]
  })
}

resource "aws_iam_role_policy_attachment" "lambda_basic" {
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
  role       = aws_iam_role.lambda_role.name
}

# Allow the Lambdas to read the NetZero API key (SSM SecureString) at runtime,
# including KMS decryption via the SSM service.
resource "aws_iam_role_policy" "lambda_ssm_read" {
  name = "netzero-lambda-ssm-read"
  role = aws_iam_role.lambda_role.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = "ssm:GetParameter"
        Resource = "arn:aws:ssm:us-east-1:${data.aws_caller_identity.current.account_id}:parameter${var.api_key_param_name}"
      },
      {
        Effect   = "Allow"
        Action   = "kms:Decrypt"
        Resource = "*"
        Condition = {
          StringEquals = {
            "kms:ViaService" = "ssm.us-east-1.amazonaws.com"
          }
        }
      }
    ]
  })
}

# IAM role for EventBridge Scheduler to invoke Lambda
resource "aws_iam_role" "scheduler_role" {
  name                 = "netzero-scheduler-role"
  permissions_boundary = local.workload_boundary_arn

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Action = "sts:AssumeRole"
        Effect = "Allow"
        Principal = {
          Service = "scheduler.amazonaws.com"
        }
      }
    ]
  })
}

resource "aws_iam_role_policy" "scheduler_invoke_lambda" {
  name = "netzero-scheduler-invoke-lambda"
  role = aws_iam_role.scheduler_role.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = "lambda:InvokeFunction"
        Resource = [
          aws_lambda_function.morning_config.arn,
          aws_lambda_function.evening_config.arn
        ]
      },
      {
        Effect   = "Allow"
        Action   = "sqs:SendMessage"
        Resource = aws_sqs_queue.scheduler_dlq.arn
      }
    ]
  })
}
