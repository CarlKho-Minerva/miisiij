import { describe, expect, it } from "vitest";
import { isAppleMobile, parseFragment, parseInvite } from "./invite";

describe("parseInvite", () => {
  it("reads a one-person link with and without the inviter fragment", () => {
    expect(parseInvite("https://family.example/i/abc123xyz#uabcdef")).toEqual({ code: "abc123xyz", inviter: "uabcdef", token: null, server: "https://family.example" });
    expect(parseInvite("http://127.0.0.1:5199/i/abc123xyz")).toEqual({ code: "abc123xyz", inviter: null, token: null, server: "http://127.0.0.1:5199" });
    expect(parseInvite("family.example/i/abc123xyz#uq")).toEqual({ code: "abc123xyz", inviter: "uq", token: null, server: "https://family.example" });
  });
  it("reads a family group link: inviter and token", () => {
    expect(parseInvite("https://miisiij.example.com/i/k7f3#u2xqbc4.Tk-9_aZ")).toEqual({ code: "k7f3", inviter: "u2xqbc4", token: "Tk-9_aZ", server: "https://miisiij.example.com" });
  });
  it("ignores a fragment that is not an inviter id rather than trusting it", () => {
    expect(parseInvite("https://family.example/i/abc123xyz#<script>")).toMatchObject({ inviter: null, token: null });
    expect(parseFragment("#u12.")).toEqual({ inviter: null, token: null });
    expect(parseFragment("u12.t.t")).toEqual({ inviter: null, token: null });
  });
  it("reads a bare code and refuses junk", () => {
    expect(parseInvite("  abcdefghijklmnopqrstuvwxyz ")).toEqual({ code: "abcdefghijklmnopqrstuvwxyz", inviter: null, token: null, server: null });
    expect(parseInvite("hello there")).toBeNull();
    expect(parseInvite("")).toBeNull();
  });
});

describe("isAppleMobile", () => {
  it("knows iPhone and iPad Safari, not desktop Safari or Android", () => {
    expect(isAppleMobile("Mozilla/5.0 (iPhone; CPU iPhone OS 19_0 like Mac OS X) AppleWebKit/605.1.15 Version/19.0 Mobile Safari/604.1", 5)).toBe(true);
    expect(isAppleMobile("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 Version/19.0 Safari/605.1.15", 5)).toBe(true);
    expect(isAppleMobile("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 Version/19.0 Safari/605.1.15", 0)).toBe(false);
    expect(isAppleMobile("Mozilla/5.0 (Linux; Android 16) Chrome/150 Mobile Safari/537.36", 5)).toBe(false);
  });
});
