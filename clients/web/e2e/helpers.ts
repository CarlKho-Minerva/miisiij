import { execFileSync } from "node:child_process";
import { mkdirSync, writeFileSync, readFileSync, existsSync } from "node:fs";
import { expect, type Browser, type BrowserContext, type Page } from "@playwright/test";

const ROOT = new URL("../../../", import.meta.url).pathname;
const SERVER_BIN = process.env.MIISIIJ_SERVER_BIN ? new URL(process.env.MIISIIJ_SERVER_BIN, `file://${ROOT}`).pathname : `${ROOT}target-srv/release/miisiij-server`;
const DATA_DIR = `${ROOT}.dev-data-7490`;

/** A fresh server invitation (no inviter), from the server's own CLI. */
export function mintInvite(uses = 1): string {
  const out = execFileSync(SERVER_BIN, ["invite", "--uses", String(uses), "--days", "1"], {
    env: { ...process.env, MIISIIJ_DATA_DIR: DATA_DIR },
    encoding: "utf8",
  });
  return out.trim().split(/\s+/)[0];
}

export function uniq(prefix: string): string {
  return `${prefix}_${Date.now().toString(36).slice(-5)}${Math.floor(Math.random() * 1000)}`;
}

export interface User {
  ctx: BrowserContext;
  page: Page;
  name: string;
  username: string;
}

export async function newPage(browser: Browser, opts: { debug?: boolean; ctx?: BrowserContext } = {}): Promise<{ ctx: BrowserContext; page: Page }> {
  const ctx = opts.ctx ?? (await browser.newContext({ viewport: { width: 1200, height: 820 } }));
  const page = await ctx.newPage();
  page.on("pageerror", (e) => console.log(`[pageerror ${page.url()}]`, e.message));
  page.on("console", (m) => {
    if (process.env.E2E_CONSOLE) return console.log(`[${m.type()}]`, m.text().slice(0, 400));
    if (m.type() === "error" && !/Failed to load resource|livekit|WebSocket|ERR_INTERNET_DISCONNECTED|net::|Decryption failed/.test(m.text())) console.log("[console.error]", m.text().slice(0, 300));
  });
  if (opts.debug) await page.goto("/?debug=1");
  return { ctx, page };
}

/** Signs up through the typed-code path (the first person on a server). */
export async function signUpWithCode(browser: Browser, name: string, opts: { debug?: boolean; ctx?: BrowserContext } = {}): Promise<User> {
  const { ctx, page } = await newPage(browser, opts);
  const username = uniq(name.toLowerCase());
  await page.goto(opts.debug ? "/?debug=1" : "/");
  await page.getByRole("button", { name: /I have an invitation/ }).click();
  await page.getByLabel("Link or code").fill(mintInvite());
  await page.getByRole("button", { name: "Continue" }).click();
  await page.getByLabel("Your name").fill(name);
  await page.getByRole("button", { name: "Continue" }).click();
  await page.getByLabel("Username").fill(username);
  await page.getByRole("button", { name: "Create my account" }).click();
  await page.getByRole("button", { name: "Open Miisiij" }).click();
  await expect(page.getByRole("button", { name: "Settings" })).toBeVisible();
  return { ctx, page, name, username };
}

/** `inviter` makes an invitation link; a new person opens it and signs up. */
export async function inviteAndJoin(browser: Browser, inviter: User, name: string, opts: { debug?: boolean; ctx?: BrowserContext } = {}): Promise<User> {
  const url = await makeInviteLink(inviter.page);
  const { ctx, page } = await newPage(browser, opts);
  const username = uniq(name.toLowerCase());
  const u = new URL(url);
  await page.goto(`${u.pathname}${opts.debug ? "?debug=1" : ""}${u.hash}`);
  await expect(page.getByRole("heading", { name: `${inviter.name} invited you` })).toBeVisible();
  await page.getByLabel("Your name").fill(name);
  await page.getByRole("button", { name: "Continue" }).click();
  await page.getByLabel("Username").fill(username);
  await page.getByRole("button", { name: "Create my account" }).click();
  // Connected at once: the chat with the inviter opens.
  await expect(page.getByRole("region", { name: `Conversation with ${inviter.name}` })).toBeVisible();
  return { ctx, page, name, username };
}

export async function makeInviteLink(page: Page): Promise<string> {
  await page.getByRole("button", { name: /Start a conversation/ }).click();
  await page.getByRole("dialog").getByRole("button", { name: "Invite someone" }).click();
  const link = page.getByTestId("invite-url");
  await expect(link).toContainText("/i/");
  const url = (await link.innerText()).trim();
  await page.getByRole("button", { name: "Close" }).click();
  return url;
}

export async function openChat(page: Page, title: string) {
  const region = page.getByRole("region", { name: `Conversation with ${title}` });
  if (await region.isVisible().catch(() => false)) return region;
  await page.getByRole("navigation", { name: "Conversations" }).getByRole("button", { name: new RegExp(title) }).first().click();
  await expect(region).toBeVisible();
  return region;
}

export async function send(page: Page, text: string) {
  const box = page.getByRole("textbox", { name: "Message" });
  await box.fill(text);
  await box.press("Enter");
}

export function message(page: Page, text: string) {
  return page.getByTestId("message").filter({ hasText: text });
}

// ---- measurements

const MEASURE_FILE = new URL("../test-results/measurements.json", import.meta.url).pathname;

export function stats(samples: number[]) {
  const s = [...samples].sort((a, b) => a - b);
  const q = (p: number) => s[Math.min(s.length - 1, Math.max(0, Math.ceil((p / 100) * s.length) - 1))];
  return { count: s.length, median_ms: q(50), p95_ms: q(95), worst_ms: s[s.length - 1], best_ms: s[0] };
}

export function recordMeasurement(name: string, samples: number[], extra: Record<string, unknown> = {}) {
  mkdirSync(new URL("../test-results/", import.meta.url).pathname, { recursive: true });
  const all = existsSync(MEASURE_FILE) ? JSON.parse(readFileSync(MEASURE_FILE, "utf8")) : {};
  all.environment =
    "Same machine (Apple Silicon Mac), loopback network. Miisiij server and LiveKit on 127.0.0.1, Chromium (Playwright) with fake media devices, production build served by vite preview with the server's security headers.";
  all[name] = { ...stats(samples), ...extra, measured_at: new Date().toISOString(), samples_ms: samples.map((x) => Math.round(x)) };
  writeFileSync(MEASURE_FILE, JSON.stringify(all, null, 2));
  return all[name];
}

export async function callDebug(page: Page): Promise<any> {
  return page.evaluate(() => (window as any).__miisiijCallDebug?.());
}
