import { describe, it, expect } from "vitest";
import fc from "fast-check";
import { parseVerdict } from "./rateLimiterClient";

describe("parseVerdict", () => {
  it("returns allowed for an allowed output", () => {
    expect(parseVerdict(JSON.stringify({ allowed: true }))).toEqual({ allowed: true });
  });

  it("returns BUDGET_EXCEEDED with details", () => {
    const out = JSON.stringify({
      allowed: false,
      reason: "BUDGET_EXCEEDED",
      exceeded: ["input", "bogus", "output"],
      usage: { input: 10, output: 5 },
      limit: { input: 8, output: 20 },
      message: "over budget",
    });
    expect(parseVerdict(out)).toEqual({
      allowed: false,
      reason: "BUDGET_EXCEEDED",
      exceeded: ["input", "output"],
      usage: { input: 10, output: 5 },
      limit: { input: 8, output: 20 },
      message: "over budget",
    });
  });

  it("returns CHECK_FAILED for invalid JSON", () => {
    const v = parseVerdict("not json {");
    expect(v).toMatchObject({ allowed: false, reason: "CHECK_FAILED" });
  });

  it.each([
    ["wrong shape object", JSON.stringify({ foo: "bar" })],
    ["array", "[]"],
    ["null", "null"],
    ["string", '"hi"'],
    ["allowed false with unknown reason", JSON.stringify({ allowed: false, reason: "X" })],
  ])("returns CHECK_FAILED for %s", (_name, output) => {
    expect(parseVerdict(output)).toMatchObject({ allowed: false, reason: "CHECK_FAILED" });
  });

  it("returns CHECK_FAILED for undefined output", () => {
    expect(parseVerdict(undefined)).toMatchObject({ allowed: false, reason: "CHECK_FAILED" });
  });
});

describe("Property 2: Verdict parsing is total and strict", () => {
  /** Reference oracle: true only if the input parses to an object with allowed === true. */
  function oracleAllowed(input: string | undefined): boolean {
    if (typeof input !== "string") return false;
    try {
      const p: unknown = JSON.parse(input);
      return (
        typeof p === "object" && p !== null && !Array.isArray(p) &&
        (p as Record<string, unknown>).allowed === true
      );
    } catch {
      return false;
    }
  }

  // **Validates: Requirements 4.4, 5.2**
  it("never throws and allows only when input parses to an object with allowed === true", () => {
    fc.assert(
      fc.property(fc.option(fc.string(), { nil: undefined }), (input) => {
        const v = parseVerdict(input);
        expect(v.allowed).toBe(oracleAllowed(input));
      })
    );
  });

  // **Validates: Requirements 4.4, 5.2**
  it("allows only when a generated JSON object has allowed === true", () => {
    fc.assert(
      fc.property(
        fc.record({ allowed: fc.anything() }, { requiredKeys: [] }),
        fc.dictionary(fc.string(), fc.jsonValue()),
        (base, extra) => {
          const obj = { ...extra, ...base };
          const v = parseVerdict(JSON.stringify(obj));
          expect(v.allowed).toBe((obj as Record<string, unknown>).allowed === true);
          if (!v.allowed) {
            expect(["BUDGET_EXCEEDED", "CHECK_FAILED"]).toContain(v.reason);
          }
        }
      )
    );
  });
});
