# Rate limiter: an Express state machine that checks month-to-date Bedrock token
# usage against the model's monthly limit and returns a verdict. It does not
# call the model router.
#
# Input:
#   { "modelId": "anthropic.claude-3-sonnet-20240229-v1:0" }
#
# Output (the execution succeeds with a verdict):
#   within budget: { "allowed": true, "modelId", "usage", "limit" }
#   over budget:   { "allowed": false, "reason": "BUDGET_EXCEEDED", "exceeded",
#                    "modelId", "usage", "limit" }
# The execution fails with one of: InvalidRequest, UsageUnavailable,
# NoBudgetConfigured.
#
# Run it with:
#   aws stepfunctions start-sync-execution --state-machine-arn <arn> --input file://request.json

locals {
  rate_limiter_name = "${var.name_prefix}-rate-limiter"

  # Sum of a CloudWatch query's daily values; no datapoints counts as 0.
  usage_sum = "( $v := $states.result.MetricDataResults[Id = '%s'].Values; $exists($v) ? $sum($v) : 0 )"

  task_retry = {
    ErrorEquals     = ["States.TaskFailed"]
    IntervalSeconds = 1
    MaxAttempts     = 2
    BackoffRate     = 2
  }

  catch_usage_unavailable = {
    ErrorEquals = ["States.ALL"]
    Output      = "{% $states.errorOutput %}"
    Next        = "UsageUnavailable"
  }

  rate_limiter_definition = {
    Comment       = "Checks the monthly token budget and returns an allowed/denied verdict"
    QueryLanguage = "JSONata"
    StartAt       = "ValidateRequest"
    States = {
      ValidateRequest = {
        Type = "Choice"
        Choices = [{
          Condition = "{% $type($states.input.modelId) = 'string' and $states.input.modelId != '' and $states.input.modelId != 'DEFAULT' %}"
          Next      = "GetMonthWindow"
        }]
        Default = "InvalidRequest"
      }

      # 1. Lambda returns the start and end of the current UTC month.
      GetMonthWindow = {
        Type     = "Task"
        Resource = "arn:aws:states:::lambda:invoke"
        Arguments = {
          FunctionName = aws_lambda_function.month_window.arn
          Payload      = {}
        }
        Assign = {
          request   = "{% $states.input %}"
          modelId   = "{% $states.input.modelId %}"
          startTime = "{% $states.result.Payload.startTime %}"
          endTime   = "{% $states.result.Payload.endTime %}"
        }
        Retry = [local.task_retry]
        Catch = [local.catch_usage_unavailable]
        Next  = "GetTokenUsage"
      }

      # 2. Month-to-date input and output tokens for the model from CloudWatch.
      GetTokenUsage = {
        Type     = "Task"
        Resource = "arn:aws:states:::aws-sdk:cloudwatch:getMetricData"
        Arguments = {
          StartTime = "{% $startTime %}"
          EndTime   = "{% $endTime %}"
          MetricDataQueries = [
            for q in [["inputTokens", "InputTokenCount"], ["outputTokens", "OutputTokenCount"]] : {
              Id = q[0]
              MetricStat = {
                Metric = {
                  Namespace  = "AWS/Bedrock"
                  MetricName = q[1]
                  Dimensions = [{ Name = "ModelId", Value = "{% $modelId %}" }]
                }
                Period = 86400
                Stat   = "Sum"
              }
              ReturnData = true
            }
          ]
        }
        Assign = {
          inputUsage  = "{% ${format(local.usage_sum, "inputTokens")} %}"
          outputUsage = "{% ${format(local.usage_sum, "outputTokens")} %}"
        }
        Retry = [local.task_retry]
        Catch = [local.catch_usage_unavailable]
        Next  = "GetModelLimit"
      }

      # 3. The model's own limit, falling back to the DEFAULT limit.
      GetModelLimit = {
        Type     = "Task"
        Resource = "arn:aws:states:::dynamodb:getItem"
        Arguments = {
          TableName = aws_dynamodb_table.limits.name
          Key       = { modelId = { S = "{% $modelId %}" } }
        }
        Retry = [local.task_retry]
        Catch = [local.catch_usage_unavailable]
        Next  = "HasModelLimit"
      }

      HasModelLimit = {
        Type    = "Choice"
        Choices = [{ Condition = "{% $exists($states.input.Item) %}", Next = "ApplyLimit" }]
        Default = "GetDefaultLimit"
      }

      GetDefaultLimit = {
        Type     = "Task"
        Resource = "arn:aws:states:::dynamodb:getItem"
        Arguments = {
          TableName = aws_dynamodb_table.limits.name
          Key       = { modelId = { S = "DEFAULT" } }
        }
        Retry = [local.task_retry]
        Catch = [local.catch_usage_unavailable]
        Next  = "HasDefaultLimit"
      }

      HasDefaultLimit = {
        Type    = "Choice"
        Choices = [{ Condition = "{% $exists($states.input.Item) %}", Next = "ApplyLimit" }]
        Default = "NoBudgetConfigured"
      }

      ApplyLimit = {
        Type = "Pass"
        Assign = {
          inputLimit  = "{% $number($states.input.Item.limit.M.input.N) %}"
          outputLimit = "{% $number($states.input.Item.limit.M.output.N) %}"
        }
        Next = "CheckBudget"
      }

      # 4. Over budget once either input or output usage reaches its limit.
      CheckBudget = {
        Type = "Choice"
        Choices = [{
          Condition = "{% $inputUsage >= $inputLimit or $outputUsage >= $outputLimit %}"
          Next      = "BudgetExceeded"
        }]
        Default = "Allowed"
      }

      # 5. Verdicts. Both succeed so the caller can read the result as plain output.
      Allowed = {
        Type = "Succeed"
        Output = {
          allowed = true
          modelId = "{% $modelId %}"
          usage   = { input = "{% $inputUsage %}", output = "{% $outputUsage %}" }
          limit   = { input = "{% $inputLimit %}", output = "{% $outputLimit %}" }
        }
      }

      BudgetExceeded = {
        Type = "Succeed"
        Output = {
          allowed  = false
          reason   = "BUDGET_EXCEEDED"
          exceeded = "{% [$inputUsage >= $inputLimit ? 'input', $outputUsage >= $outputLimit ? 'output'] %}"
          modelId  = "{% $modelId %}"
          usage    = { input = "{% $inputUsage %}", output = "{% $outputUsage %}" }
          limit    = { input = "{% $inputLimit %}", output = "{% $outputLimit %}" }
        }
      }

      # Errors.

      NoBudgetConfigured = {
        Type  = "Fail"
        Error = "NoBudgetConfigured"
        Cause = "{% 'No limit found for ' & $modelId & ' and no DEFAULT limit is configured' %}"
      }

      InvalidRequest = {
        Type  = "Fail"
        Error = "InvalidRequest"
        Cause = "modelId must be a non-empty string other than DEFAULT"
      }

      UsageUnavailable = {
        Type  = "Fail"
        Error = "UsageUnavailable"
        Cause = "{% $string({'error': $states.input.Error, 'cause': $states.input.Cause}) %}"
      }
    }
  }
}

# --- IAM ---

data "aws_caller_identity" "current" {}

data "aws_iam_policy_document" "states_assume" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["states.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

resource "aws_iam_role" "rate_limiter" {
  name               = "${local.rate_limiter_name}-role"
  assume_role_policy = data.aws_iam_policy_document.states_assume.json
}

data "aws_iam_policy_document" "rate_limiter" {
  statement {
    sid       = "InvokeMonthWindow"
    actions   = ["lambda:InvokeFunction"]
    resources = [aws_lambda_function.month_window.arn, "${aws_lambda_function.month_window.arn}:*"]
  }

  statement {
    sid       = "ReadTokenUsage"
    actions   = ["cloudwatch:GetMetricData"]
    resources = ["*"] # GetMetricData is not resource-scoped.
  }

  statement {
    sid       = "ReadLimits"
    actions   = ["dynamodb:GetItem"]
    resources = [aws_dynamodb_table.limits.arn]
  }

  # Required for Step Functions to deliver logs to CloudWatch Logs.
  statement {
    sid = "LogDelivery"
    actions = [
      "logs:CreateLogDelivery",
      "logs:GetLogDelivery",
      "logs:UpdateLogDelivery",
      "logs:DeleteLogDelivery",
      "logs:ListLogDeliveries",
      "logs:PutResourcePolicy",
      "logs:DescribeResourcePolicies",
      "logs:DescribeLogGroups",
    ]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "rate_limiter" {
  name   = "rate-limiter"
  role   = aws_iam_role.rate_limiter.id
  policy = data.aws_iam_policy_document.rate_limiter.json
}

# --- State machine ---

resource "aws_cloudwatch_log_group" "rate_limiter" {
  name              = "/aws/vendedlogs/states/${local.rate_limiter_name}"
  retention_in_days = 7
}

resource "aws_sfn_state_machine" "rate_limiter" {
  name       = local.rate_limiter_name
  role_arn   = aws_iam_role.rate_limiter.arn
  type       = "EXPRESS"
  definition = jsonencode(local.rate_limiter_definition)

  # Errors only, without execution data, so prompts are never logged.
  logging_configuration {
    log_destination        = "${aws_cloudwatch_log_group.rate_limiter.arn}:*"
    include_execution_data = false
    level                  = "ALL"
  }

  depends_on = [aws_iam_role_policy.rate_limiter]
}
