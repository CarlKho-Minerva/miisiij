// The web side of an iPhone-to-web call, on this computer, against the LOCAL
// development server only. One headless Chromium with Chromium's fake camera
// and microphone (a moving test picture and a tone), kept in one profile
// folder so the web person stays signed in between steps. The iPhone side is
// the simulator, driven separately (Debug hooks and UI tests).
//
//   WEB=http://127.0.0.1:5277 node tests/live/ios-web-call.mjs join <invitation link> [name]
//   node tests/live/ios-web-call.mjs call voice|video <seconds> [hangup]   the web person calls
//   node tests/live/ios-web-call.mjs answer <seconds> [hangup]             the web person answers
//   node tests/live/ios-web-call.mjs watch <seconds> [hangup]              an open call, sampled
//
// WEB is the web client served by `vite preview` and proxied to the local
// server (MIISIIJ_DEV_SERVER) and LiveKit (MIISIIJ_DEV_LIVEKIT). PEER is the
// iPhone person's display name (default "Ann Reviewer"). Every second the
// script prints one line of what the web side measures: the call phase,
// whether end-to-end encryption is verified, and per remote participant the
// packets and audio energy received, frames decoded and the alerts shown,
// which is how the iPhone's heartbeat ("can't hear you") shows up here.
import path from "node:path";
import { fileURLToPath } from "node:url";
import { mkdirSync } from "node:fs";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const { chromium } = await import(path.join(HERE, "../../clients/web/node_modules/playwright/index.mjs"));

const WEB = process.env.WEB ?? "http://127.0.0.1:5277";
const host = new URL(WEB).hostname;
if (host !== "127.0.0.1" && host !== "localhost") {
  console.error(`ios-web-call only talks to a development server on this computer, not ${WEB}`);
  process.exit(2);
}
const PEER = process.env.PEER ?? "Ann Reviewer";
const PROFILE = process.env.PROFILE ?? "/tmp/mii-web-profile";
const OUT = path.join(HERE, "results/ios-web-call");
mkdirSync(OUT, { recursive: true });

const [mode, ...rest] = process.argv.slice(2);
const ctx = await chromium.launchPersistentContext(PROFILE, {
  headless: true,
  serviceWorkers: "block",
  // The local server hands out LiveKit as ws://127.0.0.1:7900, which the page policy (wss: only,
  // as in production) refuses; the test browser alone ignores the policy. Production is wss:.
  bypassCSP: true,
  baseURL: WEB,
  viewport: { width: 1200, height: 820 },
  permissions: ["microphone", "camera", "notifications", "clipboard-read", "clipboard-write"],
  args: [
    "--use-fake-device-for-media-stream",
    "--use-fake-ui-for-media-stream",
    "--autoplay-policy=no-user-gesture-required",
    "--allow-loopback-in-peer-connection",
  ],
});
const page = ctx.pages()[0] ?? (await ctx.newPage());
page.on("pageerror", (e) => console.log("[pageerror]", e.message));
page.on("console", (m) => {
  if (m.type() === "error" || m.type() === "warning" || process.env.WEB_CONSOLE) console.log(`[web ${m.type()}]`, m.text().replace(/access_token=[^&'" ]*/g, "access_token=<r>").slice(0, 400));
});
const t0 = Date.now();
const stamp = () => ((Date.now() - t0) / 1000).toFixed(1).padStart(6);

async function debug() {
  return page.evaluate(() => window.__miisiijCallDebug?.()).catch(() => null);
}

function line(d) {
  if (!d || !d.active) return `phase=${d?.phase ?? "none"} (no call)`;
  const remotes = (d.remotes ?? []).map((r) =>
    `${r.member ? "member" : "other"} enc=${r.encrypted} pkts=${r.audioPacketsReceived} energy=${Number(r.totalAudioEnergy).toFixed(4)} frames=${r.framesDecoded}`,
  );
  return `phase=${d.phase} e2ee=${d.e2ee} room=${d.connectionState}/${d.connection} mic=${d.mic} sent=${d.local?.audioPacketsSent} ` +
    `localEnc=${(d.local?.tracksEncrypted ?? []).map((t) => `${t.source}:${t.encrypted}`).join(",")} key=${d.keyIndex} ` +
    `remotes=[${remotes.join(" | ")}] alerts=${JSON.stringify(d.alerts ?? [])}`;
}

async function openChat() {
  const region = page.getByRole("region", { name: `Conversation with ${PEER}` });
  if (await region.isVisible().catch(() => false)) return;
  await page.getByRole("navigation", { name: "Conversations" }).getByRole("button", { name: new RegExp(PEER) }).first().click();
  await region.waitFor({ state: "visible", timeout: 20_000 });
}

async function sample(seconds, hangup) {
  for (let i = 0; i < seconds; i++) {
    console.log(`${stamp()} ${line(await debug())}`);
    await page.waitForTimeout(1000);
  }
  await page.screenshot({ path: path.join(OUT, `${mode}-${Date.now()}.png`) });
  if (hangup) {
    await page.getByTestId("hangup").click();
    console.log(`${stamp()} web pressed End`);
    await page.waitForTimeout(3000);
    console.log(`${stamp()} ${line(await debug())}`);
  }
}

if (mode === "join") {
  const [link, name = "Mira"] = rest;
  const u = new URL(link);
  await page.goto(`${u.pathname}?debug=1${u.hash}`);
  await page.getByRole("heading", { name: new RegExp(`invited you`) }).waitFor({ timeout: 20_000 });
  await page.getByLabel("Your name").fill(name);
  await page.getByRole("button", { name: "Continue" }).click();
  await page.getByLabel("Username").fill(`${name.toLowerCase()}_${Date.now().toString(36).slice(-5)}`);
  await page.getByRole("button", { name: "Create my account" }).click();
  await page.getByRole("region", { name: `Conversation with ${PEER}` }).waitFor({ timeout: 30_000 });
  await page.screenshot({ path: path.join(OUT, "joined.png") });
  console.log(`joined as ${name}; the conversation with ${PEER} is open`);
} else {
  await page.goto("/?debug=1");
  await page.getByRole("button", { name: "Settings" }).waitFor({ timeout: 30_000 });
  const seconds = Number(rest[mode === "call" ? 1 : 0] ?? 30);
  const hangup = rest.includes("hangup");
  if (mode === "call") {
    const video = rest[0] === "video";
    await openChat();
    await page.getByRole("button", { name: video ? "Video call" : "Voice call" }).click();
    console.log(`${stamp()} web started a ${video ? "video" : "voice"} call to ${PEER}`);
  } else if (mode === "answer") {
    const accept = page.getByTestId("accept-call");
    await accept.waitFor({ state: "visible", timeout: 180_000 });
    console.log(`${stamp()} web sees the incoming call; pressing Accept`);
    await accept.click();
  }
  await sample(seconds, hangup);
  if (mode !== "watch") {
    await openChat().catch(() => {});
    const texts = await page.getByTestId("message").allInnerTexts().catch(() => []);
    console.log(`chat now ends with: ${JSON.stringify(texts.slice(-3))}`);
  }
}
await ctx.close();
