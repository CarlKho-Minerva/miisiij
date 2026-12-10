import { describe, expect, it } from "vitest";
import { clockDuration, durationWords, fileSize, initials, timerWords } from "./format";

describe("format", () => {
  it("durations", () => {
    expect(durationWords(500)).toBe("less than a minute");
    expect(durationWords(30_000)).toBe("30 seconds");
    expect(durationWords(60_000)).toBe("1 minute");
    expect(durationWords(3_600_000)).toBe("1 hour");
    expect(clockDuration(62_000)).toBe("1:02");
    expect(clockDuration(3_723_000)).toBe("1:02:03");
  });
  it("timers and sizes", () => {
    expect(timerWords(0)).toBe("off");
    expect(timerWords(604_800)).toBe("1 week");
    expect(timerWords(28_800)).toBe("8 hours");
    expect(fileSize(2048)).toBe("2 KB");
    expect(fileSize(5 * 1024 * 1024)).toBe("5.0 MB");
    expect(initials("mira lopez")).toBe("ML");
    expect(initials("  ")).toBe("?");
  });
});
