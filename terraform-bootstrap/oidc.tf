# GitHub Actions OIDC for CI authentication
#
# The deploy workflow assumes short-lived IAM roles via an OIDC token instead of
# long-lived AWS access keys. Everything here lives in the bootstrap config
# because the pipeline must never be able to change its own identity or grants:
# an admin applies this file, never CI.
#
# Two roles, so nothing can write to AWS before the production approval:
#   - netzero-github-actions-plan: read-only, trusted on pushes to main. Used by
#     the plan job, which runs before anyone approves.
#   - netzero-github-actions-oidc: the apply role, trusted only on jobs that run
#     in the "production" environment, i.e. only after the required reviewer
#     approves. (Name kept from the single-role setup so it isn't replaced.)
#
# The apply role can manage the workload roles (netzero-lambda-role,
# netzero-scheduler-role), but only inside the netzero-workload-boundary
# permissions boundary, and it cannot touch either deploy role, the
# netzero-deploy policy, or the boundary itself. So a compromised deploy can't
# grant itself or a new role more than the Lambdas already need.
#
# Apply (admin creds), targeting only these resources so it ignores the
# pre-existing state bucket. Everything here already exists in AWS (the plan
# role, its policy and the boundary were created out-of-band on 2026-12-15 to
# match this file), so the import blocks below adopt it and the apply should
# change nothing but the new state-bucket TLS policy (main.tf) and the
# workload-role scoping in oidc_control_plane, whether or not your local state
# still has the resources:
#
#   cd terraform-bootstrap
#   terraform init
#   terraform apply \
#     -target=aws_iam_openid_connect_provider.github \
#     -target=aws_iam_policy.deploy \
#     -target=aws_iam_policy.workload_boundary \
#     -target=aws_iam_role.github_actions_oidc \
#     -target=aws_iam_role_policy_attachment.oidc_deploy \
#     -target=aws_iam_role_policy.oidc_control_plane \
#     -target=aws_iam_role.github_actions_plan \
#     -target=aws_iam_role_policy.plan_read_only \
#     -target=aws_s3_bucket_policy.terraform_state_tls_only

locals {
  account_id    = "358870220937"
  github_repo   = "vyas0189/powerwall"
  state_bucket  = "netzero-terraform-state-358870220937"
  apply_role    = "netzero-github-actions-oidc"
  plan_role     = "netzero-github-actions-plan"
  boundary_name = "netzero-workload-boundary"

  # The only roles the apply role may create, edit or pass (terraform/iam.tf).
  # Adding a workload role means adding it here and re-applying bootstrap.
  workload_role_arns = [
    "arn:aws:iam::${local.account_id}:role/netzero-lambda-role",
    "arn:aws:iam::${local.account_id}:role/netzero-scheduler-role",
  ]
}

# Adopt resources that already exist in AWS. No-ops once they are in state.
import {
  to = aws_iam_openid_connect_provider.github
  id = "arn:aws:iam::358870220937:oidc-provider/token.actions.githubusercontent.com"
}

import {
  to = aws_iam_role.github_actions_oidc
  id = "netzero-github-actions-oidc"
}

import {
  to = aws_iam_role_policy.oidc_control_plane
  id = "netzero-github-actions-oidc:netzero-control-plane"
}

import {
  to = aws_iam_role_policy_attachment.oidc_deploy
  id = "netzero-github-actions-oidc/arn:aws:iam::358870220937:policy/netzero-deploy"
}

# Previously created by the main config, which let the deploy role rewrite a
# policy attached to itself. The main config now forgets it (removed block in
# terraform/iam.tf) and only this admin-applied config manages it.
import {
  to = aws_iam_policy.deploy
  id = "arn:aws:iam::358870220937:policy/netzero-deploy"
}

# Created out-of-band to match this file when the roles were split.
import {
  to = aws_iam_policy.workload_boundary
  id = "arn:aws:iam::358870220937:policy/netzero-workload-boundary"
}

import {
  to = aws_iam_role.github_actions_plan
  id = "netzero-github-actions-plan"
}

import {
  to = aws_iam_role_policy.plan_read_only
  id = "netzero-github-actions-plan:netzero-plan-read-only"
}

# OIDC identity provider for GitHub Actions.
resource "aws_iam_openid_connect_provider" "github" {
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
  # AWS validates the GitHub OIDC endpoint against its own trust store and no
  # longer enforces this thumbprint, but the argument is still required.
  thumbprint_list = ["6938fd4d98bab03faadb97b34396831e3780aea1"]
}

# ---------------------------------------------------------------------------
# Apply role: only reachable from the approved "production" environment.
# ---------------------------------------------------------------------------

resource "aws_iam_role" "github_actions_oidc" {
  name = local.apply_role

  # The sub claim of a job that declares `environment: production` is
  # repo:<repo>:environment:production. Required reviewers on that environment
  # must approve before the job, and so this role, can run.
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow"
        Action    = "sts:AssumeRoleWithWebIdentity"
        Principal = { Federated = aws_iam_openid_connect_provider.github.arn }
        Condition = {
          StringEquals = {
            "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
            "token.actions.githubusercontent.com:sub" = "repo:${local.github_repo}:environment:production"
          }
        }
      }
    ]
  })
}

# Operational/data-plane permissions for deploys (Lambda, Scheduler, SNS, SQS,
# CloudWatch, Logs), scoped to netzero-* resources.
resource "aws_iam_policy" "deploy" {
  name        = "netzero-deploy"
  description = "Operational deploy permissions for netzero infrastructure (Lambda, Scheduler, SNS, SQS, CloudWatch, Logs)."

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "lambda:CreateFunction",
          "lambda:UpdateFunctionCode",
          "lambda:UpdateFunctionConfiguration",
          "lambda:GetFunction",
          "lambda:AddPermission",
          "lambda:RemovePermission",
          "lambda:ListVersionsByFunction",
          "lambda:GetFunctionCodeSigningConfig",
          "lambda:GetPolicy"
        ]
        Resource = "arn:aws:lambda:us-east-1:${local.account_id}:function:netzero-*"
      },
      {
        Effect   = "Allow"
        Action   = ["scheduler:CreateSchedule", "scheduler:DeleteSchedule", "scheduler:GetSchedule", "scheduler:UpdateSchedule"]
        Resource = "arn:aws:scheduler:us-east-1:${local.account_id}:schedule/default/netzero-*"
      },
      {
        Effect = "Allow"
        Action = [
          "sns:CreateTopic",
          "sns:DeleteTopic",
          "sns:GetTopicAttributes",
          "sns:SetTopicAttributes",
          "sns:Subscribe",
          "sns:Unsubscribe",
          "sns:ListSubscriptionsByTopic",
          "sns:GetSubscriptionAttributes",
          "sns:ListTagsForResource",
          "sns:TagResource",
          "sns:UntagResource"
        ]
        Resource = "arn:aws:sns:us-east-1:${local.account_id}:netzero-*"
      },
      {
        Effect = "Allow"
        Action = [
          "sqs:CreateQueue",
          "sqs:DeleteQueue",
          "sqs:GetQueueAttributes",
          "sqs:SetQueueAttributes",
          "sqs:GetQueueUrl",
          "sqs:ListQueueTags",
          "sqs:TagQueue",
          "sqs:UntagQueue"
        ]
        Resource = "arn:aws:sqs:us-east-1:${local.account_id}:netzero-*"
      },
      {
        Effect = "Allow"
        Action = [
          "cloudwatch:PutMetricAlarm",
          "cloudwatch:DeleteAlarms",
          "cloudwatch:DescribeAlarms",
          "cloudwatch:ListTagsForResource",
          "cloudwatch:TagResource",
          "cloudwatch:UntagResource"
        ]
        Resource = "arn:aws:cloudwatch:us-east-1:${local.account_id}:alarm:netzero-*"
      },
      {
        Effect = "Allow"
        Action = [
          "logs:CreateLogGroup",
          "logs:DeleteLogGroup",
          "logs:PutRetentionPolicy",
          "logs:DeleteRetentionPolicy",
          "logs:ListTagsForResource",
          "logs:TagResource",
          "logs:UntagResource"
        ]
        Resource = "arn:aws:logs:us-east-1:${local.account_id}:log-group:/aws/lambda/netzero-*"
      },
      {
        # DescribeLogGroups is a list action with no resource-level scoping.
        Effect   = "Allow"
        Action   = "logs:DescribeLogGroups"
        Resource = "*"
      }
    ]
  })
}

resource "aws_iam_role_policy_attachment" "oidc_deploy" {
  role       = aws_iam_role.github_actions_oidc.name
  policy_arn = aws_iam_policy.deploy.arn
}

# Ceiling for every role the apply role creates or edits. A boundary never
# grants anything; a role's effective permissions are its policies intersected
# with this. It covers exactly what the workload roles use: the Lambdas write
# their logs and read the API key, and the scheduler invokes the Lambdas and
# dead-letters to SQS.
resource "aws_iam_policy" "workload_boundary" {
  name        = local.boundary_name
  description = "Permissions boundary for netzero workload roles created or edited by the deploy pipeline."

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "LambdaLogs"
        Effect = "Allow"
        Action = ["logs:CreateLogGroup", "logs:CreateLogStream", "logs:PutLogEvents"]
        # Wildcard also covers the :log-stream:* suffix.
        Resource = "arn:aws:logs:us-east-1:${local.account_id}:log-group:/aws/lambda/netzero-*"
      },
      {
        Sid      = "ReadApiKey"
        Effect   = "Allow"
        Action   = "ssm:GetParameter"
        Resource = "arn:aws:ssm:us-east-1:${local.account_id}:parameter/netzero/*"
      },
      {
        Sid      = "DecryptApiKeyViaSsm"
        Effect   = "Allow"
        Action   = "kms:Decrypt"
        Resource = "*"
        Condition = {
          StringEquals = { "kms:ViaService" = "ssm.us-east-1.amazonaws.com" }
        }
      },
      {
        Sid      = "InvokeJobs"
        Effect   = "Allow"
        Action   = "lambda:InvokeFunction"
        Resource = "arn:aws:lambda:us-east-1:${local.account_id}:function:netzero-*"
      },
      {
        Sid      = "DeadLetter"
        Effect   = "Allow"
        Action   = "sqs:SendMessage"
        Resource = "arn:aws:sqs:us-east-1:${local.account_id}:netzero-*"
      }
    ]
  })
}

# Control-plane permissions: manage the workload roles within the boundary,
# plus logs and Terraform state. No IAM policy writes at all: the only managed
# policies in play (netzero-deploy and the boundary) are admin-owned here.
resource "aws_iam_role_policy" "oidc_control_plane" {
  name = "netzero-control-plane"
  role = aws_iam_role.github_actions_oidc.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "ReadWorkloadRoles"
        Effect = "Allow"
        Action = [
          "iam:GetRole",
          "iam:ListRolePolicies",
          "iam:ListAttachedRolePolicies",
          "iam:GetRolePolicy"
        ]
        Resource = "arn:aws:iam::${local.account_id}:role/netzero-*"
      },
      {
        # Every write to a role requires the boundary: on CreateRole it must be
        # the one being set, on the others the target role must already carry
        # it, and PutRolePermissionsBoundary may only set this one.
        # Writes name the two workload roles exactly, not netzero-*, so a
        # compromised deploy can't mint extra boundaried roles to pivot through.
        Sid    = "WriteWorkloadRolesWithinBoundary"
        Effect = "Allow"
        Action = [
          "iam:CreateRole",
          "iam:PutRolePolicy",
          "iam:DeleteRolePolicy",
          "iam:DetachRolePolicy",
          "iam:PutRolePermissionsBoundary"
        ]
        Resource = local.workload_role_arns
        Condition = {
          StringEquals = { "iam:PermissionsBoundary" = aws_iam_policy.workload_boundary.arn }
        }
      },
      {
        # Managed-policy attachments limited to the Lambda logging policy.
        Sid      = "AttachLambdaBasicExecutionOnly"
        Effect   = "Allow"
        Action   = "iam:AttachRolePolicy"
        Resource = local.workload_role_arns
        Condition = {
          StringEquals = { "iam:PermissionsBoundary" = aws_iam_policy.workload_boundary.arn }
          ArnEquals    = { "iam:PolicyARN" = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole" }
        }
      },
      {
        Sid    = "PassWorkloadRolesToTheirServices"
        Effect = "Allow"
        Action = "iam:PassRole"
        # Only the two workload roles, and only to Lambda and Scheduler.
        Resource = local.workload_role_arns
        Condition = {
          StringEquals = { "iam:PassedToService" = ["lambda.amazonaws.com", "scheduler.amazonaws.com"] }
        }
      },
      {
        # The deploy identities and their policies are admin-only, even though
        # their names match netzero-*.
        Sid    = "NoChangesToDeployIdentities"
        Effect = "Deny"
        Action = "iam:*"
        Resource = [
          "arn:aws:iam::${local.account_id}:role/${local.apply_role}",
          "arn:aws:iam::${local.account_id}:role/${local.plan_role}",
          "arn:aws:iam::${local.account_id}:policy/netzero-deploy",
          "arn:aws:iam::${local.account_id}:policy/${local.boundary_name}"
        ]
      },
      {
        Sid      = "BoundaryCannotBeRemoved"
        Effect   = "Deny"
        Action   = "iam:DeleteRolePermissionsBoundary"
        Resource = "*"
      },
      {
        Effect   = "Allow"
        Action   = "logs:CreateLogGroup"
        Resource = "arn:aws:logs:us-east-1:${local.account_id}:log-group:/aws/lambda/netzero-*"
      },
      {
        # DescribeLogGroups is a list action that does not support resource-level
        # scoping (AWS evaluates it against all log groups), so it must be on "*".
        # Needed so the deploy role can import the Lambda-created log groups.
        Effect   = "Allow"
        Action   = "logs:DescribeLogGroups"
        Resource = "*"
      },
      {
        Effect = "Allow"
        Action = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
        # Covers the state object plus the native S3 lock file
        # (terraform.tfstate.tflock, written when use_lockfile = true) and
        # state backups.
        Resource = "arn:aws:s3:::${local.state_bucket}/terraform.tfstate*"
      },
      {
        Effect   = "Allow"
        Action   = "s3:ListBucket"
        Resource = "arn:aws:s3:::${local.state_bucket}"
      }
    ]
  })
}

# ---------------------------------------------------------------------------
# Plan role: read-only, used before approval.
# ---------------------------------------------------------------------------

resource "aws_iam_role" "github_actions_plan" {
  name = local.plan_role

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow"
        Action    = "sts:AssumeRoleWithWebIdentity"
        Principal = { Federated = aws_iam_openid_connect_provider.github.arn }
        Condition = {
          StringEquals = {
            "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
            "token.actions.githubusercontent.com:sub" = "repo:${local.github_repo}:ref:refs/heads/main"
          }
        }
      }
    ]
  })
}

# Exactly the read actions that the single deploy role already used to plan, so
# refresh keeps working, and no writes except the state lock file.
resource "aws_iam_role_policy" "plan_read_only" {
  name = "netzero-plan-read-only"
  role = aws_iam_role.github_actions_plan.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "lambda:GetFunction",
          "lambda:ListVersionsByFunction",
          "lambda:GetFunctionCodeSigningConfig",
          "lambda:GetPolicy"
        ]
        Resource = "arn:aws:lambda:us-east-1:${local.account_id}:function:netzero-*"
      },
      {
        Effect   = "Allow"
        Action   = "scheduler:GetSchedule"
        Resource = "arn:aws:scheduler:us-east-1:${local.account_id}:schedule/default/netzero-*"
      },
      {
        Effect = "Allow"
        Action = [
          "sns:GetTopicAttributes",
          "sns:ListSubscriptionsByTopic",
          "sns:GetSubscriptionAttributes",
          "sns:ListTagsForResource"
        ]
        Resource = "arn:aws:sns:us-east-1:${local.account_id}:netzero-*"
      },
      {
        Effect   = "Allow"
        Action   = ["sqs:GetQueueAttributes", "sqs:GetQueueUrl", "sqs:ListQueueTags"]
        Resource = "arn:aws:sqs:us-east-1:${local.account_id}:netzero-*"
      },
      {
        Effect   = "Allow"
        Action   = ["cloudwatch:DescribeAlarms", "cloudwatch:ListTagsForResource"]
        Resource = "arn:aws:cloudwatch:us-east-1:${local.account_id}:alarm:netzero-*"
      },
      {
        Effect   = "Allow"
        Action   = "logs:ListTagsForResource"
        Resource = "arn:aws:logs:us-east-1:${local.account_id}:log-group:/aws/lambda/netzero-*"
      },
      {
        # List action with no resource-level scoping.
        Effect   = "Allow"
        Action   = "logs:DescribeLogGroups"
        Resource = "*"
      },
      {
        Effect = "Allow"
        Action = [
          "iam:GetRole",
          "iam:ListRolePolicies",
          "iam:ListAttachedRolePolicies",
          "iam:GetRolePolicy"
        ]
        Resource = "arn:aws:iam::${local.account_id}:role/netzero-*"
      },
      {
        Effect   = "Allow"
        Action   = "s3:GetObject"
        Resource = "arn:aws:s3:::${local.state_bucket}/terraform.tfstate*"
      },
      {
        # Plan takes the native S3 state lock, so it may write and remove the
        # lock file, and nothing else.
        Effect   = "Allow"
        Action   = ["s3:PutObject", "s3:DeleteObject"]
        Resource = "arn:aws:s3:::${local.state_bucket}/terraform.tfstate.tflock"
      },
      {
        Effect   = "Allow"
        Action   = "s3:ListBucket"
        Resource = "arn:aws:s3:::${local.state_bucket}"
      }
    ]
  })
}

output "github_actions_oidc_role_arn" {
  description = "ARN of the apply role the deploy workflow assumes after approval."
  value       = aws_iam_role.github_actions_oidc.arn
}

output "github_actions_plan_role_arn" {
  description = "ARN of the read-only role the deploy workflow's plan job assumes."
  value       = aws_iam_role.github_actions_plan.arn
}
