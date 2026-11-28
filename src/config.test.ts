import { describe, expect, it } from "vitest";
import { resolveConfig } from "./config";

describe("resolveConfig rateLimiterStateMachineArn", () => {
  const arn = "arn:aws:states:us-east-1:123456789012:stateMachine:rate-limiter";

  it("returns the ARN when RATE_LIMITER_STATE_MACHINE_ARN is set (6.1)", () => {
    const config = resolveConfig({ RATE_LIMITER_STATE_MACHINE_ARN: arn });
    expect(config.rateLimiterStateMachineArn).toBe(arn);
  });

  it("is undefined when the variable is unset (6.2)", () => {
    const config = resolveConfig({});
    expect(config.rateLimiterStateMachineArn).toBeUndefined();
  });

  it("is undefined when the variable is an empty string (6.2)", () => {
    const config = resolveConfig({ RATE_LIMITER_STATE_MACHINE_ARN: "" });
    expect(config.rateLimiterStateMachineArn).toBeUndefined();
  });
});
