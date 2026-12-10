// Bad-network call tests.
//
// Two real browsers, each in its own container, call each other through the
// real Miisiij server image while `tc netem` and `iptables` degrade one
// person's link. Every scenario records what the people would experience:
// how long until they hear each other, whether the call survives, how much
// audio had to be concealed, what happened to the video, how fast it
// recovers.
//
//   tests/netem/up.sh                 # build and start the lab
//   node tests/netem/run.mjs          # run every scenario
//   node tests/netem/run.mjs outage_3s sf_seoul   # run some
//   tests/netem/down.sh
//
// Results: tests/netem/results/latest.json and latest.md

import { execFileSync } from "node:child_process";
import { mkdirSync, writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import path from "node:path";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const { chromium } = await import(path.join(HERE, "../../clients/web/node_modules/playwright/index.mjs"));
const DOCKER_HOST = process.env.DOCKER_HOST ?? `unix://${process.env.HOME}/.colima/miisiij/docker.sock`;
const BASE = "https://server:8443";
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function link(who, ...args) {
  return execFileSync(path.join(HERE, "link.sh"), [who, ...args], { env: { ...process.env, DOCKER_HOST }, encoding: "utf8" });
}
function invite() {
  const out = execFileSync("docker", ["exec", "miisiij-netem-server-1", "sh", "-c", "MIISIIJ_DATA_DIR=/data miisiij-server invite --uses 1 --days 1"], {
    env: { ...process.env, DOCKER_HOST },
    encoding: "utf8",
  });
  return out.trim().split(/\s+/)[0];
}

// ---- the scenarios ---------------------------------------------------------
// `before` runs before the call is placed, `during` at the given second of
// the call. Delays are per direction: a person's round trip to the server is
// roughly up + down.
const SCENARIOS = [
  { name: "baseline", about: "No impairment", seconds: 20 },
  {
    name: "sf_seoul",
    about: "San Francisco to Seoul: Bob 70 ms each way, 10 ms jitter, 0.3% loss",
    seconds: 30,
    before: [["alice", "up", "delay 10ms"], ["alice", "down", "delay 10ms"], ["bob", "up", "delay 70ms 10ms distribution normal loss 0.3%"], ["bob", "down", "delay 70ms 10ms distribution normal loss 0.3%"]],
  },
  {
    name: "sf_cebu_mobile",
    about: "San Francisco to Cebu on mobile data: Bob 100 ms each way, 30 ms jitter, 1.5% loss, 1 Mbit up, 2 Mbit down",
    seconds: 30,
    before: [["alice", "up", "delay 10ms"], ["alice", "down", "delay 10ms"], ["bob", "up", "delay 100ms 30ms distribution normal loss 1.5% rate 1mbit"], ["bob", "down", "delay 100ms 30ms distribution normal loss 1.5% rate 2mbit"]],
  },
  { name: "loss_10pct", about: "Bob loses 10% of packets both ways", seconds: 30, before: [["bob", "up", "loss 10%"], ["bob", "down", "loss 10%"]] },
  {
    name: "burst_loss",
    about: "Bob's link drops packets in bursts (about 7% overall, five in a row on average)",
    seconds: 30,
    before: [["bob", "up", "loss gemodel 2% 20% 80% 0%"], ["bob", "down", "loss gemodel 2% 20% 80% 0%"]],
  },
  { name: "low_bandwidth", about: "Bob has 250 kbit/s each way, with an ordinary router queue", seconds: 45, before: [["bob", "up", "rate 250kbit delay 30ms limit 30"], ["bob", "down", "rate 250kbit delay 30ms limit 30"]] },
  { name: "low_bandwidth_deep_queue", about: "Bob has 250 kbit/s each way behind a very deep buffer, as on congested mobile data", seconds: 45, before: [["bob", "up", "rate 250kbit delay 30ms limit 1000"], ["bob", "down", "rate 250kbit delay 30ms limit 1000"]] },
  { name: "asymmetric", about: "Bob can send only 150 kbit/s but receives freely", seconds: 45, before: [["bob", "up", "rate 150kbit delay 40ms limit 30"], ["bob", "down", "delay 40ms"]] },
  {
    name: "high_latency_jitter",
    about: "Bob 300 ms each way with 80 ms jitter",
    seconds: 30,
    before: [["bob", "up", "delay 300ms 80ms distribution normal"], ["bob", "down", "delay 300ms 80ms distribution normal"]],
  },
  { name: "outage_3s", about: "Bob's network disappears for 3 seconds mid-call", seconds: 35, during: [[12, "bob", "cut"], [15, "bob", "uncut"]], outage: { at: 12, until: 15 } },
  { name: "outage_12s", about: "Bob's network disappears for 12 seconds mid-call", seconds: 50, during: [[12, "bob", "cut"], [24, "bob", "uncut"]], outage: { at: 12, until: 24 } },
  { name: "udp_blocked", about: "Bob's network blocks UDP entirely (hotel or office firewall)", seconds: 25, before: [["bob", "block-udp"]], expectRoute: "tcp" },
  { name: "udp_blocked_midcall", about: "UDP stops working for Bob mid-call", seconds: 45, during: [[12, "bob", "block-udp"]], outage: { at: 12, until: 12 }, expectRoute: "tcp" },
  { name: "network_change", about: "Bob's device gets a new address mid-call (Wi-Fi to mobile data)", seconds: 45, during: [[12, "bob", "move"]], outage: { at: 12, until: 12 } },
];

// ---- driving the web client (same roles and test ids as its own tests) -----
async function openPerson(browser, label) {
  const ctx = await browser.newContext({ viewport: { width: 1100, height: 800 }, permissions: ["microphone", "camera"], ignoreHTTPSErrors: true });
  const page = await ctx.newPage();
  page.on("pageerror", (e) => console.log(`[${label} pageerror]`, e.message));
  return { ctx, page, label };
}
const uniq = (p) => `${p}_${Date.now().toString(36).slice(-5)}${Math.floor(Math.random() * 1000)}`;

async function signUpWithCode(person, name) {
  const { page } = person;
  await page.goto(`${BASE}/?debug=1`);
  await page.getByRole("button", { name: /I have an invitation/ }).click();
  await page.getByLabel("Link or code").fill(invite());
  await page.getByRole("button", { name: "Continue" }).click();
  await page.getByLabel("Your name").fill(name);
  await page.getByRole("button", { name: "Continue" }).click();
  await page.getByLabel("Username").fill(uniq(name.toLowerCase()));
  await page.getByRole("button", { name: "Create my account" }).click();
  await page.getByRole("button", { name: "Open Miisiij" }).click();
  await page.getByRole("button", { name: "Settings" }).waitFor();
  person.name = name;
}
async function inviteLink(page) {
  await page.getByRole("button", { name: /Start a conversation/ }).click();
  await page.getByRole("dialog").getByRole("button", { name: "Invite someone" }).click();
  const el = page.getByTestId("invite-url");
  await el.waitFor();
  let url = "";
  for (let i = 0; i < 40 && !url.includes("/i/"); i++) {
    url = (await el.innerText()).trim();
    await sleep(250);
  }
  await page.getByRole("button", { name: "Close" }).click();
  return url;
}
async function joinByLink(person, url, name, inviterName) {
  const { page } = person;
  const u = new URL(url);
  await page.goto(`${BASE}${u.pathname}?debug=1${u.hash}`);
  await page.getByRole("heading", { name: `${inviterName} invited you` }).waitFor();
  await page.getByLabel("Your name").fill(name);
  await page.getByRole("button", { name: "Continue" }).click();
  await page.getByLabel("Username").fill(uniq(name.toLowerCase()));
  await page.getByRole("button", { name: "Create my account" }).click();
  await page.getByRole("region", { name: `Conversation with ${inviterName}` }).waitFor();
  person.name = name;
}
async function openChat(page, title) {
  const region = page.getByRole("region", { name: `Conversation with ${title}` });
  if (await region.isVisible().catch(() => false)) return;
  await page.getByRole("navigation", { name: "Conversations" }).getByRole("button", { name: new RegExp(title) }).first().click();
  await region.waitFor();
}
const debug = (page) => page.evaluate(() => window.__miisiijCallDebug?.()).catch(() => null);

function remote(d) {
  return d?.remotes?.find((r) => r.member) ?? null;
}

/** Resolves with the milliseconds waited once this side's inbound audio is growing, or null on timeout. */
async function waitHearing(page, timeoutMs) {
  const t0 = Date.now();
  let last = null;
  while (Date.now() - t0 < timeoutMs) {
    const r = remote(await debug(page));
    if (r && r.audioPacketsReceived > 0 && r.totalAudioEnergy > 0) {
      if (last && r.audioPacketsReceived > last.audioPacketsReceived && r.totalAudioEnergy > last.totalAudioEnergy) return Date.now() - t0;
      last = r;
    }
    await sleep(200);
  }
  return null;
}

const median = (xs) => {
  const s = xs.filter((x) => typeof x === "number" && Number.isFinite(x)).sort((a, b) => a - b);
  return s.length ? s[Math.floor(s.length / 2)] : null;
};
const mean = (xs) => {
  const s = xs.filter((x) => typeof x === "number" && Number.isFinite(x));
  return s.length ? s.reduce((a, b) => a + b, 0) / s.length : null;
};
const round = (x, d = 1) => (x == null ? null : Math.round(x * 10 ** d) / 10 ** d);

const STEADY_AFTER_S = 10;

function summarise(all, sc) {
  // The first seconds of a call are ramp-up; an outage and the seconds
  // right after it are judged by the recovery time instead.
  const outside = (t) => !sc?.outage || t < sc.outage.at || t > sc.outage.until + 6;
  const steady = all.filter((s) => s.t >= STEADY_AFTER_S && outside(s.t));
  const samples = steady.length >= 5 ? steady : all;
  const h = samples.map((s) => s.health).filter(Boolean);
  const first = h[0];
  const last = h[h.length - 1];
  const sizes = h.map((x) => x.videoIn).filter(Boolean);
  return {
    samples: h.length,
    rtt_ms: round(median(h.map((x) => x.rttMs))),
    jitter_ms: round(median(h.map((x) => x.jitterMs))),
    loss_in_pct: round(mean(h.map((x) => x.lossInPct)), 2),
    concealed_pct_mean: round(mean(h.map((x) => x.concealedPct)), 2),
    concealed_pct_worst: round(Math.max(0, ...h.map((x) => x.concealedPct ?? 0)), 2),
    audio_in_kbps: round(median(h.map((x) => x.audioInKbps))),
    video_in_kbps: round(median(h.map((x) => x.videoInKbps))),
    video_in_first: sizes[0] ? `${sizes[0].width}x${sizes[0].height}@${Math.round(sizes[0].fps)}` : null,
    video_in_smallest: sizes.length ? (() => {
      const m = sizes.reduce((a, b) => (a.width * a.height <= b.width * b.height ? a : b));
      return `${m.width}x${m.height}@${Math.round(m.fps)}`;
    })() : null,
    video_in_last: sizes.length ? `${sizes[sizes.length - 1].width}x${sizes[sizes.length - 1].height}@${Math.round(sizes[sizes.length - 1].fps)}` : null,
    freezes: last && first ? last.freezeCount - first.freezeCount : null,
    freeze_secs: last && first ? round(last.freezeSecs - first.freezeSecs, 2) : null,
    route: last?.route ?? null,
  };
}

async function runScenario(sc, alice, bob) {
  console.log(`\n== ${sc.name}: ${sc.about}`);
  for (const who of ["alice", "bob"]) link(who, "clear");
  // If a previous scenario moved Bob, bring him home.
  for (const step of sc.before ?? []) link(step[0], step[1], ...(step[2] ? step[2].split(" ") : []));
  const result = { name: sc.name, about: sc.about, ok: false, notes: [] };
  try {
    await openChat(alice.page, bob.name);
    await alice.page.getByRole("button", { name: "Video call", exact: true }).click();
    const accept = bob.page.getByTestId("accept-call");
    await accept.waitFor({ timeout: 45_000 });
    const tAccept = Date.now();
    await accept.click();
    const [aHear, bHear] = await Promise.all([waitHearing(alice.page, 60_000), waitHearing(bob.page, 60_000)]);
    result.accept_to_hearing_ms = { alice: aHear, bob: bHear };
    if (aHear == null || bHear == null) throw new Error("the two sides never heard each other");
    const d0 = await debug(bob.page);
    result.setup_reported_by_client = d0?.setup ?? null;
    result.e2ee = { alice: (await debug(alice.page))?.e2ee === true, bob: d0?.e2ee === true };
    if (!result.e2ee.alice || !result.e2ee.bob) throw new Error("the call is not end-to-end encrypted");

    const t0 = Date.now();
    const samples = { alice: [], bob: [] };
    const pending = [...(sc.during ?? [])];
    let recoveredAt = null;
    let lastGrow = { alice: Date.now(), bob: Date.now() };
    let prev = { alice: null, bob: null };
    let longestSilence = { alice: 0, bob: 0 };
    while (Date.now() - t0 < sc.seconds * 1000) {
      const sec = (Date.now() - t0) / 1000;
      while (pending.length && sec >= pending[0][0]) {
        const [, who, action, args] = pending.shift();
        console.log(`   t=${sec.toFixed(1)}s ${who} ${action} ${args ?? ""}`);
        try {
          link(who, action, ...(args ? args.split(" ") : []));
        } catch (e) {
          result.notes.push(`link ${who} ${action} failed: ${String(e.message).slice(0, 120)}`);
        }
      }
      const [da, db] = await Promise.all([debug(alice.page), debug(bob.page)]);
      const now = Date.now();
      for (const [who, d] of [["alice", da], ["bob", db]]) {
        const r = remote(d);
        samples[who].push({ t: round(sec, 2), state: d?.connectionState ?? null, active: d?.active ?? false, health: d?.health ?? null, packets: r?.audioPacketsReceived ?? null, alerts: d?.alerts ?? [] });
        if (r && prev[who] != null && r.audioPacketsReceived > prev[who]) {
          longestSilence[who] = Math.max(longestSilence[who], now - lastGrow[who]);
          lastGrow[who] = now;
        }
        if (r) prev[who] = r.audioPacketsReceived;
      }
      if (sc.outage && recoveredAt == null && sec > sc.outage.until + 0.2) {
        // Recovered once both sides have received new audio after the link came back.
        const restore = t0 + sc.outage.until * 1000;
        if (lastGrow.alice > restore && lastGrow.bob > restore) recoveredAt = Math.max(lastGrow.alice, lastGrow.bob) - restore;
      }
      await sleep(250);
    }
    const [fa, fb] = await Promise.all([debug(alice.page), debug(bob.page)]);
    result.still_in_call = { alice: fa?.active === true, bob: fb?.active === true };
    result.audio_flowing_at_end = { alice: Date.now() - lastGrow.alice < 2500, bob: Date.now() - lastGrow.bob < 2500 };
    result.longest_audio_gap_ms = longestSilence;
    result.reconnects = { alice: fa?.reconnects ?? null, bob: fb?.reconnects ?? null };
    if (sc.outage) result.recovery_ms = recoveredAt;
    result.alice = summarise(samples.alice, sc);
    result.bob = summarise(samples.bob, sc);
    result.messages_shown = { alice: [...new Set(samples.alice.flatMap((s) => s.alerts))], bob: [...new Set(samples.bob.flatMap((s) => s.alerts))] };
    if (sc.expectRoute) {
      const proto = JSON.stringify(result.bob.route ?? {}).toLowerCase();
      result.route_as_expected = proto.includes(sc.expectRoute);
    }
    // Voice counts as protected when, in the steady part of the call, at
    // most 10% of the audio either side heard had to be made up, and the
    // round trip stayed under 1.5 seconds.
    const voiceOk = (x) => (x.concealed_pct_mean ?? 0) <= 10 && (x.rtt_ms ?? 0) <= 1500;
    result.voice_protected = { alice: voiceOk(result.alice), bob: voiceOk(result.bob) };
    result.survived = result.still_in_call.alice && result.still_in_call.bob && result.audio_flowing_at_end.alice && result.audio_flowing_at_end.bob;
    result.ok = result.survived && result.voice_protected.alice && result.voice_protected.bob && (sc.expectRoute ? result.route_as_expected : true);
  } catch (e) {
    result.error = String(e.message ?? e).slice(0, 300);
  } finally {
    await alice.page.getByTestId("hangup").click({ timeout: 3000 }).catch(() => {});
    await bob.page.getByTestId("hangup").click({ timeout: 1500 }).catch(() => {});
    for (const who of ["alice", "bob"]) {
      try {
        link(who, "clear");
      } catch {}
    }
    await sleep(3000);
  }
  console.log(`   ${result.ok ? "PASS" : "FAIL"}`, JSON.stringify({ hear: result.accept_to_hearing_ms, recovery_ms: result.recovery_ms, gap: result.longest_audio_gap_ms, bob: result.bob, error: result.error }));
  return result;
}

// ---- main ------------------------------------------------------------------
const want = process.argv.slice(2);
const todo = SCENARIOS.filter((s) => want.length === 0 || want.includes(s.name));
const [ba, bb] = await Promise.all([chromium.connect("ws://127.0.0.1:9321/lab"), chromium.connect("ws://127.0.0.1:9322/lab")]);
const alice = await openPerson(ba, "alice");
const bob = await openPerson(bb, "bob");
for (const who of ["alice", "bob"]) link(who, "clear");
await signUpWithCode(alice, "Alice");
await joinByLink(bob, await inviteLink(alice.page), "Bob", "Alice");
console.log("two people signed up through the real invitation flow");

const results = [];
for (const sc of todo) {
  results.push(await runScenario(sc, alice, bob));
  // Bob may have been moved to another address; put him back for the next run.
  try {
    const where = execFileSync("docker", ["exec", "miisiij-netem-bob-1", "sh", "-c", "ip -o -4 addr show | awk '/172\\.31\\.77\\./ {split($4,a,\"/\"); print a[1]; exit}'"], { env: { ...process.env, DOCKER_HOST }, encoding: "utf8" }).trim();
    if (where && where !== "172.31.77.22") {
      link("bob", "move");
      await sleep(6000);
    }
  } catch {}
}
await ba.close();
await bb.close();

mkdirSync(path.join(HERE, "results"), { recursive: true });
const out = { ran_at: new Date().toISOString(), environment: "Three Linux containers on one private bridge network inside a virtual machine on an Apple Silicon Mac: the Miisiij server image (relay, LiveKit 1.13, Caddy) and two headless Chromium browsers with synthetic camera and microphone. Links shaped with tc netem and iptables.", results };
writeFileSync(path.join(HERE, "results/latest.json"), JSON.stringify(out, null, 2));
const yn = (b) => (b == null ? "" : b ? "yes" : "NO");
const row = (r) =>
  `| ${r.name} | ${yn(r.survived)} | ${r.voice_protected ? yn(r.voice_protected.alice && r.voice_protected.bob) : ""} | ${r.accept_to_hearing_ms ? Math.max(r.accept_to_hearing_ms.alice ?? 0, r.accept_to_hearing_ms.bob ?? 0) : "n/a"} | ${r.recovery_ms ?? ""} | ${r.bob?.concealed_pct_mean ?? ""} / ${r.alice?.concealed_pct_mean ?? ""} | ${r.bob?.rtt_ms ?? ""} | ${r.bob?.audio_in_kbps ?? ""} | ${r.bob?.video_in_kbps ?? ""} | ${r.bob?.video_in_smallest ?? ""} | ${r.bob?.freeze_secs ?? ""} | ${r.bob?.route?.protocol ?? ""} | ${r.error ?? ""} |`;
const md = ["| Scenario | Call survived | Voice protected | Accept to both hearing (ms) | Recovery after the link returned (ms) | Audio made up, Bob / Alice (%) | Bob round trip (ms) | Bob audio in (kbit/s) | Bob video in (kbit/s) | Bob smallest video | Bob video frozen (s) | Bob route | Error |", "|---|---|---|---|---|---|---|---|---|---|---|---|---|", ...results.map(row)].join("\n");
writeFileSync(path.join(HERE, "results/latest.md"), md + "\n");
console.log("\n" + md);
process.exit(results.every((r) => r.ok) ? 0 : 1);
