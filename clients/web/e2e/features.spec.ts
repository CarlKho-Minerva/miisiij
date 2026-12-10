import { test, expect } from "@playwright/test";
import { readFileSync } from "node:fs";
import { inviteAndJoin, message, openChat, send, signUpWithCode } from "./helpers";

test("a message sent while offline is delivered once after reconnecting", async ({ browser }) => {
  const nico = await signUpWithCode(browser, "Nico");
  const mira = await inviteAndJoin(browser, nico, "Mira");
  await openChat(nico.page, "Mira");
  await send(mira.page, "warm-up");
  await expect(message(nico.page, "warm-up")).toBeVisible();

  await mira.ctx.setOffline(true);
  await send(mira.page, "written while offline");
  await expect(message(mira.page, "written while offline")).toBeVisible();
  await expect(message(mira.page, "written while offline").getByTestId("delivery")).toHaveAttribute("aria-label", "Sending");
  await nico.page.waitForTimeout(4000);
  await expect(message(nico.page, "written while offline")).toHaveCount(0);

  await mira.ctx.setOffline(false);
  await expect(message(nico.page, "written while offline")).toHaveCount(1, { timeout: 30_000 });
  await expect(message(mira.page, "written while offline").getByTestId("delivery")).toHaveAttribute("aria-label", /Sent|Delivered|Read/);
  await nico.page.waitForTimeout(6000);
  await expect(message(nico.page, "written while offline")).toHaveCount(1);
  await nico.ctx.close();
  await mira.ctx.close();
});

test("photos and files arrive and open; edit, delete and react work both ways", async ({ browser }) => {
  const nico = await signUpWithCode(browser, "Nico");
  const mira = await inviteAndJoin(browser, nico, "Mira");
  await openChat(nico.page, "Mira");

  const png = readFileSync(new URL("../public/icon-512.png", import.meta.url));
  await mira.page.getByTestId("file-input").setInputFiles([
    { name: "mark.png", mimeType: "image/png", buffer: png },
    { name: "notes.txt", mimeType: "text/plain", buffer: Buffer.from("grocery list: rice, eggs, mangoes\n") },
  ]);
  await mira.page.getByRole("button", { name: "Send", exact: true }).click();

  // The photo shows inline on Nico's side and opens full size.
  const img = nico.page.getByTestId("image").first();
  await expect(img).toBeVisible({ timeout: 30_000 });
  await expect.poll(() => img.evaluate((el: HTMLImageElement) => el.naturalWidth)).toBeGreaterThan(0);
  await img.click();
  const full = nico.page.getByTestId("lightbox-image");
  await expect(full).toBeVisible();
  await expect.poll(() => full.evaluate((el: HTMLImageElement) => el.naturalWidth)).toBe(512);
  await nico.page.keyboard.press("Escape");

  // The file downloads with its exact content.
  const fileBtn = nico.page.getByTestId("file").filter({ hasText: "notes.txt" });
  await expect(fileBtn).toBeVisible();
  const [download] = await Promise.all([nico.page.waitForEvent("download"), fileBtn.click()]);
  const path = await download.path();
  expect(readFileSync(path!, "utf8")).toBe("grocery list: rice, eggs, mangoes\n");

  // React.
  await send(nico.page, "react to this");
  const target = message(mira.page, "react to this");
  await expect(target).toBeVisible();
  await target.hover();
  await target.getByRole("button", { name: "React", exact: true }).click();
  await target.getByRole("button", { name: "React with 👍" }).click();
  await expect(message(nico.page, "react to this").getByRole("button", { name: /👍 1/ })).toBeVisible();

  // Edit.
  const mine = message(nico.page, "react to this");
  await mine.hover();
  await mine.getByRole("button", { name: "Edit" }).click();
  const box = nico.page.getByRole("textbox", { name: "Message" });
  await box.fill("edited text");
  await box.press("Enter");
  await expect(message(mira.page, "edited text")).toContainText("Edited");

  // Delete for everyone.
  const del = message(nico.page, "edited text");
  await del.hover();
  await del.getByRole("button", { name: "Delete" }).click();
  await nico.page.getByRole("button", { name: "Delete for everyone" }).click();
  await expect(message(mira.page, "This message was deleted.")).toBeVisible();
  await nico.ctx.close();
  await mira.ctx.close();
});

test("only one tab owns the store; another tab can take over with Use here", async ({ browser }) => {
  const nico = await signUpWithCode(browser, "Nico");
  const second = await nico.ctx.newPage();
  await second.goto("/");
  await expect(second.getByRole("heading", { name: "Miisiij is open in another tab" })).toBeVisible();
  await second.getByRole("button", { name: "Use here" }).click();
  await expect(second.getByRole("button", { name: "Settings" })).toBeVisible({ timeout: 20_000 });
  await expect(nico.page.getByRole("heading", { name: "Miisiij is open in another tab" })).toBeVisible();
  await nico.ctx.close();
});

test("the installed app shell opens offline, shows stored history and queues a message", async ({ browser }) => {
  const nico = await signUpWithCode(browser, "Nico");
  const mira = await inviteAndJoin(browser, nico, "Mira");
  await send(mira.page, "stored before going offline");
  await mira.page.evaluate(() => navigator.serviceWorker.ready);
  await expect.poll(() => mira.page.evaluate(() => !!navigator.serviceWorker.controller)).toBe(true);
  // Never cached: the API.
  const cachedApi = await mira.page.evaluate(async () => {
    const keys = await caches.keys();
    let n = 0;
    for (const k of keys) for (const r of await (await caches.open(k)).keys()) if (new URL(r.url).pathname.startsWith("/v1")) n++;
    return n;
  });
  expect(cachedApi).toBe(0);
  await mira.ctx.setOffline(true);
  await mira.page.reload();
  await openChat(mira.page, "Nico");
  await expect(message(mira.page, "stored before going offline")).toBeVisible();
  await send(mira.page, "queued while the app was offline");
  await expect(message(mira.page, "queued while the app was offline").getByTestId("delivery")).toHaveAttribute("aria-label", "Sending");
  await mira.ctx.setOffline(false);
  await openChat(nico.page, "Mira");
  await expect(message(nico.page, "queued while the app was offline")).toBeVisible({ timeout: 40_000 });
  await nico.ctx.close();
  await mira.ctx.close();
});

test("accessibility basics: every button has a name, and message actions work from the keyboard", async ({ browser }) => {
  const nico = await signUpWithCode(browser, "Nico");
  const mira = await inviteAndJoin(browser, nico, "Mira");
  await send(mira.page, "reply to me with the keyboard");
  await openChat(nico.page, "Mira");
  await expect(message(nico.page, "reply to me with the keyboard")).toBeVisible();
  for (const path of [null, "/settings", "/settings/privacy", "/settings/media", "/settings/devices"]) {
    if (path) await nico.page.goto(path);
    await nico.page.waitForTimeout(500);
    const unnamed = await nico.page.evaluate(() =>
      [...document.querySelectorAll("button, [role=button], input, select, textarea")]
        .filter((el) => (el as HTMLElement).offsetParent !== null)
        .filter((el) => {
          const label = el.getAttribute("aria-label") || el.getAttribute("aria-labelledby") || (el as HTMLElement).innerText?.trim() || (el.id && document.querySelector(`label[for="${el.id}"]`)) || el.closest("label") || (el as HTMLInputElement).placeholder;
          return !label;
        })
        .map((el) => el.outerHTML.slice(0, 120)),
    );
    expect(unnamed, `unnamed controls on ${path ?? "chat"}`).toEqual([]);
  }
  await nico.page.goto("/");
  await openChat(nico.page, "Mira");
  const msg = message(nico.page, "reply to me with the keyboard");
  await msg.focus();
  await nico.page.keyboard.press("Tab");
  await expect(nico.page.locator(":focus")).toHaveAttribute("aria-label", "Reply");
  await nico.page.keyboard.press("Enter");
  await expect(nico.page.getByText(/Replying to Mira/)).toBeVisible();
  await nico.page.keyboard.type("done with keys");
  await nico.page.keyboard.press("Enter");
  await expect(message(mira.page, "done with keys")).toBeVisible();
  await nico.ctx.close();
  await mira.ctx.close();
});
