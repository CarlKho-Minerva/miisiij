// A participant who has a valid LiveKit token for the call's room (minted
// with the LiveKit CLI and the dev keys) but not the call's key. It runs
// livekit-client directly on a bare test page and reports what it can
// decode.
import { execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { chromium, type Page } from "@playwright/test";

const LK_DIST = new URL("../node_modules/livekit-client/dist/", import.meta.url).pathname;

export function mintLiveKitToken(room: string, identity: string): string {
  const out = execFileSync(
    "lk",
    ["token", "create", "--api-key", "devkey", "--api-secret", "devsecret-devsecret-devsecret-00", "--join", "--room", room, "--identity", identity, "--valid-for", "10m"],
    { encoding: "utf8", env: { ...process.env, LK_NO_SKILLS_PROMPT: "1" }, stdio: ["ignore", "pipe", "ignore"] },
  );
  const m = out.match(/(eyJ[\w-]+\.[\w-]+\.[\w-]+)/);
  if (!m) throw new Error(`lk token create gave no token: ${out}`);
  return m[1];
}

const PAGE = `<!doctype html><meta charset="utf-8"><title>intruder</title><script type="module">
import { Room, RoomEvent, ExternalE2EEKeyProvider } from "/__intruder/lk.mjs";
window.start = async (url, token, key) => {
  const keyProvider = new ExternalE2EEKeyProvider();
  await keyProvider.setKey(key);
  const room = new Room({ e2ee: { keyProvider, worker: new Worker("/__intruder/e2ee.mjs", { type: "module" }) } });
  window.decryptErrors = 0;
  room.on(RoomEvent.EncryptionError, () => window.decryptErrors++);
  room.on(RoomEvent.TrackSubscribed, (track) => { if (track.kind === "audio") document.body.appendChild(track.attach()); });
  await room.setE2EEEnabled(true);
  await room.connect(url, token);
  await room.localParticipant.setMicrophoneEnabled(true);
  window.room = room;
  return room.localParticipant.identity;
};
window.inbound = async () => {
  const out = [];
  for (const p of window.room.remoteParticipants.values()) {
    for (const pub of p.trackPublications.values()) {
      if (!pub.track) continue;
      const r = await pub.track.getRTCStatsReport();
      r?.forEach((s) => { if (s.type === "inbound-rtp") out.push({ who: p.identity, kind: s.kind, packetsReceived: s.packetsReceived ?? 0, totalAudioEnergy: s.totalAudioEnergy ?? 0, framesDecoded: s.framesDecoded ?? 0 }); });
    }
  }
  return { tracks: out, decryptErrors: window.decryptErrors };
};
</script>`;

export async function joinAsIntruder(room: string, wrongKey: string): Promise<Page> {
  // Its own browser: its page is served by the test (not from an address),
  // so Chrome's local-network check would block it from reaching loopback.
  const browser = await chromium.launch({
    args: ["--use-fake-device-for-media-stream", "--use-fake-ui-for-media-stream", "--allow-loopback-in-peer-connection", "--autoplay-policy=no-user-gesture-required", "--disable-features=LocalNetworkAccessChecks"],
  });
  const ctx = await browser.newContext({ permissions: ["microphone"] });
  const page = await ctx.newPage();
  await page.route("**/__intruder/**", async (route) => {
    const path = new URL(route.request().url()).pathname;
    if (path.endsWith("/page")) return route.fulfill({ contentType: "text/html", body: PAGE });
    if (path.endsWith("/lk.mjs")) return route.fulfill({ contentType: "text/javascript", body: readFileSync(LK_DIST + "livekit-client.esm.mjs", "utf8") });
    if (path.endsWith("/e2ee.mjs")) return route.fulfill({ contentType: "text/javascript", body: readFileSync(LK_DIST + "livekit-client.e2ee.worker.mjs", "utf8") });
    return route.abort();
  });
  await page.goto("http://127.0.0.1:5199/__intruder/page");
  const token = mintLiveKitToken(room, "intruder-without-key");
  await page.evaluate(([t, k]) => (window as any).start("ws://127.0.0.1:5199", t, k), [token, wrongKey]);
  return page;
}
