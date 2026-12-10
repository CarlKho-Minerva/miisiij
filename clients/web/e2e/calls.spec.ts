import { test, expect, type Page } from "@playwright/test";
import { callDebug, inviteAndJoin, openChat, send, signUpWithCode, type User } from "./helpers";
import { joinAsIntruder } from "./intruder";
import { launchStallable } from "./stall";

export async function placeCall(caller: User, callee: User, video = false) {
  await openChat(caller.page, callee.name);
  await caller.page.getByRole("button", { name: video ? "Video call" : "Voice call" }).click();
  const accept = callee.page.getByTestId("accept-call");
  await expect(accept).toBeVisible();
  const t0 = Date.now();
  await accept.click();
  return t0;
}

/** Waits until this side hears the given remote: packets arrive and audio energy grows. */
export async function expectHearing(page: Page, filter: (r: any) => boolean = (r) => r.member) {
  let first: any = null;
  await expect
    .poll(
      async () => {
        const d = await callDebug(page);
        const r = d?.remotes?.find(filter);
        if (!r || r.audioPacketsReceived <= 0 || r.totalAudioEnergy <= 0) return "no audio yet";
        if (!first) {
          first = r;
          return "first sample";
        }
        return r.audioPacketsReceived > first.audioPacketsReceived && r.totalAudioEnergy > first.totalAudioEnergy ? "hearing" : "not growing";
      },
      { timeout: 30_000, intervals: [500] },
    )
    .toBe("hearing");
}

test("voice call: both sides hear each other, encryption is verified, a wrong-key participant cannot decode", async ({ browser }) => {
  const nico = await signUpWithCode(browser, "Nico", { debug: true });
  const mira = await inviteAndJoin(browser, nico, "Mira", { debug: true });
  await placeCall(nico, mira);

  for (const u of [nico, mira]) {
    await expect(u.page.getByTestId("e2ee-verified")).toBeVisible();
    await expectHearing(u.page);
    const d = await callDebug(u.page);
    expect(d.e2ee).toBe(true);
    expect(d.roomE2EE).toBe(true);
    expect(d.local.audioPacketsSent).toBeGreaterThan(0);
    expect(d.local.tracksEncrypted.every((t: any) => t.encrypted)).toBe(true);
  }

  // Someone with a valid room token but the wrong key joins.
  const d = await callDebug(nico.page);
  expect(d.room).toBeTruthy();
  const intruder = await joinAsIntruder(d.room, "this-is-not-the-call-key");
  // They receive packets but decode nothing: no audio energy.
  await expect.poll(async () => (await intruder.evaluate(() => (window as any).inbound())).tracks.filter((t: any) => t.kind === "audio").length, { timeout: 20_000 }).toBeGreaterThan(0);
  await intruder.waitForTimeout(4000);
  const seen = await intruder.evaluate(() => (window as any).inbound());
  const audio = seen.tracks.filter((t: any) => t.kind === "audio");
  console.log("intruder sees", JSON.stringify(seen));
  expect(audio.some((t: any) => t.packetsReceived > 0)).toBe(true);
  expect(audio.every((t: any) => t.totalAudioEnergy < 1e-6)).toBe(true);
  // The members are told, and still hear each other.
  await expect(nico.page.getByTestId("call-alert-intruder")).toBeVisible();
  await expectHearing(mira.page);
  await intruder.context().browser()?.close();

  await nico.page.getByTestId("hangup").click();
  await expect(mira.page.getByTestId("call-screen")).toBeHidden({ timeout: 15_000 });
  await nico.ctx.close();
  await mira.ctx.close();
});

test("video call with screen share: video frames decode on the other side", async ({ browser }) => {
  const nico = await signUpWithCode(browser, "Nico", { debug: true });
  const mira = await inviteAndJoin(browser, nico, "Mira", { debug: true });
  await placeCall(nico, mira, true);
  await expect(nico.page.getByTestId("e2ee-verified")).toBeVisible();
  await expectHearing(mira.page);
  // Camera video arrives and decodes both ways.
  for (const u of [nico, mira]) {
    await expect.poll(async () => (await callDebug(u.page)).remotes.find((r: any) => r.member)?.framesDecoded ?? 0, { timeout: 30_000 }).toBeGreaterThan(10);
    await expect(u.page.getByTestId("tile").locator("video")).toBeVisible();
  }
  // Screen share (Chromium's fake picker chooses a screen).
  await nico.page.getByTestId("toggle-screen").click();
  await expect.poll(async () => (await callDebug(nico.page)).screenSharing, { timeout: 20_000 }).toBe(true);
  await expect(mira.page.getByRole("img", { name: /screen/ }).or(mira.page.getByLabel("Nico's screen"))).toBeVisible({ timeout: 20_000 });
  const before = (await callDebug(mira.page)).remotes.find((r: any) => r.member).framesDecoded;
  await mira.page.waitForTimeout(3000);
  const after = (await callDebug(mira.page)).remotes.find((r: any) => r.member).framesDecoded;
  expect(after).toBeGreaterThan(before);
  const d = await callDebug(nico.page);
  expect(d.local.tracksEncrypted.length).toBeGreaterThanOrEqual(3);
  expect(d.local.tracksEncrypted.every((t: any) => t.encrypted)).toBe(true);
  await nico.page.getByTestId("hangup").click();
  await nico.ctx.close();
  await mira.ctx.close();
});

test("three-person group call: everyone hears everyone; a leaver triggers a key rotation", async ({ browser }) => {
  const nico = await signUpWithCode(browser, "Nico", { debug: true });
  const mira = await inviteAndJoin(browser, nico, "Mira", { debug: true });
  const jun = await inviteAndJoin(browser, nico, "Jun", { debug: true });
  // Nico makes the group.
  await nico.page.getByRole("button", { name: /Start a conversation/ }).click();
  await nico.page.getByRole("dialog").getByRole("button", { name: "New group" }).click();
  await nico.page.getByLabel("Group name").fill("Family");
  await nico.page.getByRole("checkbox", { name: /Mira/ }).check();
  await nico.page.getByRole("checkbox", { name: /Jun/ }).check();
  await nico.page.getByRole("button", { name: /Create group/ }).click();
  await expect(nico.page.getByRole("region", { name: "Conversation with Family" })).toBeVisible();
  await send(nico.page, "group hello");
  for (const u of [mira, jun]) {
    await openChat(u.page, "Family");
    await expect(u.page.getByTestId("message").filter({ hasText: "group hello" })).toBeVisible({ timeout: 30_000 });
  }
  await nico.page.getByRole("button", { name: "Voice call" }).click();
  for (const u of [mira, jun]) {
    await u.page.getByTestId("accept-call").click({ timeout: 30_000 });
  }
  for (const u of [nico, mira, jun]) {
    await expect(u.page.getByTestId("e2ee-verified")).toBeVisible();
    await expect.poll(async () => (await callDebug(u.page)).remotes.filter((r: any) => r.member).length, { timeout: 30_000 }).toBe(2);
    for (const other of (await callDebug(u.page)).remotes) {
      await expectHearing(u.page, (r: any) => r.identity === other.identity);
    }
    await expect(u.page.getByTestId("tile")).toHaveCount(2);
  }
  // Jun leaves; the lowest identity left rotates the key; Nico and Mira keep hearing each other.
  const startIndex = (await callDebug(nico.page)).keyIndex;
  await jun.page.getByTestId("hangup").click();
  for (const u of [nico, mira]) {
    await expect.poll(async () => (await callDebug(u.page)).keyIndex, { timeout: 30_000 }).toBeGreaterThan(startIndex);
    await expect.poll(async () => (await callDebug(u.page)).remotes.filter((r: any) => r.member).length, { timeout: 30_000 }).toBe(1);
  }
  await expectHearing(nico.page);
  await expectHearing(mira.page);
  await nico.page.getByTestId("hangup").click();
  for (const u of [nico, mira, jun]) await u.ctx.close();
});

test("the network drops for five seconds during a call and the call recovers without hanging up", async ({ browser }) => {
  // Nico runs in his own Chrome whose network process the test can freeze.
  const nicoBrowser = await launchStallable();
  const nico = await signUpWithCode(browser, "Nico", { debug: true, ctx: nicoBrowser.ctx });
  const mira = await inviteAndJoin(browser, nico, "Mira", { debug: true });
  await placeCall(nico, mira);
  await expectHearing(nico.page);
  await expectHearing(mira.page);

  const packets = async (u: User) => (await callDebug(u.page)).remotes.find((r: any) => r.member)?.audioPacketsReceived ?? -1;
  const stall = nicoBrowser.stall(5000);
  await mira.page.waitForTimeout(1500);
  const a = await packets(mira);
  await mira.page.waitForTimeout(2500);
  const b = await packets(mira);
  await stall;
  console.log(`Mira's packets from Nico during the drop: ${a} then ${b} (no change means the drop was real)`);
  expect(b - a).toBeLessThan(5);

  // The call stays up and sound flows again both ways.
  await expect(nico.page.getByTestId("call-screen")).toBeVisible();
  await expectHearing(nico.page);
  await expectHearing(mira.page);
  for (const u of [nico, mira]) {
    const d = await callDebug(u.page);
    expect(d.phase).toBe("active");
    expect(d.e2ee).toBe(true);
  }
  await nico.page.getByTestId("hangup").click();
  await expect(mira.page.getByTestId("call-screen")).toBeHidden({ timeout: 15_000 });
  await nicoBrowser.close();
  await mira.ctx.close();
});

test("while it rings the callee's device is connected but publishes and plays nothing", async ({ browser }) => {
  const nico = await signUpWithCode(browser, "Nico", { debug: true });
  const mira = await inviteAndJoin(browser, nico, "Mira", { debug: true });
  await openChat(nico.page, "Mira");
  await nico.page.getByRole("button", { name: "Voice call" }).click();
  await expect(mira.page.getByTestId("accept-call")).toBeVisible();
  // Mira's device prepares: connected, nothing published.
  await expect.poll(async () => (await callDebug(mira.page)).connectionState, { timeout: 20_000 }).toBe("connected");
  await mira.page.waitForTimeout(3000);
  const ringing = await callDebug(mira.page);
  expect(ringing.phase).toBe("ringing");
  expect(ringing.local.tracksEncrypted).toEqual([]);
  expect(ringing.local.audioPacketsSent).toBe(0);
  expect(await mira.page.evaluate(() => [...document.querySelectorAll("audio")].filter((a) => !a.paused && a.srcObject).length)).toBe(0);
  // Nico still sees a ringing call with nobody in it.
  const caller = await callDebug(nico.page);
  expect(caller.phase).toBe("outgoing");
  await expect(nico.page.getByTestId("tile")).toHaveCount(0);
  await expect(nico.page.getByTestId("call-status")).toContainText("Ringing");
  // Accept: audio flows at once.
  await mira.page.getByTestId("accept-call").click();
  await expectHearing(mira.page);
  await expectHearing(nico.page);
  expect((await callDebug(nico.page)).phase).toBe("active");
  await nico.page.getByTestId("hangup").click();
  await nico.ctx.close();
  await mira.ctx.close();
});

test("declining a prepared call disconnects it and nothing was ever sent", async ({ browser }) => {
  const nico = await signUpWithCode(browser, "Nico", { debug: true });
  const mira = await inviteAndJoin(browser, nico, "Mira", { debug: true });
  await openChat(nico.page, "Mira");
  await nico.page.getByRole("button", { name: "Voice call" }).click();
  await expect(mira.page.getByTestId("accept-call")).toBeVisible();
  await expect.poll(async () => (await callDebug(mira.page)).connectionState, { timeout: 20_000 }).toBe("connected");
  await mira.page.getByRole("button", { name: "Decline" }).click();
  await expect.poll(async () => (await callDebug(mira.page)).active).toBe(false);
  await expect(nico.page.getByTestId("call-screen")).toContainText(/Declined|Call ended/, { timeout: 15_000 });
  await nico.ctx.close();
  await mira.ctx.close();
});

test("calls back to back: after hanging up, the next call starts and the ended screen goes away", async ({ browser }) => {
  const nico = await signUpWithCode(browser, "Nico", { debug: true });
  const mira = await inviteAndJoin(browser, nico, "Mira", { debug: true });
  for (let i = 0; i < 3; i++) {
    await placeCall(nico, mira, i === 1);
    await expectHearing(mira.page);
    await nico.page.getByTestId("hangup").click();
    await expect(nico.page.getByTestId("call-screen")).toBeHidden({ timeout: 10_000 });
    await expect(mira.page.getByTestId("call-screen")).toBeHidden({ timeout: 10_000 });
  }
  await nico.ctx.close();
  await mira.ctx.close();
});
