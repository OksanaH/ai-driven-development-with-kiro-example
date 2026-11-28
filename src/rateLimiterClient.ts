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

import { SFNClient, StartSyncExecutionCommand } from "@aws-sdk/client-sfn";

export const RATE_LIMITER_TIMEOUT_MS = 10_000;

function checkFailed(message: string): BudgetVerdict {
  return { allowed: false, reason: "CHECK_FAILED", message };
}

function isTokenPair(v: unknown): v is { input: number; output: number } {
  if (typeof v !== "object" || v === null) return false;
  const o = v as Record<string, unknown>;
  return typeof o.input === "number" && typeof o.output === "number";
}

/** Parses the state machine output string. Never throws. */
export function parseVerdict(output: string | undefined): BudgetVerdict {
  try {
    if (typeof output !== "string") {
      return checkFailed("Rate limiter returned no output");
    }
    const parsed: unknown = JSON.parse(output);
    if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) {
      return checkFailed("Rate limiter returned an unexpected response");
    }
    const obj = parsed as Record<string, unknown>;

    if (obj.allowed === true) {
      return { allowed: true };
    }

    if (obj.allowed === false && obj.reason === "BUDGET_EXCEEDED") {
      const verdict: Extract<BudgetVerdict, { allowed: false }> = {
        allowed: false,
        reason: "BUDGET_EXCEEDED",
      };
      if (Array.isArray(obj.exceeded)) {
        verdict.exceeded = obj.exceeded.filter(
          (d): d is "input" | "output" => d === "input" || d === "output"
        );
      }
      if (isTokenPair(obj.usage)) {
        verdict.usage = { input: obj.usage.input, output: obj.usage.output };
      }
      if (isTokenPair(obj.limit)) {
        verdict.limit = { input: obj.limit.input, output: obj.limit.output };
      }
      if (typeof obj.message === "string") {
        verdict.message = obj.message;
      }
      return verdict;
    }

    return checkFailed("Rate limiter returned an unexpected response");
  } catch {
    return checkFailed("Rate limiter returned invalid output");
  }
}

/** Calls the rate limiter Express state machine. Fails closed; never throws. */
export class SfnRateLimiterClient implements RateLimiterClient {
  constructor(
    private readonly sfn: Pick<SFNClient, "send">,
    private readonly stateMachineArn: string,
    private readonly timeoutMs: number = RATE_LIMITER_TIMEOUT_MS
  ) {}

  async check(modelId: string): Promise<BudgetVerdict> {
    const ac = new AbortController();
    const timer = setTimeout(() => ac.abort(), this.timeoutMs);
    try {
      const r = await this.sfn.send(
        new StartSyncExecutionCommand({
          stateMachineArn: this.stateMachineArn,
          input: JSON.stringify({ modelId }),
        }),
        { abortSignal: ac.signal }
      );
      if (r.status !== "SUCCEEDED") {
        return checkFailed(r.error ?? r.status ?? "unknown");
      }
      return parseVerdict(r.output);
    } catch (e) {
      return checkFailed(e instanceof Error ? e.message : String(e));
    } finally {
      clearTimeout(timer);
    }
  }
}
