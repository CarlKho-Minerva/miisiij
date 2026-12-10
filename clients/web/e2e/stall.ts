// A real one-sided network drop for one person in a call. Chrome's offline
// emulation does not touch WebRTC, so instead this person runs in their
// own Chrome, and the test freezes that Chrome's network-service process
// (SIGSTOP), which owns every socket it has: HTTP, WebSockets and the
// WebRTC UDP and TCP sockets. Nothing leaves or reaches that browser until
// SIGCONT. Packets that arrive meanwhile wait in the kernel's socket buffer
// and come in late, as after a Wi-Fi blackout.
import { execFileSync } from "node:child_process";
import { mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { chromium, type BrowserContext } from "@playwright/test";

export interface StallableBrowser {
  ctx: BrowserContext;
  stall(ms: number): Promise<void>;
  close(): Promise<void>;
}

export async function launchStallable(): Promise<StallableBrowser> {
  const dir = mkdtempSync(join(tmpdir(), "miisiij-stall-"));
  const ctx = await chromium.launchPersistentContext(dir, {
    viewport: { width: 1200, height: 820 },
    permissions: ["microphone", "camera"],
    args: ["--use-fake-device-for-media-stream", "--use-fake-ui-for-media-stream", "--autoplay-policy=no-user-gesture-required", "--allow-loopback-in-peer-connection"],
  });
  const pid = (): number => {
    const ps = execFileSync("ps", ["-axww", "-o", "pid=,ppid=,command="], { encoding: "utf8" })
      .split("\n")
      .map((l) => l.trim().match(/^(\d+)\s+(\d+)\s+(.*)$/))
      .filter((m): m is RegExpMatchArray => !!m);
    const main = ps.find((m) => m[3].includes(`--user-data-dir=${dir}`) && !m[3].includes("--type="));
    if (!main) throw new Error("could not find this browser's main process");
    const net = ps.find((m) => m[2] === main[1] && m[3].includes("network.mojom.NetworkService"));
    if (!net) throw new Error("could not find this browser's network process");
    return Number(net[1]);
  };
  return {
    ctx,
    async stall(ms: number) {
      const p = pid();
      process.kill(p, "SIGSTOP");
      try {
        await new Promise((r) => setTimeout(r, ms));
      } finally {
        process.kill(p, "SIGCONT");
      }
    },
    close: () => ctx.close(),
  };
}
