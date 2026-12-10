// Measurements written to test-results/measurements.json. Same machine,
// loopback network: these are best cases, not internet numbers.
import { test, expect, type Page } from "@playwright/test";
import { callDebug, inviteAndJoin, openChat, recordMeasurement, signUpWithCode, type User } from "./helpers";
import { launchStallable } from "./stall";

test.describe.configure({ timeout: 900_000 });

test("time from Send to the message appearing on the other device (200 messages)", async ({ browser }) => {
  const nico = await signUpWithCode(browser, "Nico");
  const mira = await inviteAndJoin(browser, nico, "Mira");
  await openChat(nico.page, "Mira");
  const watch = async (p: Page) =>
    p.evaluate(() => {
      const w = window as any;
      w.__seen = {};
      new MutationObserver(() => {
        for (const el of document.querySelectorAll('[data-testid="message"]')) {
          const m = el.textContent?.match(/msr-(\d+)\./);
          if (m && !w.__seen[`msr-${m[1]}`]) w.__seen[`msr-${m[1]}`] = Date.now();
        }
      }).observe(document.body, { childList: true, subtree: true, characterData: true });
    });
  await watch(nico.page);
  await watch(mira.page);
  const samples: number[] = [];
  for (let i = 0; i < 200; i++) {
    const [from, to] = i % 2 === 0 ? [mira, nico] : [nico, mira];
    const id = `msr-${i}`;
    const box = from.page.getByRole("textbox", { name: "Message" });
    await box.fill(`measure ${id}.`);
    const t0 = Date.now();
    await box.press("Enter");
    await expect.poll(() => to.page.evaluate((k) => (window as any).__seen[k] ?? 0, id), { intervals: [20], timeout: 30_000 }).toBeGreaterThan(0);
    const t1 = await to.page.evaluate((k) => (window as any).__seen[k], id);
    samples.push(t1 - t0);
  }
  const r = recordMeasurement("send_to_appear", samples, { note: "Enter pressed in one browser context until the bubble is in the other context's DOM (MutationObserver), alternating directions. Includes encryption, the server, the WebSocket push, decryption and rendering." });
  console.log("send_to_appear", JSON.stringify({ ...r, samples_ms: undefined }));
  await nico.ctx.close();
  await mira.ctx.close();
});

async function waitCallGone(u: User) {
  await expect(u.page.getByTestId("call-screen")).toBeHidden({ timeout: 20_000 });
}

test("time from pressing Accept to the first inbound audio packet (20 calls)", async ({ browser }) => {
  const nico = await signUpWithCode(browser, "Nico", { debug: true });
  const mira = await inviteAndJoin(browser, nico, "Mira", { debug: true });
  await openChat(nico.page, "Mira");
  const firstAudio: number[] = [];
  const firstAudioCaller: number[] = [];
  for (let i = 0; i < 20; i++) {
    await nico.page.getByRole("button", { name: "Voice call" }).click();
    await mira.page.getByTestId("accept-call").click({ timeout: 30_000 });
    await expect.poll(async () => (await callDebug(mira.page)).setup?.firstAudioMs ?? null, { timeout: 30_000, intervals: [100] }).not.toBeNull();
    const d = await callDebug(mira.page);
    firstAudio.push(d.setup.firstAudioMs);
    await expect.poll(async () => (await callDebug(nico.page)).setup?.firstAudioMs ?? null, { timeout: 30_000, intervals: [100] }).not.toBeNull();
    firstAudioCaller.push((await callDebug(nico.page)).setup.firstAudioMs);
    await mira.page.getByTestId("hangup").click();
    await waitCallGone(nico);
    await waitCallGone(mira);
  }
  const r = recordMeasurement("accept_to_first_audio_packet", firstAudio, {
    note: "On the answering side: from the Accept click handler to the first inbound-rtp audio packet from the caller (getStats polled every 25 ms, so add up to 25 ms of measuring error). Includes call.accept through the engine and server, LiveKit connect, encryption setup and subscription.",
  });
  recordMeasurement("caller_start_to_first_audio_packet", firstAudioCaller, { note: "On the calling side, from pressing Call to the first inbound audio packet; includes the time the test took to press Accept." });
  console.log("accept_to_first_audio", JSON.stringify({ ...r, samples_ms: undefined }));
  await nico.ctx.close();
  await mira.ctx.close();
});

test("recovery time after a 3-second network drop during a call (10 drops)", async ({ browser }) => {
  const nicoBrowser = await launchStallable();
  const nico = await signUpWithCode(browser, "Nico", { debug: true, ctx: nicoBrowser.ctx });
  const mira = await inviteAndJoin(browser, nico, "Mira", { debug: true });
  await openChat(nico.page, "Mira");
  await nico.page.getByRole("button", { name: "Voice call" }).click();
  await mira.page.getByTestId("accept-call").click({ timeout: 30_000 });
  const energy = async (u: User) => (await callDebug(u.page)).remotes.find((r: any) => r.member)?.totalAudioEnergy ?? 0;
  await expect.poll(() => energy(nico), { timeout: 30_000 }).toBeGreaterThan(0);
  await expect.poll(() => energy(mira), { timeout: 30_000 }).toBeGreaterThan(0);
  const samples: number[] = [];
  const frozen: number[] = [];
  for (let i = 0; i < 10; i++) {
    const p0 = (await callDebug(mira.page)).remotes.find((r: any) => r.member).audioPacketsReceived;
    const stall = nicoBrowser.stall(3000);
    await mira.page.waitForTimeout(2500);
    frozen.push((await callDebug(mira.page)).remotes.find((r: any) => r.member).audioPacketsReceived - p0);
    await stall;
    const tRestore = Date.now();
    const e0Nico = await energy(nico);
    const e0Mira = await energy(mira);
    // Recovered when fresh decoded audio grows on both sides again.
    let doneNico = 0;
    let doneMira = 0;
    while ((!doneNico || !doneMira) && Date.now() - tRestore < 30_000) {
      if (!doneNico && (await energy(nico)) > e0Nico) doneNico = Date.now();
      if (!doneMira && (await energy(mira)) > e0Mira) doneMira = Date.now();
      await new Promise((r) => setTimeout(r, 20));
    }
    expect(doneNico && doneMira).toBeTruthy();
    samples.push(Math.max(doneNico, doneMira) - tRestore);
    expect((await callDebug(nico.page)).phase).toBe("active");
    await nico.page.waitForTimeout(3000);
  }
  const r = recordMeasurement("recovery_after_3s_drop", samples, {
    note: "Nico's whole browser network process was frozen for 3 s (SIGSTOP), so nothing reached or left his browser, while the call ran. Measured from the network coming back until decoded audio energy grows again on both sides. Packets that arrived during the drop waited in the kernel's socket buffer, so part of the recovery is that backlog arriving at once.",
    packets_received_by_mira_during_each_drop: frozen,
  });
  console.log("recovery", JSON.stringify({ ...r, samples_ms: undefined }), "frozen", frozen.join(","));
  await nico.page.getByTestId("hangup").click();
  await nicoBrowser.close();
  await mira.ctx.close();
});
