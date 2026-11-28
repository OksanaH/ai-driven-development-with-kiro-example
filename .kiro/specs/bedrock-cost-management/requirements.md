# Requirements Document

## Introduction

A proactive budget check for Amazon Bedrock. The existing Step Functions rate limiter compares month-to-date token usage (from CloudWatch `AWS/Bedrock` metrics) with per-model monthly limits (from the `limits` DynamoDB table) and returns a simple verdict. `BedrockSummarizer` runs the rate limiter before it calls Bedrock and stops when the budget is used up. Derived from `design.md`.

The rate limiter runs without the model router. The model router Terraform module stays in the repo, untouched and unused. Recording usage is out of scope: the state machine's own usage source (CloudWatch) determines what the check sees.

## Glossary

- **Rate Limiter**: the existing Express Step Functions state machine in `terraform/bedrock-cost-management/`.
- **Verdict**: the Rate Limiter's output, `{ "allowed": true, ... }` or `{ "allowed": false, "reason": "BUDGET_EXCEEDED", ... }`.
- **Limits Table**: the existing `limits` DynamoDB table (key `modelId`, `limit.input`, `limit.output`, plus a `DEFAULT` item).
- **Rate Limiter Client**: the small injectable interface `BedrockSummarizer` uses to run the Rate Limiter and get a Verdict.
- **Model Router**: the state machine in `terraform/model-router/`. Retained, not called.

## Requirements

### Requirement 1: Rate limiter verdict

**User Story:** As a cost owner, I want the rate limiter to answer allowed or not allowed, so that a caller can decide whether to call Bedrock.

#### Acceptance Criteria
1. WHEN usage is below both limits, THE Rate Limiter SHALL succeed with `{ allowed: true }` plus `modelId`, `usage`, and `limit`.
2. WHEN month-to-date input usage is greater than or equal to the input limit, OR output usage is greater than or equal to the output limit, THE Rate Limiter SHALL succeed with `{ allowed: false, reason: "BUDGET_EXCEEDED" }`.
3. THE `BUDGET_EXCEEDED` verdict SHALL list the exceeded dimension(s) in `exceeded` and include `modelId`, `usage`, and `limit`.
4. WHEN `modelId` is missing, not a non-empty string, or `DEFAULT`, THE Rate Limiter SHALL fail with `InvalidRequest`. A `prompt` field SHALL NOT be required.
5. WHEN no limit exists for the model and no `DEFAULT` limit exists, THE Rate Limiter SHALL fail with `NoBudgetConfigured`.
6. WHEN reading usage or limits fails after retries, THE Rate Limiter SHALL fail with `UsageUnavailable`.

### Requirement 2: Run without the model router

**User Story:** As a developer, I want the rate limiter to stop calling the model router, so that the summarizer keeps its own Bedrock call.

#### Acceptance Criteria
1. THE Rate Limiter SHALL NOT call the Model Router or any other inference.
2. THE Rate Limiter's IAM role SHALL NOT include `states:StartSyncExecution` on the Model Router.
3. THE `model_router_state_machine_arn` variable of the `bedrock-cost-management` module SHALL be optional and SHALL NOT be referenced by the state machine.
4. THE `terraform/model-router/` module SHALL remain unchanged. THE `module "bedrock_model_router"` block and its output in `terraform/bedrock-cost-sentry.tf` SHALL remain, and `terraform validate` SHALL pass.

### Requirement 3: Budget configuration and usage source (existing behavior)

**User Story:** As an administrator, I want to change limits without code changes, so that budgets can be adjusted quickly.

#### Acceptance Criteria
1. THE Rate Limiter SHALL read the model's limit from the Limits Table and use the `DEFAULT` item when the model has none.
2. THE Rate Limiter SHALL read month-to-date `InputTokenCount` and `OutputTokenCount` for the model from CloudWatch for the current UTC month, treating no datapoints as 0.
3. THE Limits Table and its seeding from `default_limit` and `model_limits` SHALL remain unchanged.
4. THE solution SHALL NOT add a Lambda, a DynamoDB table, or `src/cost/` modules for budget logic.

### Requirement 4: Summarizer pre-flight check

**User Story:** As a cost owner, I want the summarizer to ask the rate limiter before it calls Bedrock, so that no model call is made once the budget is used up.

#### Acceptance Criteria
1. THE `BedrockSummarizer` SHALL accept an optional Rate Limiter Client.
2. WHEN a Rate Limiter Client is supplied, THE `BedrockSummarizer` SHALL run it with the configured model ID before calling Bedrock.
3. WHEN the Verdict is not `allowed: true`, THE `BedrockSummarizer` SHALL NOT call Bedrock and SHALL yield no text.
4. WHEN the Verdict is `BUDGET_EXCEEDED`, THE `BedrockSummarizer` SHALL throw a `BudgetExceededError` (code `BUDGET_EXCEEDED`) naming the exceeded dimension(s).
5. WHEN no Rate Limiter Client is supplied, THE `BedrockSummarizer` SHALL behave exactly as before.
6. WHEN the Verdict is `allowed: true`, THE `BedrockSummarizer` SHALL call Bedrock and stream the summary exactly as before.
7. THE Rate Limiter Client SHALL start a synchronous execution with `@aws-sdk/client-sfn` (`StartSyncExecution`) using the input `{ "modelId": "<id>" }` and SHALL parse the execution output as the Verdict.
8. THE summarizer integration SHALL NOT record usage.

### Requirement 5: Fail closed

**User Story:** As a cost owner, I want requests denied when the budget cannot be determined, so that failures never cause uncontrolled spend.

#### Acceptance Criteria
1. IF the state machine call throws, is aborted, or does not finish within 10 seconds, THEN THE Rate Limiter Client SHALL return a not-allowed Verdict with reason `CHECK_FAILED` and SHALL NOT throw.
2. IF the execution status is `FAILED` or `TIMED_OUT`, or the output is missing or cannot be parsed into a Verdict, THEN THE Rate Limiter Client SHALL return `CHECK_FAILED`.
3. WHEN the Verdict reason is `CHECK_FAILED`, THE `BedrockSummarizer` SHALL throw a `BudgetCheckError` (code `BUDGET_CHECK_FAILED`) and SHALL NOT call Bedrock.

### Requirement 6: Configuration and wiring

**User Story:** As an operator, I want the check enabled by an environment variable, so that local runs work without AWS Step Functions.

#### Acceptance Criteria
1. THE configuration SHALL read the state machine ARN from `RATE_LIMITER_STATE_MACHINE_ARN` into `rateLimiterStateMachineArn`.
2. WHEN `RATE_LIMITER_STATE_MACHINE_ARN` is unset or empty, THE app SHALL skip the check and make no state machine call.
3. WHEN it is set, THE local server and the Lambda handler SHALL create the Rate Limiter Client and pass it to `BedrockSummarizer`.

### Requirement 7: Error surfacing

**User Story:** As a user, I want a clear message when the budget is used up, so that I understand why no summary came back.

#### Acceptance Criteria
1. WHEN `BedrockSummarizer` throws a budget error, THE streaming response SHALL emit an SSE `error` event with stage `summarization`, the error message, and the error `code`.
2. THE error messages SHALL NOT contain document text.
3. WHEN the thrown error has no `code`, THE SSE `error` event SHALL be unchanged from today.

### Requirement 8: Infrastructure

**User Story:** As an operator, I want the wiring in Terraform, so that the deployment is reproducible.

#### Acceptance Criteria
1. THE web app Lambda SHALL have the environment variable `RATE_LIMITER_STATE_MACHINE_ARN` set to the Rate Limiter ARN.
2. THE web app Lambda role SHALL be allowed `states:StartSyncExecution` on the Rate Limiter ARN only.
3. THE Terraform changes SHALL be limited to `rate-limiter-state-machine.tf`, `variables.tf` in `bedrock-cost-management`, and `lambda.tf` and `iam.tf` at `terraform/`.
4. `terraform validate` SHALL pass in `terraform/`.
