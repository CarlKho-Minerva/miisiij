// A real test across the real internet: two browsers on this computer sign
// up on the deployed server through the invitation flow, exchange messages,
// make an encrypted video call, and then delete their accounts.
//
//   INVITE=<code from `miisiij-server invite` on that server> node tests/live/call.mjs https://<your server>
//
// Both browsers are on the same machine, so this measures this machine to
// the server and back, not two people in two countries.
import path from "node:path";
import { fileURLToPath } from "node:url";
import { mkdirSync, writeFileSync } from "node:fs";
const HERE = path.dirname(fileURLToPath(import.meta.url));
const { chromium } = await import(path.join(HERE, "../../clients/web/node_modules/playwright/index.mjs"));
const BASE = process.argv[2];
if (!BASE) throw new Error("give the server's address, for example https://chat.example.org");
const INVITE = process.env.INVITE;
if (!INVITE) throw new Error("set INVITE to an invitation code");
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const uniq = (p) => `${p}_${Date.now().toString(36).slice(-5)}${Math.floor(Math.random() * 1000)}`;
const q = (xs, p) => { const s = [...xs].sort((a, b) => a - b); return s[Math.min(s.length - 1, Math.max(0, Math.ceil(p * s.length) - 1))]; };

const browser = await chromium.launch({ headless: true, args: ["--use-fake-device-for-media-stream", "--use-fake-ui-for-media-stream", "--autoplay-policy=no-user-gesture-required"] });
async function person() {
  const ctx = await browser.newContext({ viewport: { width: 1100, height: 800 }, permissions: ["microphone", "camera"] });
  const page = await ctx.newPage();
  page.on("pageerror", (e) => console.log("[pageerror]", e.message.slice(0, 200)));
  return { ctx, page };
}
const debug = (page) => page.evaluate(() => window.__miisiijCallDebug?.()).catch(() => null);
const remote = (d) => d?.remotes?.find((r) => r.member) ?? null;
async function waitHearing(page, ms) {
  const t0 = Date.now(); let last = null;
  while (Date.now() - t0 < ms) {
    const r = remote(await debug(page));
    if (r && r.audioPacketsReceived > 0 && r.totalAudioEnergy > 0) {
      if (last && r.audioPacketsReceived > last.audioPacketsReceived && r.totalAudioEnergy > last.totalAudioEnergy) return Date.now() - t0;
      last = r;
    }
    await sleep(150);
  }
  return null;
}
async function deleteAccount(p) {
  const { page } = p;
  await page.getByRole("button", { name: "Settings" }).click();
  await page.getByText("Sign out or delete account").first().click();
  await page.getByRole("button", { name: "Delete my account" }).click();
  await page.getByLabel("Type your username to confirm").fill(p.username);
  await page.getByRole("button", { name: "Delete everything" }).click();
  await page.getByRole("button", { name: /I have an invitation/ }).waitFor({ timeout: 30000 });
}

const out = { server: BASE, ran_at: new Date().toISOString() };
const alice = await person(); const bob = await person();
try {
  // ---- sign up through the real invitation flow
  let t = Date.now();
  alice.username = uniq("livetest_a");
  await alice.page.goto(`${BASE}/?debug=1`);
  await alice.page.getByRole("button", { name: /I have an invitation/ }).click();
  await alice.page.getByLabel("Link or code").fill(INVITE);
  await alice.page.getByRole("button", { name: "Continue" }).click();
  await alice.page.getByLabel("Your name").fill("Alice Test");
  await alice.page.getByRole("button", { name: "Continue" }).click();
  await alice.page.getByLabel("Username").fill(alice.username);
  await alice.page.getByRole("button", { name: "Create my account" }).click();
  await alice.page.getByRole("button", { name: "Open Miisiij" }).click();
  await alice.page.getByRole("button", { name: "Settings" }).waitFor();
  out.first_signup_ms = Date.now() - t;

  await alice.page.getByRole("button", { name: /Start a conversation/ }).click();
  await alice.page.getByRole("dialog").getByRole("button", { name: "Invite someone" }).click();
  const el = alice.page.getByTestId("invite-url"); await el.waitFor();
  let url = ""; for (let i = 0; i < 60 && !url.includes("/i/"); i++) { url = (await el.innerText()).trim(); await sleep(250); }
  await alice.page.getByRole("button", { name: "Close" }).click();
  out.invite_link_shape = url.replace(/\/i\/[^#]+/, "/i/<code>").replace(/#.*/, "#<inviter id>");

  t = Date.now();
  bob.username = uniq("livetest_b");
  const u = new URL(url);
  await bob.page.goto(`${BASE}${u.pathname}?debug=1${u.hash}`);
  await bob.page.getByRole("heading", { name: "Alice Test invited you" }).waitFor();
  await bob.page.getByLabel("Your name").fill("Bob Test");
  await bob.page.getByRole("button", { name: "Continue" }).click();
  await bob.page.getByLabel("Username").fill(bob.username);
  await bob.page.getByRole("button", { name: "Create my account" }).click();
  await bob.page.getByRole("region", { name: "Conversation with Alice Test" }).waitFor({ timeout: 60000 });
  out.invited_signup_to_connected_ms = Date.now() - t;

  // ---- messages, timed from Enter to visible on the other screen
  const openChat = async (page, title) => {
    const region = page.getByRole("region", { name: `Conversation with ${title}` });
    if (await region.isVisible().catch(() => false)) return;
    await page.getByRole("navigation", { name: "Conversations" }).getByRole("button", { name: new RegExp(title) }).first().click();
    await region.waitFor();
  };
  await openChat(alice.page, "Bob Test");
  const lat = [];
  for (let i = 0; i < 40; i++) {
    const [from, to] = i % 2 === 0 ? [alice, bob] : [bob, alice];
    const text = `live ${i} ${Math.random().toString(36).slice(2, 8)}`;
    const box = from.page.getByRole("textbox", { name: "Message" });
    await box.fill(text);
    const seen = to.page.waitForFunction((t) => [...document.querySelectorAll('[data-testid="message"]')].some((m) => m.textContent.includes(t)), text, { polling: 10, timeout: 30000 });
    const t0 = Date.now();
    await box.press("Enter");
    await seen;
    lat.push(Date.now() - t0);
    await sleep(150);
  }
  out.message_send_to_seen_ms = { n: lat.length, median: q(lat, 0.5), p95: q(lat, 0.95), worst: Math.max(...lat), best: Math.min(...lat) };

  // ---- an encrypted video call
  const calls = [];
  for (let i = 0; i < 5; i++) {
    await alice.page.getByRole("button", { name: "Video call", exact: true }).click();
    const accept = bob.page.getByTestId("accept-call");
    await accept.waitFor({ timeout: 45000 });
    await accept.click();
    const [a, b] = await Promise.all([waitHearing(alice.page, 60000), waitHearing(bob.page, 60000)]);
    if (a == null || b == null) throw new Error("the two sides never heard each other");
    const samples = [];
    for (let s = 0; s < (i === 0 ? 40 : 8); s++) { samples.push(await debug(bob.page)); await sleep(500); }
    const last = samples[samples.length - 1];
    const h = samples.map((x) => x?.health).filter(Boolean);
    calls.push({ accept_to_hearing_ms: { alice: a, bob: b }, e2ee: { alice: (await debug(alice.page))?.e2ee === true, bob: last?.e2ee === true }, route: last?.health?.route ?? null, rtt_ms: q(h.map((x) => x.rttMs ?? 0), 0.5), concealed_pct_worst: Math.max(0, ...h.map((x) => x.concealedPct ?? 0)), video_in: last?.health?.videoIn ?? null, frames_decoded: remote(last)?.framesDecoded ?? 0, tracks_encrypted: last?.local?.tracksEncrypted ?? null });
    await alice.page.getByTestId("hangup").click();
    await bob.page.getByTestId("call-screen").waitFor({ state: "hidden", timeout: 20000 }).catch(() => {});
    await sleep(2500);
  }
  out.calls = calls;
  const hear = calls.map((c) => Math.max(c.accept_to_hearing_ms.alice, c.accept_to_hearing_ms.bob));
  out.accept_to_both_hearing_ms = { n: hear.length, median: q(hear, 0.5), worst: Math.max(...hear), best: Math.min(...hear) };
  out.ok = calls.every((c) => c.e2ee.alice && c.e2ee.bob);
} catch (e) {
  out.error = String(e.message ?? e).slice(0, 400);
  out.ok = false;
} finally {
  // ---- leave nothing behind on the server
  out.cleanup = {};
  for (const [name, p] of [["alice", alice], ["bob", bob]]) {
    try { if (p.username) { await deleteAccount(p); out.cleanup[name] = "account deleted"; } } catch (e) { out.cleanup[name] = "NOT deleted: " + String(e.message).slice(0, 120); }
  }
  await browser.close();
}
mkdirSync(path.join(HERE, "results"), { recursive: true });
writeFileSync(path.join(HERE, "results/latest.json"), JSON.stringify(out, null, 2));
console.log(JSON.stringify(out, null, 2));
process.exit(out.ok ? 0 : 1);
