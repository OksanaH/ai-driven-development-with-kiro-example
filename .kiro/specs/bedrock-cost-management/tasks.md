# Implementation Plan: Bedrock Cost Management

## Overview

Budget logic stays in the existing Step Functions rate limiter. It is changed to return a verdict (`allowed` true or false) instead of calling the model router. The only code change is in `BedrockSummarizer`, which runs the rate limiter with `StartSyncExecution` before calling Bedrock and fails closed. Usage recording is out of scope. The model router module is not edited and not used.

## Tasks

- [ ] 1. Change the rate limiter state machine to return a verdict
  - [x] 1.1 Edit `terraform/bedrock-cost-management/rate-limiter-state-machine.tf`
    - Drop the `prompt` requirement from `ValidateRequest` and update the `InvalidRequest` cause text
    - Route `CheckBudget` default to a new `Allowed` `Succeed` state with output `{ allowed: true, modelId, usage, limit }`
    - Change `BudgetExceeded` to a `Succeed` state with output `{ allowed: false, reason: "BUDGET_EXCEEDED", exceeded, modelId, usage, limit }`
    - Remove `InvokeModelRouter`, `CheckRouterResult`, `ReturnResult`, `ModelRouterFailed`, and the `StartModelRouter` IAM statement
    - Update the header comment (input is `{ "modelId": "..." }`, output is the verdict)
    - _Requirements: 1, 2.1, 2.2, 3.1, 3.2_
  - [x] 1.2 Make the router variable optional
    - In `terraform/bedrock-cost-management/variables.tf`, set `model_router_state_machine_arn` to `default = null` and note it is no longer used
    - Leave `terraform/bedrock-cost-sentry.tf` and `terraform/model-router/` unchanged
    - _Requirements: 2.3, 2.4_
  - [x] 1.3 Run `terraform validate` in `terraform/bedrock-cost-management/` and `terraform/`; fix any errors
    - _Requirements: 2.4, 8.4_

- [x] 2. Add dependencies and test tooling
  - [x] 2.1 Add `@aws-sdk/client-sfn` to dependencies and `vitest` and `fast-check` to devDependencies; add a `"test": "vitest --run"` script
    - _Requirements: 4.7_

- [x] 3. Add the config value
  - [x] 3.1 In `src/config.ts`, add `rateLimiterStateMachineArn?: string` read from `RATE_LIMITER_STATE_MACHINE_ARN` (empty string means unset)
    - _Requirements: 6.1, 6.2_
  - [x]* 3.2 Write a unit test in `src/config.test.ts` for set, unset, and empty
    - _Requirements: 6.1, 6.2_

- [x] 4. Implement the verdict parser
  - [x] 4.1 Create `src/rateLimiterClient.ts` with the `BudgetVerdict` type, the `RateLimiterClient` interface, and `parseVerdict` (never throws; strict `allowed === true`)
    - _Requirements: 4.7, 5.2_
  - [x]* 4.2 Write unit tests for `parseVerdict` in `src/rateLimiterClient.test.ts` (allowed, exceeded, invalid JSON, wrong shape, undefined)
    - _Requirements: 4.7, 5.2_
  - [x]* 4.3 Write a property test
    - **Property 2: Verdict parsing is total and strict**
    - **Validates: Requirements 4.4, 5.2**

- [x] 5. Implement the Step Functions client
  - [x] 5.1 Add `SfnRateLimiterClient` to `src/rateLimiterClient.ts`
    - Send `StartSyncExecutionCommand` with input `{ modelId }` and an abort signal after 10 s
    - Return `parseVerdict(output)` only for status `SUCCEEDED`; return `CHECK_FAILED` for errors, abort, `FAILED`, `TIMED_OUT`; never throw
    - _Requirements: 4.7, 5.1, 5.2_
  - [ ]* 5.2 Write unit tests with a fake `{ send }` (allowed, exceeded, FAILED, TIMED_OUT, thrown error, abort, malformed output, input contains only `modelId`)
    - _Requirements: 4.7, 5.1, 5.2_
  - [ ]* 5.3 Write a property test
    - **Property 3: Client fails closed**
    - **Validates: Requirements 5.1, 5.2, 5.3**

- [x] 6. Integrate the check into the summarizer
  - [x] 6.1 Update `BedrockSummarizer` in `src/summarizer.ts`
    - Add `BudgetExceededError` (code `BUDGET_EXCEEDED`) and `BudgetCheckError` (code `BUDGET_CHECK_FAILED`)
    - Add an optional third constructor argument `rateLimiter?: RateLimiterClient`
    - In `summarize`, check first; throw before any Bedrock call when not allowed
    - Leave `MockSummarizer` and the streaming code unchanged
    - _Requirements: 4.1, 4.2, 4.3, 4.4, 4.5, 4.6, 4.8, 5.3_
  - [ ]* 6.2 Write unit tests in `src/summarizer.test.ts` with a fake `RateLimiterClient` and fake Bedrock client
    - Denied: `send` not called, nothing yielded, correct error type and code; allowed: unchanged streaming; no client: unchanged
    - _Requirements: 4, 5.3_
  - [ ]* 6.3 Write property tests
    - **Property 1: Summarizer never calls Bedrock unless allowed**
    - **Property 4: No check configured, no change**
    - **Validates: Requirements 4.2, 4.3, 4.5, 5.1**

- [x] 7. Wire the client and surface the error code
  - [x] 7.1 In `src/server.ts`, create `SfnRateLimiterClient` when `config.rateLimiterStateMachineArn` is set and pass it to `BedrockSummarizer`; include `code` in the SSE `error` event in `streamSummary` when the error has one
    - _Requirements: 6.3, 7.1, 7.3_
  - [x] 7.2 Make the same two changes in `terraform/lambda/handler.ts`
    - _Requirements: 6.3, 7.1, 7.3_

- [ ] 8. Wire the web app Lambda in Terraform
  - [x] 8.1 In `terraform/lambda.tf`, add `RATE_LIMITER_STATE_MACHINE_ARN = module.bedrock_cost_sentry.rate_limiter_state_machine_arn` to the environment
    - _Requirements: 8.1_
  - [x] 8.2 In `terraform/iam.tf`, add a policy document and `aws_iam_role_policy` allowing `states:StartSyncExecution` on that ARN only
    - _Requirements: 8.2_
  - [~] 8.3 Run `terraform validate` in `terraform/`
    - _Requirements: 8.3, 8.4_

- [~] 9. Checkpoint
  - Run `npm test`, `npm run typecheck`, and `terraform validate`; fix any failures
  - Update `terraform/bedrock-cost-management/readme.MD` and `readme.MD` with the new input and verdict, the CLI command `aws stepfunctions start-sync-execution --state-machine-arn <arn> --input '{"modelId":"<id>"}'`, and the CloudWatch usage lag
  - After `terraform apply` (run by the user): smoke test under limit (`allowed: true`), with a very low limit (`allowed: false`, `BUDGET_EXCEEDED`), and confirm CloudWatch has metrics under the configured model id (inference profile vs base model)
  - _Requirements: all_

## Notes

- Tasks marked with `*` are optional and can be skipped for a faster MVP
- Tasks 1.1 and 1.2 both edit the `bedrock-cost-management` module and should not run in parallel
- Tasks 6.1 and 7.x edit `summarizer.ts`, `server.ts`, and `handler.ts`; do 6.1 first
- Usage recording is out of scope; the model router module stays unchanged and unused

## Task Dependency Graph

```json
{
  "waves": [
    { "id": 0, "tasks": ["1.1", "2.1", "3.1", "4.1"] },
    { "id": 1, "tasks": ["1.2", "3.2", "4.2", "5.1", "8.1"] },
    { "id": 2, "tasks": ["1.3", "4.3", "6.1", "8.2"] },
    { "id": 3, "tasks": ["5.2", "6.2", "7.1", "7.2", "8.3"] },
    { "id": 4, "tasks": ["5.3", "6.3"] }
  ]
}
```
