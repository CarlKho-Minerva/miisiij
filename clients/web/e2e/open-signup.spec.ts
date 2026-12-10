// Starting a family without an invitation. Run against local servers with
// the door open (MIISIIJ_OPEN_SIGNUP=1 clients/web/scripts/local-servers.sh)
// and again with it closed (the default): each test checks which door the
// server really has and skips when it is the other one, so both runs are
// real, end to end, with nothing faked.
import { test, expect, type Page } from "@playwright/test";
import { inviteAndJoin, message, mintInvite, newPage, openChat, send, uniq } from "./helpers";

test.describe.configure({ timeout: 180_000 });

const OUT = new URL("../test-results/screens/", import.meta.url).pathname;

/** Light screenshots at phone and desktop width, written to test-results/screens. */
async function shoot(page: Page, name: string) {
  for (const v of [
    { name: "phone", width: 390, height: 844 },
    { name: "desktop", width: 1280, height: 800 },
  ]) {
    await page.setViewportSize({ width: v.width, height: v.height });
    await page.emulateMedia({ colorScheme: "light", reducedMotion: "reduce" });
    await page.waitForTimeout(500);
    await page.screenshot({ path: `${OUT}${name}-light-${v.name}.png` });
  }
  await page.setViewportSize({ width: 1200, height: 820 });
}

async function serverDoorIsOpen(page: Page): Promise<boolean> {
  const r = await page.request.get("/v1/info");
  const info = (await r.json()) as { open_signup?: boolean };
  return info.open_signup === true;
}

test("door open: a stranger starts a family with no invitation, a relative joins with the family link, and they talk", async ({ browser }) => {
  const { ctx, page } = await newPage(browser, { debug: true });
  test.skip(!(await serverDoorIsOpen(page)), "The local server's open sign-up is off.");
  await page.goto("/?debug=1");
  await expect(page.getByRole("heading", { name: "Welcome" })).toBeVisible();
  await expect(page.getByText("Your keys are made in this browser and never leave it.")).toBeVisible();
  // The open door makes "Start a new family" the main way in; the invitation stays.
  await expect(page.getByRole("button", { name: /I have an invitation/ })).toBeVisible();
  await shoot(page, "30-welcome-open");
  await page.getByRole("button", { name: "Start a new family" }).click();

  const username = uniq("ana");
  await expect(page.getByRole("heading", { name: "Pick a username" })).toBeVisible();
  await page.getByLabel("Username").fill(username);
  await shoot(page, "31-new-username");
  await page.getByRole("button", { name: "Continue" }).click();
  await expect(page.getByRole("heading", { name: "What should people call you?" })).toBeVisible();
  await page.getByLabel("Your name").fill("Ana Reyes");
  await shoot(page, "32-new-name");
  await page.getByRole("button", { name: "Create my account" }).click();

  await expect(page.getByRole("heading", { name: "What is your family called?" })).toBeVisible({ timeout: 30_000 });
  await expect(page.getByLabel("Name of the family")).toHaveValue("Reyes family");
  await shoot(page, "33-family-name");
  await page.getByRole("button", { name: "Make the family" }).click();
  await expect(page.getByRole("heading", { name: "Your family code" })).toBeVisible({ timeout: 30_000 });
  await expect(page.getByRole("img", { name: /Code to join Reyes family/ })).toBeVisible();
  const link = page.getByTestId("group-invite-url");
  await expect(link).toContainText("/i/");
  const url = (await link.innerText()).trim();
  await shoot(page, "34-family-code");
  await page.getByRole("button", { name: "Open the family chat" }).click();
  await expect(page.getByRole("region", { name: "Conversation with Reyes family" })).toBeVisible();

  // A relative opens the family link and signs up through it.
  const { ctx: ctx2, page: lola } = await newPage(browser, { debug: true });
  const u = new URL(url);
  await lola.goto(`${u.pathname}?debug=1${u.hash}`);
  await expect(lola.getByRole("heading", { name: "Ana Reyes invited you" })).toBeVisible();
  await lola.getByLabel("Your name").fill("Lola");
  await lola.getByRole("button", { name: "Continue" }).click();
  await lola.getByLabel("Username").fill(uniq("lola"));
  await lola.getByRole("button", { name: "Create my account" }).click();
  // Ana's device is online, so Lola is let into the family and it opens.
  await expect(lola.getByRole("region", { name: "Conversation with Reyes family" })).toBeVisible({ timeout: 40_000 });

  await send(lola, "Hello from Lola.");
  await expect(message(page, "Hello from Lola.")).toBeVisible({ timeout: 30_000 });
  await send(page, "Welcome to the family, Lola.");
  await expect(message(lola, "Welcome to the family, Lola.")).toBeVisible({ timeout: 30_000 });
  await page.mouse.move(0, 0);
  await shoot(page, "35-new-family-chat");

  await ctx.close();
  await ctx2.close();
});

test("door closed: the welcome screen is the old one and an invitation still works", async ({ browser }) => {
  const { ctx, page } = await newPage(browser, { debug: true });
  test.skip(await serverDoorIsOpen(page), "The local server's open sign-up is on.");
  await page.goto("/?debug=1");
  await expect(page.getByRole("heading", { name: "Welcome" })).toBeVisible();
  await expect(page.getByText("A private messenger for your family. Only the people you talk to can read what you send.")).toBeVisible();
  // Give the server's answer time to arrive; the screen must not change.
  await page.waitForTimeout(1500);
  await expect(page.getByRole("button", { name: "Start a new family" })).toHaveCount(0);
  await expect(page.getByText("Your keys are made in this browser and never leave it.")).toHaveCount(0);

  await page.getByRole("button", { name: /I have an invitation/ }).click();
  await page.getByLabel("Link or code").fill(mintInvite());
  await page.getByRole("button", { name: "Continue" }).click();
  await page.getByLabel("Your name").fill("Nico");
  await page.getByRole("button", { name: "Continue" }).click();
  await page.getByLabel("Username").fill(uniq("nico"));
  await page.getByRole("button", { name: "Create my account" }).click();
  await page.getByRole("button", { name: "Open Miisiij" }).click();
  await expect(page.getByRole("button", { name: "Settings" })).toBeVisible();
  // And a person-to-person invitation still works from there.
  const nico = { ctx, page, name: "Nico", username: "" };
  const mira = await inviteAndJoin(browser, nico, "Mira", { debug: true });
  await send(mira.page, "Invited, and here.");
  await openChat(page, "Mira");
  await expect(message(page, "Invited, and here.")).toBeVisible({ timeout: 30_000 });
  await ctx.close();
  await mira.ctx.close();
});

test("door shut in between: the server refuses with its own sentence and the other ways in stay", async ({ browser }) => {
  const { ctx, page } = await newPage(browser, { debug: true });
  test.skip(await serverDoorIsOpen(page), "The local server's open sign-up is on.");
  // The welcome screen was shown while the door looked open (this answer is
  // the only thing changed); the real server then refuses the account.
  await page.route("**/v1/info", async (route) => {
    const r = await route.fetch();
    await route.fulfill({ response: r, json: { ...(await r.json()), open_signup: true } });
  });
  await page.goto("/?debug=1");
  await page.getByRole("button", { name: "Start a new family" }).click();
  await page.getByLabel("Username").fill(uniq("shut"));
  await page.getByRole("button", { name: "Continue" }).click();
  await page.getByLabel("Your name").fill("Ana");
  await page.getByRole("button", { name: "Create my account" }).click();
  await expect(page.getByRole("heading", { name: "A new family can't start here" })).toBeVisible({ timeout: 30_000 });
  await expect(page.getByText("This server is not taking new families right now.")).toBeVisible();
  await expect(page.getByRole("button", { name: "I have an invitation" })).toBeVisible();
  await expect(page.getByRole("button", { name: /I already use Miisiij on another device/ })).toBeVisible();
  await shoot(page, "36-new-family-refused");
  await ctx.close();
});
