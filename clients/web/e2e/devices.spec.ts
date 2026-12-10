import { test, expect } from "@playwright/test";
import { inviteAndJoin, message, newPage, openChat, send, signUpWithCode } from "./helpers";

test("link a second device, it receives new messages; revoking it signs it out", async ({ browser }) => {
  const nico = await signUpWithCode(browser, "Nico");
  const mira = await inviteAndJoin(browser, nico, "Mira");
  await send(mira.page, "before the new device");

  // The new browser shows a code.
  const { ctx: ctx2, page: laptop } = await newPage(browser);
  await laptop.goto("/");
  await laptop.getByRole("button", { name: /I already use Miisiij on another device/ }).click();
  await laptop.getByLabel("Name for this device").fill("Nico's laptop");
  await laptop.getByRole("button", { name: "Show the code" }).click();
  const payload = (await laptop.getByTestId("link-payload").innerText()).trim();
  expect(payload.length).toBeGreaterThan(20);

  // Nico's existing device approves it.
  await nico.page.getByRole("button", { name: "Settings" }).click();
  await nico.page.getByRole("button", { name: "Linked devices" }).click();
  await nico.page.getByRole("button", { name: "Link a new device" }).click();
  await nico.page.getByLabel("Code from the new device").fill(payload);
  await nico.page.getByRole("button", { name: "Link this device" }).click();
  await expect(nico.page.getByText("The new device is linked.")).toBeVisible({ timeout: 40_000 });
  await nico.page.getByRole("button", { name: "Done" }).click();
  await expect(nico.page.getByTestId("device-list")).toContainText("Nico's laptop");

  // The laptop is in, and gets new messages in the conversation with Mira.
  await expect(laptop.getByRole("button", { name: "Settings" })).toBeVisible({ timeout: 40_000 });
  await expect(laptop.getByRole("navigation", { name: "Conversations" }).getByRole("button", { name: /Mira/ })).toBeVisible({ timeout: 40_000 });
  await openChat(laptop, "Mira");
  await send(mira.page, "after the new device");
  await expect(message(laptop, "after the new device")).toBeVisible({ timeout: 30_000 });
  // And what the laptop sends reaches Mira.
  await send(laptop, "hello from the laptop");
  await expect(message(mira.page, "hello from the laptop")).toBeVisible({ timeout: 30_000 });

  // Revoke it from the first device.
  const row = nico.page.getByTestId("device-list").locator(".list-row", { hasText: "Nico's laptop" });
  await row.getByRole("button", { name: "Remove" }).click();
  await nico.page.getByRole("button", { name: "Remove the device" }).click();
  await expect(laptop.getByRole("heading", { name: "This device was signed out" })).toBeVisible({ timeout: 40_000 });
  await expect(nico.page.getByTestId("device-list")).not.toContainText("Nico's laptop");

  // The conversation keeps working for the remaining devices.
  await send(mira.page, "after the revoke");
  await openChat(nico.page, "Mira");
  await expect(message(nico.page, "after the revoke")).toBeVisible({ timeout: 30_000 });
  await nico.ctx.close();
  await mira.ctx.close();
  await ctx2.close();
});
