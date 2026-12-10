import { test, expect } from "@playwright/test";
import { message, newPage, openChat, send, signUpWithCode, uniq } from "./helpers";

test("family QR code: one person starts a group alone; a new person and a signed-in person join from the link and land in it", async ({ browser }) => {
  const nico = await signUpWithCode(browser, "Nico");
  // No conversations: the empty state offers a family group.
  await nico.page.getByRole("button", { name: "Start a family group" }).click();
  await expect(nico.page.getByLabel("Name of the group")).toHaveValue("Family");
  await nico.page.getByRole("button", { name: "Make the group" }).click();
  const link = nico.page.getByTestId("group-invite-url");
  await expect(link).toContainText("/i/");
  await expect(nico.page.getByText("Good for 10 people until")).toBeVisible();
  await expect(nico.page.getByRole("img", { name: /Code to join Family/ })).toBeVisible();
  const url = new URL((await link.innerText()).trim());
  expect(url.hash).toMatch(/^#u[a-z0-9]+\.[A-Za-z0-9_-]+$/);
  await nico.page.getByRole("button", { name: "Close" }).click();
  await expect(nico.page.getByRole("region", { name: "Conversation with Family" })).toBeVisible();

  // A new person opens the link and signs up.
  const { ctx: dctx, page: mira } = await newPage(browser);
  await mira.goto(`${url.pathname}${url.hash}`);
  await expect(mira.getByRole("heading", { name: "Nico invited you" })).toBeVisible();
  await mira.getByLabel("Your name").fill("Mira");
  await mira.getByRole("button", { name: "Continue" }).click();
  await mira.getByLabel("Username").fill(uniq("mira"));
  await mira.getByRole("button", { name: "Create my account" }).click();
  // Nico's device is online, so the group arrives and opens.
  await expect(mira.getByRole("region", { name: "Conversation with Family" })).toBeVisible({ timeout: 40_000 });

  // Someone who already uses Miisiij opens the same link.
  const jun = await signUpWithCode(browser, "Jun");
  await jun.page.goto(`${url.pathname}${url.hash}`);
  await expect(jun.page.getByRole("heading", { name: "Join the family group" })).toBeVisible();
  await jun.page.getByRole("button", { name: "Join", exact: true }).click();
  await expect(jun.page.getByRole("status").filter({ hasText: /added to the family group as soon as Nico/ }).first()).toBeVisible();
  await jun.page.getByRole("button", { name: "OK" }).click().catch(() => undefined);
  await expect(jun.page.getByRole("region", { name: "Conversation with Family" })).toBeVisible({ timeout: 40_000 });

  // Everyone talks in the group.
  await send(mira, "hello family from Mira");
  await openChat(nico.page, "Family");
  await expect(message(nico.page, "hello family from Mira")).toBeVisible({ timeout: 30_000 });
  await expect(message(jun.page, "hello family from Mira")).toBeVisible({ timeout: 30_000 });
  await nico.ctx.close();
  await dctx.close();
  await jun.ctx.close();
});

test("on an iPhone the invitation offers the app first and keeps the link intact", async ({ browser }) => {
  const ctx = await browser.newContext({
    userAgent: "Mozilla/5.0 (iPhone; CPU iPhone OS 19_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/19.0 Mobile/15E148 Safari/604.1",
    viewport: { width: 390, height: 844 },
    hasTouch: true,
    isMobile: true,
  });
  const page = await ctx.newPage();
  await page.goto("/i/somecode123#uabc.token_1");
  const open = page.getByRole("link", { name: "Open in the Miisiij app" });
  await expect(open).toHaveAttribute("href", /\/i\/somecode123#uabc\.token_1$/);
  await expect(page.getByRole("link", { name: "Get Miisiij for iPhone" })).toHaveAttribute("href", "https://apps.apple.com/app/id6845294234");
  await expect(page.getByText("The iPhone app is on its way. You can continue here in the browser.")).toBeVisible();
  await page.getByRole("button", { name: "Continue in this browser" }).click();
  await expect(page).toHaveURL(/#uabc\.token_1$/);
  await ctx.close();
});

test("the privacy and support pages are served as plain pages", async ({ page }) => {
  for (const [path, heading] of [
    ["/privacy", "Miisiij privacy disclosure"],
    ["/support", "Support"],
  ] as const) {
    await page.goto(path);
    await expect(page.getByRole("heading", { level: 1, name: heading })).toBeVisible();
  }
  await expect(page.getByText("Questions: carl@themildlyusefulcompany.com", { exact: true })).toBeVisible();
});
