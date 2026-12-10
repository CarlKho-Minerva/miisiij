import { describe, expect, it } from "vitest";
import { doorFrom, isSignupRefusal, suggestFamilyName, welcomeCopy } from "./welcome";

describe("the welcome screen's door", () => {
  it("is open only when the server says open_signup: true", () => {
    expect(doorFrom({ ok: true, info: { open_signup: true } })).toBe("open");
    expect(welcomeCopy("open").startNew).toBe(true);
    expect(welcomeCopy("open").lead).toContain("Your keys are made in this browser and never leave it.");
  });

  it("is closed when the server says false or leaves the field out", () => {
    expect(doorFrom({ ok: true, info: { open_signup: false } })).toBe("closed");
    expect(doorFrom({ ok: true, info: {} })).toBe("closed");
    expect(doorFrom({ ok: true, info: null })).toBe("closed");
  });

  it("is closed, with the screen as it always was, when the server cannot be reached or has not answered", () => {
    expect(doorFrom({ ok: false })).toBe("closed");
    expect(doorFrom(null)).toBe("closed");
    const closed = welcomeCopy("closed");
    expect(closed.startNew).toBe(false);
    expect(closed.lead).toBe("A private messenger for your family. Only the people you talk to can read what you send.");
  });

  it("words have no exclamation marks and no long dashes", () => {
    for (const d of ["open", "closed"] as const) expect(welcomeCopy(d).lead).not.toMatch(/[!–—]/);
  });

  it("knows the three sign-up refusals", () => {
    expect(isSignupRefusal("signup_closed")).toBe(true);
    expect(isSignupRefusal("signup_full")).toBe(true);
    expect(isSignupRefusal("signup_limited")).toBe(true);
    expect(isSignupRefusal("invite_invalid")).toBe(false);
    expect(isSignupRefusal(undefined)).toBe(false);
  });

  it("suggests a family name from the person's name", () => {
    expect(suggestFamilyName("Ana Reyes")).toBe("Reyes family");
    expect(suggestFamilyName("Lola")).toBe("Family");
    expect(suggestFamilyName("  ")).toBe("Family");
  });
});
