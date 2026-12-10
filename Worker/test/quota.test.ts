import { describe, expect, it } from "vitest";
import { chargeSeconds, checkQuota, nextUtcMidnightSeconds, parseIntVar, parsePolish, sanitizeLanguage, utcDay } from "../src/quota";

describe("quota", () => {
  it("uses UTC day", () => {
    expect(utcDay(Date.UTC(2026, 0, 2, 23, 59))).toBe("2026-01-02");
    expect(nextUtcMidnightSeconds(Date.UTC(2026, 0, 2, 23, 59))).toBe(Date.UTC(2026, 0, 3) / 1000);
  });
  it("charges last word end rounded up", () => {
    expect(chargeSeconds({ words: [{ end: 1.2 }, { end: 7.01 }, { end: 3 }] }, 1_000_000)).toBe(8);
  });
  it("falls back to size estimate and minimum 1", () => {
    expect(chargeSeconds({ text: "x" }, 44 + 32000 * 5)).toBe(5);
    expect(chargeSeconds({}, 10)).toBe(1);
  });
  it("decides quota with global taking priority", () => {
    expect(checkQuota(0, 600, 0, 100)).toEqual({ allowed: true });
    expect(checkQuota(600, 600, 0, 100)).toEqual({ allowed: false, error: "device_quota" });
    expect(checkQuota(600, 600, 100, 100)).toEqual({ allowed: false, error: "global_quota" });
  });
  it("whitelists language and polish", () => {
    expect(sanitizeLanguage("zh")).toBe("zh");
    expect(sanitizeLanguage("zh-CN")).toBe("zh-CN");
    expect(sanitizeLanguage("zh&model_id=x")).toBeNull();
    expect(sanitizeLanguage("")).toBeNull();
    expect(parsePolish("true")).toBe(true);
    expect(parsePolish("yes")).toBe(false);
  });
  it("parses env ints with fallback", () => {
    expect(parseIntVar("600", 1)).toBe(600);
    expect(parseIntVar(undefined, 7)).toBe(7);
    expect(parseIntVar("-3", 7)).toBe(7);
  });
});
