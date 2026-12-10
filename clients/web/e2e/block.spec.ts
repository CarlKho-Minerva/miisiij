import { test, expect } from "@playwright/test";
import { inviteAndJoin, message, openChat, send, signUpWithCode } from "./helpers";

test("blocking someone stops their messages without telling them; report links only their id; unblocking restores", async ({ browser }) => {
  const nico = await signUpWithCode(browser, "Nico");
  const mira = await inviteAndJoin(browser, nico, "Mira");
  await send(mira.page, "before blocking");
  await openChat(nico.page, "Mira");
  await expect(message(nico.page, "before blocking")).toBeVisible();

  await nico.page.getByRole("button", { name: "About Mira" }).click();
  const report = nico.page.getByTestId("report-link");
  await expect.poll(async () => decodeURIComponent((await report.getAttribute("href")) ?? "")).toContain("Reported username: mira_");
  const href = decodeURIComponent((await report.getAttribute("href"))!);
  expect(href).toMatch(/^mailto:carl@themildlyusefulcompany\.com\?subject=Miisiij report&body=Reported username: mira_\w+\nReported user id: u[a-z0-9]+\n/);
  expect(href).not.toContain("before blocking");
  await expect(nico.page.getByText(/nothing from your conversation is attached unless you paste it in/)).toBeVisible();
  await nico.page.getByRole("button", { name: "Block Mira" }).click();
  await expect(nico.page.getByText("You will not get messages or calls from Mira. They are not told.")).toBeVisible();
  await nico.page.getByRole("button", { name: "Block", exact: true }).click();
  await expect(nico.page.getByRole("navigation", { name: "Conversations" }).getByRole("button", { name: /^Mira/ })).toHaveCount(0);

  // Mira is not told; their message never reaches Nico.
  await send(mira.page, "while blocked");
  await expect(message(mira.page, "while blocked")).toBeVisible();
  await nico.page.waitForTimeout(5000);
  await expect(nico.page.getByText("while blocked")).toHaveCount(0);

  // Settings lists Mira; unblock.
  await nico.page.goto("/settings/privacy");
  const blocked = nico.page.getByTestId("blocked-list");
  await expect(blocked).toContainText("Mira");
  await blocked.getByRole("button", { name: "Unblock" }).click();
  await expect(blocked).not.toContainText("Mira");
  await nico.page.goto("/");
  await send(mira.page, "after unblocking");
  await openChat(nico.page, "Mira");
  await expect(message(nico.page, "after unblocking")).toBeVisible({ timeout: 30_000 });
  await nico.ctx.close();
  await mira.ctx.close();
});
