# Design Document: Bedrock Cost Management

## Overview

A proactive budget check in front of Amazon Bedrock inference, based on [Build a proactive AI cost management system for Amazon Bedrock, Part 1](https://aws.amazon.com/blogs/machine-learning/build-a-proactive-ai-cost-management-system-for-amazon-bedrock-part-1/).

All budget logic lives in the **existing Step Functions rate limiter** (`terraform/bedrock-cost-management/rate-limiter-state-machine.tf`). That Express state machine already:

1. validates the request,
2. calls the `month-window` Lambda for the current UTC month's start and end,
3. reads month-to-date `InputTokenCount` and `OutputTokenCount` for the model from **CloudWatch** (`AWS/Bedrock` metrics, `ModelId` dimension) with the `getMetricData` SDK integration,
4. reads the model's limit from the `limits` DynamoDB table (falling back to the `DEFAULT` item),
5. fails the execution with `BudgetExceeded` once usage reaches either limit.

Today its last step calls the model router state machine. This design changes that last step so the rate limiter **no longer calls the model router**. It returns a simple verdict instead. The only application code change is in `BedrockSummarizer` (`src/summarizer.ts`): before it calls Bedrock, it runs the rate limiter synchronously and stops if the budget is used up.

No new Lambda, no new DynamoDB table, and no `src/cost/` modules are added.

### Scope

- In scope: the verdict change in the rate limiter, `BedrockSummarizer` pre-flight check, a small injectable client for `StartSyncExecution`, config, Terraform wiring for the web app Lambda, and SSE error surfacing.
- Out of scope: recording usage. The state machine reads usage from CloudWatch, which Bedrock itself publishes, so the summarizer writes nothing. What the check "sees" is whatever CloudWatch reports for the model id.
- Known limitations of the CloudWatch usage source:
  - Metrics lag by a few minutes, so a burst of requests can overshoot a limit by the tokens used inside that window.
  - The query uses the daily period sum for dimension `ModelId = <modelId>`. The app's default model id is a cross-region inference profile (`us.anthropic.claude-haiku-4-5-...`). Whether Bedrock publishes metrics under that profile id (rather than the base model id) must be confirmed in the smoke test (task 9). The existing Terraform comment already notes inference profiles are "not yet" handled for limits.
  - Bedrock calls made outside the app that use the same model id are counted too, which is usually desirable.

### Model router: retained, unused

The `terraform/model-router/` module is not edited. In `terraform/bedrock-cost-sentry.tf` the `module "bedrock_model_router"` block and its output stay, and the call to `module "bedrock_cost_sentry"` keeps passing `model_router_state_machine_arn`. This is the smallest change that keeps `terraform validate` passing and avoids destroying a deployed resource. In `terraform/bedrock-cost-management/variables.tf`, `model_router_state_machine_arn` becomes optional (`default = null`) and is no longer referenced by the state machine or its IAM policy. The router stays deployed but nothing calls it.

## Architecture

```mermaid
graph TD
    Z[BedrockSummarizer] -->|"1. check(modelId)"| C[SfnRateLimiterClient]
    C -->|"StartSyncExecution {modelId}"| SM[Rate limiter Express state machine]
    SM --> MW[month-window Lambda]
    SM -->|getMetricData| CW[(CloudWatch AWS/Bedrock)]
    SM -->|getItem| LT[(DynamoDB limits table)]
    SM -->|"verdict {allowed: true|false}"| C
    Z -->|"2. only if allowed: InvokeModelWithResponseStream"| BR[Amazon Bedrock]
    BR -.->|publishes token metrics| CW
    MR[Model router state machine] -.- |"retained, not called"| SM
```

### State machine flow (after the change)

```mermaid
stateDiagram-v2
    [*] --> ValidateRequest
    ValidateRequest --> GetMonthWindow: modelId valid
    ValidateRequest --> InvalidRequest: otherwise
    GetMonthWindow --> GetTokenUsage
    GetTokenUsage --> GetModelLimit
    GetModelLimit --> HasModelLimit
    HasModelLimit --> ApplyLimit: item found
    HasModelLimit --> GetDefaultLimit: not found
    GetDefaultLimit --> HasDefaultLimit
    HasDefaultLimit --> ApplyLimit: item found
    HasDefaultLimit --> NoBudgetConfigured: not found
    ApplyLimit --> CheckBudget
    CheckBudget --> BudgetExceeded: usage >= limit (input or output)
    CheckBudget --> Allowed: otherwise
    Allowed --> [*]: Succeed {allowed: true}
    BudgetExceeded --> [*]: Succeed {allowed: false, reason: BUDGET_EXCEEDED}
```

`InvalidRequest`, `NoBudgetConfigured`, and `UsageUnavailable` stay `Fail` states, so `StartSyncExecution` returns `status: FAILED` for them.

### Sequence: summarizer check

```mermaid
sequenceDiagram
    participant P as streamSummary
    participant Z as BedrockSummarizer
    participant C as RateLimiterClient
    participant S as Rate limiter (Express)
    participant BR as Bedrock
    P->>Z: iterate summarize(text)
    alt rate limiter ARN configured
        Z->>C: check(modelId)
        C->>S: StartSyncExecution {modelId} (10 s abort timeout)
        S-->>C: {status, output | error, cause}
        C-->>Z: BudgetVerdict (never throws)
        alt allowed
            Z->>BR: InvokeModelWithResponseStream
            BR-->>Z: text deltas
            Z-->>P: deltas
        else not allowed or check failed
            Z-->>P: throw BudgetExceededError / BudgetCheckError
            Note over P: emits SSE error event with code
        end
    else not configured (local run)
        Z->>BR: InvokeModelWithResponseStream
    end
```

### Design decisions

| Decision | Choice | Reason |
|---|---|---|
| Where budget logic lives | Existing Step Functions rate limiter | Already implements usage, limits, and the comparison |
| Usage source | CloudWatch `AWS/Bedrock` metrics (existing) | No usage table or recording code needed; accepted lag |
| Final state machine step | `Succeed` with a verdict, no router call | Rate limiter runs without the model router |
| Budget exceeded | `Succeed` with `{allowed: false, reason: "BUDGET_EXCEEDED", ...}` | A normal verdict is easier to parse than a failed execution's `error`/`cause` strings |
| Other failures | Keep as `Fail` states | Unchanged behavior; the client treats any `FAILED` status as fail closed |
| Request input | `{ "modelId": "..." }` only | The summarizer sends no prompt; the `prompt` requirement is dropped from `ValidateRequest` |
| Transport | `@aws-sdk/client-sfn` `StartSyncExecutionCommand` (Express) | Synchronous, no new endpoint |
| Testability | Small `RateLimiterClient` interface injected into `BedrockSummarizer`; `SfnRateLimiterClient` takes a `{ send }` SFN client | Unit tests use fakes |
| Failure mode | Fail closed on SFN error, `FAILED`/`TIMED_OUT` status, abort, or unparseable output | Cost control is the purpose |
| No ARN configured | Skip the check | Keeps local `npm start` working; deployed Lambda always sets the ARN |
| Router module | Keep module block, output, and argument; variable becomes optional | Least change; `terraform validate` still passes |

## Components and Interfaces

### Rate limiter state machine (`terraform/bedrock-cost-management/rate-limiter-state-machine.tf`, modified)

Changes only:
- `ValidateRequest` condition: drop `$exists($states.input.prompt)`. Update `InvalidRequest` cause text to "modelId must be a non-empty string other than DEFAULT".
- `CheckBudget` default goes to a new `Allowed` state instead of `InvokeModelRouter`.
- Remove `InvokeModelRouter`, `CheckRouterResult`, `ReturnResult`, and `ModelRouterFailed`.
- Add `Allowed` (`Succeed`, JSONata `Output`):

```json
{ "allowed": true, "modelId": "<id>", "usage": { "input": 0, "output": 0 }, "limit": { "input": 1000000, "output": 200000 } }
```

- Change `BudgetExceeded` from `Fail` to `Succeed` with `Output`:

```json
{ "allowed": false, "reason": "BUDGET_EXCEEDED", "exceeded": ["input"], "modelId": "<id>", "usage": { "input": 5, "output": 1 }, "limit": { "input": 5, "output": 30 } }
```

`exceeded` lists the dimensions where `usage >= limit`.
- IAM: remove the `StartModelRouter` statement. Update the header comment. Everything else (month-window, getMetricData, limits `GetItem`, log delivery) is unchanged.

### Variables (`terraform/bedrock-cost-management/variables.tf`, modified)

`model_router_state_machine_arn`: `default = null`, description says it is no longer used by the rate limiter.

### Rate limiter client (`src/rateLimiterClient.ts`, new)

```typescript
import { SFNClient, StartSyncExecutionCommand } from "@aws-sdk/client-sfn";

export type BudgetVerdict =
  | { allowed: true }
  | {
      allowed: false;
      /** BUDGET_EXCEEDED from the state machine, or CHECK_FAILED when the check itself failed. */
      reason: "BUDGET_EXCEEDED" | "CHECK_FAILED";
      exceeded?: Array<"input" | "output">;
      usage?: { input: number; output: number };
      limit?: { input: number; output: number };
      message?: string;
    };

export interface RateLimiterClient {
  check(modelId: string): Promise<BudgetVerdict>; // never throws
}

export const RATE_LIMITER_TIMEOUT_MS = 10_000;

/** Parses the state machine output string. Never throws. */
export function parseVerdict(output: string | undefined): BudgetVerdict;

export class SfnRateLimiterClient implements RateLimiterClient {
  constructor(
    private readonly sfn: Pick<SFNClient, "send">,
    private readonly stateMachineArn: string,
    private readonly timeoutMs: number = RATE_LIMITER_TIMEOUT_MS
  ) {}
  check(modelId: string): Promise<BudgetVerdict>;
}
```

### Summarizer (`src/summarizer.ts`, modified)

```typescript
export class BudgetExceededError extends Error {
  readonly code = "BUDGET_EXCEEDED";
  constructor(readonly verdict: Extract<BudgetVerdict, { allowed: false }>) // message names the exceeded dimension(s)
}
export class BudgetCheckError extends Error {
  readonly code = "BUDGET_CHECK_FAILED"; // fail closed
}

export class BedrockSummarizer implements Summarizer {
  constructor(
    client: BedrockRuntimeClient,
    modelId: string,
    rateLimiter?: RateLimiterClient   // new, optional
  )
}
```

`MockSummarizer` and the existing streaming code are unchanged.

### Config (`src/config.ts`, modified)

Adds `rateLimiterStateMachineArn?: string` read from `RATE_LIMITER_STATE_MACHINE_ARN`. An empty string counts as unset.

### Wiring (`src/server.ts`, `terraform/lambda/handler.ts`, modified)

When `config.rateLimiterStateMachineArn` is set, build `new SfnRateLimiterClient(new SFNClient({ region }), arn)` and pass it to `BedrockSummarizer`. In both `streamSummary` functions, the SSE `error` event includes `code` when the thrown error has a string `code`.

### Terraform for the web app (`terraform/lambda.tf`, `terraform/iam.tf`, modified)

- `lambda.tf`: add `RATE_LIMITER_STATE_MACHINE_ARN = module.bedrock_cost_sentry.rate_limiter_state_machine_arn` to the environment.
- `iam.tf`: new policy granting `states:StartSyncExecution` on that ARN only.
- `@aws-sdk/client-sfn` is covered by the existing `--external:@aws-sdk/*` bundling flag.

## Data Models

```typescript
// Request to the state machine
interface RateLimiterInput { modelId: string }

// StartSyncExecution response fields used
interface SyncResult { status?: "SUCCEEDED" | "FAILED" | "TIMED_OUT"; output?: string; error?: string; cause?: string }
```

**Limits table item** (existing, unchanged): partition key `modelId`; `limit` map with numeric `input` and `output`; the `DEFAULT` item is the fallback. Seeded from `default_limit` and `model_limits`.

**SSE error event:** `{ "type": "error", "error": "<message>", "stage": "summarization", "code": "BUDGET_EXCEEDED" }`. `code` is omitted for errors without one.

**Validation rules**
- `modelId` is a non-empty string and not `DEFAULT` (enforced by the state machine).
- `parseVerdict` returns `allowed: true` only when the parsed output is an object whose `allowed` is exactly `true`. `allowed: false` with `reason: "BUDGET_EXCEEDED"` maps to `BUDGET_EXCEEDED`. Anything else maps to `CHECK_FAILED`.

## Key Functions with Formal Specifications

### `parseVerdict(output)`
**Preconditions:** none (input is untrusted).
**Postconditions:** never throws. Returns `{ allowed: true }` iff `output` is a JSON object with `allowed === true`. Returns `reason: "BUDGET_EXCEEDED"` iff the object has `allowed === false` and `reason === "BUDGET_EXCEEDED"`. Every other input (undefined, invalid JSON, wrong shape) returns `{ allowed: false, reason: "CHECK_FAILED" }`.

### `SfnRateLimiterClient.check(modelId)`
**Preconditions:** `stateMachineArn` is an Express state machine ARN.
**Postconditions:** never throws. Sends one `StartSyncExecutionCommand` with `input = JSON.stringify({ modelId })` and an abort signal after `timeoutMs`. Returns `parseVerdict(output)` only when `status === "SUCCEEDED"`. For an SDK error, abort, `FAILED`, `TIMED_OUT`, or a missing status, returns `CHECK_FAILED` with the `error` or a generic message. It does not log the document text (it never sees it).

### `BedrockSummarizer.summarize(text)`
**Postconditions:**
- With a `RateLimiterClient`, `InvokeModelWithResponseStream` is called only after `check` returned `allowed: true`.
- `BUDGET_EXCEEDED` throws `BudgetExceededError`; `CHECK_FAILED` throws `BudgetCheckError`. Nothing is yielded before the throw.
- Without a `RateLimiterClient`, behavior is identical to today.

## Algorithmic Pseudocode

```typescript
// BedrockSummarizer.summarize
async function* summarize(text: string): AsyncIterable<string> {
  if (this.rateLimiter) {
    const v = await this.rateLimiter.check(this.modelId);       // never throws
    if (!v.allowed) {
      throw v.reason === "BUDGET_EXCEEDED"
        ? new BudgetExceededError(v)
        : new BudgetCheckError(v.message);
    }
  }
  // ...existing InvokeModelWithResponseStream code, unchanged...
}

// SfnRateLimiterClient.check
async function check(modelId: string): Promise<BudgetVerdict> {
  const ac = new AbortController();
  const timer = setTimeout(() => ac.abort(), this.timeoutMs);
  try {
    const r = await this.sfn.send(
      new StartSyncExecutionCommand({ stateMachineArn: this.stateMachineArn, input: JSON.stringify({ modelId }) }),
      { abortSignal: ac.signal }
    );
    if (r.status !== "SUCCEEDED") return failed(r.error ?? r.status ?? "unknown");
    return parseVerdict(r.output);
  } catch (e) {
    return failed(e instanceof Error ? e.message : String(e));
  } finally {
    clearTimeout(timer);
  }
}
```

The state machine's budget comparison is unchanged: over budget iff `inputUsage >= inputLimit or outputUsage >= outputLimit`.

## Example Usage

```typescript
const rateLimiter = config.rateLimiterStateMachineArn
  ? new SfnRateLimiterClient(new SFNClient({ region: config.awsRegion }), config.rateLimiterStateMachineArn)
  : undefined;
const summarizer = new BedrockSummarizer(bedrock, config.bedrockModelId, rateLimiter);
```

Manual run of the rate limiter:

```
aws stepfunctions start-sync-execution --state-machine-arn <arn> --input '{"modelId":"<model id>"}'
```

## Correctness Properties

### Property 1: Summarizer never calls Bedrock unless allowed
**Validates: Requirements 4.2, 4.3, 5.1**
For any `BudgetVerdict` with `allowed: false`, `summarize` throws before yielding and the Bedrock client's `send` is never called. `BUDGET_EXCEEDED` throws `BudgetExceededError`.

### Property 2: Verdict parsing is total and strict
**Validates: Requirements 4.4, 5.2**
For any string or `undefined`, `parseVerdict` does not throw, and returns `allowed: true` only when the input parses to an object with `allowed === true`.

### Property 3: Client fails closed
**Validates: Requirements 5.1, 5.2, 5.3**
For any thrown SDK error, abort, `FAILED` or `TIMED_OUT` status, or unparseable output, `SfnRateLimiterClient.check` returns `allowed: false` and does not throw.

### Property 4: No check configured, no change
**Validates: Requirements 4.5, 6.2**
Without a `RateLimiterClient`, `BedrockSummarizer` produces the same output as before and makes no state machine call.

### Property 5: Allowed path is unchanged
**Validates: Requirements 4.6**
When the verdict is `allowed: true`, the yielded text equals the text yielded by the same Bedrock stream without a rate limiter.

### Property 6: Budget rule (state machine)
**Validates: Requirements 1.2, 1.3, 2.1**
The state machine returns `allowed: false` iff input usage >= input limit or output usage >= output limit. This runs inside Step Functions, so it is checked by the smoke test (with low limits) rather than by an automated unit test.

## Error Handling

| Scenario | Source | Result |
|---|---|---|
| Budget used up | State machine `BudgetExceeded` verdict | `BudgetExceededError`, SSE error with `code: "BUDGET_EXCEEDED"` |
| Invalid `modelId` | State machine `Fail` (`InvalidRequest`) | `BudgetCheckError`, SSE error with `code: "BUDGET_CHECK_FAILED"` |
| No limit and no `DEFAULT` | `Fail` (`NoBudgetConfigured`) | same as above |
| CloudWatch or DynamoDB failure | `Fail` (`UsageUnavailable`) | same as above |
| SFN call error, abort after 10 s, `TIMED_OUT`, bad output | Client | same as above |

The check runs inside the lazy summary stream, after the SSE response has started. The caller therefore sees an SSE `error` event (stage `summarization`) and not an HTTP 4xx. The messages are "Monthly token budget exceeded (input)." and "Budget check failed." and contain no document content.

## Testing Strategy

- **Unit (Vitest):** `parseVerdict` (valid allowed, valid exceeded, invalid JSON, wrong shape, undefined). `SfnRateLimiterClient` with a fake `{ send }` (SUCCEEDED allowed, SUCCEEDED exceeded, FAILED, TIMED_OUT, thrown error, abort, malformed output, input contains only `modelId`). `BedrockSummarizer` with a fake `RateLimiterClient` and fake Bedrock client (denied: `send` not called, correct error type; allowed: unchanged streaming; no client: unchanged). `resolveConfig` reads `RATE_LIMITER_STATE_MACHINE_ARN`.
- **Property-based (fast-check):** properties 1 to 3 above.
- **Terraform:** `terraform validate` in `terraform/` and `terraform/bedrock-cost-management/`.
- **Smoke test after `terraform apply`:** run the state machine with the CLI for a model under its limit (expect `allowed: true`), then set a very low limit through `model_limits` and confirm `allowed: false` with `BUDGET_EXCEEDED`. Confirm Bedrock publishes metrics under the configured model id (see Known limitations). Then call the web app and confirm the SSE error event.

## Performance Considerations

The check adds one synchronous Express execution (a Lambda call, a CloudWatch query, and one or two DynamoDB reads) before the first streamed token, typically a few hundred milliseconds. The client aborts after 10 s, which is inside the web Lambda's 30 s timeout and the 30 s summarizer timeout.

## Security Considerations

- The web app Lambda role gets `states:StartSyncExecution` on the rate limiter ARN only.
- The state machine input is only the `modelId` from server config, never user text. Logging stays at `ERROR` level without execution data.
- Fail closed on every error.
- The rate limiter role no longer needs `states:StartSyncExecution` on the router.

## Dependencies

- `@aws-sdk/client-sfn` (new, runtime; external in the esbuild bundle).
- Dev: `vitest`, `fast-check`.
- Terraform: edits to `rate-limiter-state-machine.tf`, `variables.tf`, `terraform/lambda.tf`, `terraform/iam.tf`. `terraform/model-router/` is untouched.
