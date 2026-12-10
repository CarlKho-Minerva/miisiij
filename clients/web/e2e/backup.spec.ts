// Message backup, end to end against the local server: turning it on is
// refused until there is a recovery kit; with one, a person backs up, loses
// the browser, recovers with the kit in a fresh profile and finds the
// messages back in order from the right people; and a person whose backup was
// turned off finds none. Run alone: npx playwright test e2e/backup.spec.ts --workers=1
// Screenshots of the new screens (light, phone and desktop) go to
// test-results/backup-screens/.
import { test, expect, type Page } from "@playwright/test";
import { inviteAndJoin, message, newPage, openChat, send, signUpWithCode } from "./helpers";

test.describe.configure({ timeout: 300_000 });

const OUT = new URL("../test-results/backup-screens/", import.meta.url).pathname;
const RESTORED_LINE = "You'll be back in this conversation when someone in it opens Miisiij.";
const NEEDS_KIT = "Make a recovery kit first, so a new phone can open your backup.";

async function shoot(page: Page, name: string) {
  for (const v of [
    { name: "phone", width: 390, height: 844 },
    { name: "desktop", width: 1280, height: 800 },
  ]) {
    await page.setViewportSize({ width: v.width, height: v.height });
    await page.emulateMedia({ colorScheme: "light", reducedMotion: "reduce" });
    await page.mouse.move(0, 0);
    await page.waitForTimeout(500);
    await page.screenshot({ path: `${OUT}${name}-light-${v.name}.png` });
  }
  await page.setViewportSize({ width: 1200, height: 820 });
}

async function openBackup(page: Page) {
  await page.goto("/");
  await page.getByRole("button", { name: "Settings" }).click();
  await page.getByRole("button", { name: /^Message backup/ }).click();
  await expect(page.getByRole("heading", { name: "Message backup" })).toBeVisible();
}

const backupSwitch = (page: Page) => page.getByRole("switch", { name: "Back up my messages" });

async function recover(browserNewPage: Awaited<ReturnType<typeof newPage>>, kit: string) {
  const { page } = browserNewPage;
  await page.goto("/");
  await page.getByRole("button", { name: /I have a recovery kit/ }).click();
  await page.getByLabel("Recovery kit").fill(kit);
  // The old browser is lost: sign it out, which is what lets the people in
  // each conversation bring the new one in (the engine adds a recovered
  // device only when no working device of that person is left there).
  await page.getByRole("checkbox", { name: /Sign out all my other devices/ }).check();
  await page.getByRole("button", { name: "Restore my account" }).click();
  return page;
}

test("this server keeps message backups", async ({ request }) => {
  // A stale server binary has no archive endpoints: fail loudly instead of testing nothing.
  const info = await (await request.get("/v1/info")).json();
  expect(info.max_archive_bytes).toBeGreaterThan(0);
});

test("refused without a kit; with one, backed-up messages come back after a recovery in a fresh browser", async ({ browser }) => {
  const nico = await signUpWithCode(browser, "Nico");
  const mira = await inviteAndJoin(browser, nico, "Mira");

  // Off at first, and the settings row says so.
  await nico.page.getByRole("button", { name: "Settings" }).click();
  await expect(nico.page.getByTestId("backup-subtitle")).toHaveText("Off");
  await shoot(nico.page, "40-settings-backup-off");
  await nico.page.getByRole("button", { name: /^Message backup/ }).click();
  await expect(backupSwitch(nico.page)).not.toBeChecked();
  await shoot(nico.page, "41-backup-off");

  // On without a recovery kit: the engine's refusal and a way to make one.
  await backupSwitch(nico.page).click();
  await expect(nico.page.getByRole("alert").filter({ hasText: NEEDS_KIT })).toBeVisible();
  await expect(backupSwitch(nico.page)).not.toBeChecked();
  await shoot(nico.page, "42-backup-needs-kit");
  await nico.page.getByRole("button", { name: "Make a recovery kit" }).click();
  const kitBox = nico.page.getByTestId("recovery-kit");
  await expect(kitBox).toBeVisible();
  const kit = (await kitBox.innerText()).trim();
  await nico.page.getByRole("checkbox", { name: "I wrote it down" }).check();
  await nico.page.getByRole("button", { name: "Done" }).click();

  // Back from the kit, it tries again and turns on, then backs up once.
  await expect(backupSwitch(nico.page)).toBeChecked();
  await expect(nico.page.getByTestId("backup-notice")).toHaveText(
    "Miisiij keeps an encrypted copy of your messages on your family's server. Your devices and your recovery kit can open it. Anyone who gets your recovery kit could read it too.",
  );
  await expect(nico.page.getByTestId("backup-last")).toContainText("Last backed up today at", { timeout: 30_000 });
  await expect(nico.page.getByRole("button", { name: "Back up now" })).toBeEnabled();

  // A conversation, both ways.
  await openChat(nico.page, "Mira");
  await send(nico.page, "First from Nico");
  await expect(message(mira.page, "First from Nico")).toBeVisible();
  await send(mira.page, "Second from Mira");
  await expect(message(nico.page, "Second from Mira")).toBeVisible();
  await send(nico.page, "Third from Nico");
  await expect(message(mira.page, "Third from Nico")).toBeVisible();
  await send(mira.page, "Fourth from Mira");
  await expect(message(nico.page, "Fourth from Mira")).toBeVisible();

  await openBackup(nico.page);
  await nico.page.getByRole("button", { name: "Back up now" }).click();
  await expect(nico.page.getByTestId("backup-note")).toHaveText(/^Backed up \d+ messages? in \d+ conversations?\.$/, { timeout: 30_000 });
  console.log("backup:", await nico.page.getByTestId("backup-note").innerText());
  await expect(nico.page.getByTestId("backup-error")).toHaveCount(0);
  await shoot(nico.page, "43-backup-on");
  await nico.page.getByRole("button", { name: "Back to settings" }).click();
  await expect(nico.page.getByTestId("backup-subtitle")).toHaveText(/^Last backed up today at /);
  await shoot(nico.page, "44-settings-backup-on");

  // Nico loses this browser. Mira closes Miisiij, so nobody can let him back in yet.
  await nico.ctx.close();
  await mira.page.close();

  // A fresh browser profile, the recovery kit, and the backup.
  const fresh = await newPage(browser);
  const back = await recover(fresh, kit);
  await expect(back.getByRole("heading", { name: "Your messages are back" })).toBeVisible({ timeout: 60_000 });
  const restored = back.getByText(/^Restored \d+ messages? in \d+ conversations?\./);
  await expect(restored).toBeVisible();
  console.log("restore:", await restored.innerText());
  await shoot(back, "45-restore-result");
  await back.getByRole("button", { name: "Open Miisiij" }).click();
  await openChat(back, "Mira");

  // In order, from the right people.
  const msgs = back.getByTestId("message");
  await expect(msgs).toHaveCount(4);
  const expected: [string, RegExp][] = [
    ["First from Nico", /^You, /],
    ["Second from Mira", /^Mira, /],
    ["Third from Nico", /^You, /],
    ["Fourth from Mira", /^Mira, /],
  ];
  for (const [i, [text, who]] of expected.entries()) {
    await expect(msgs.nth(i)).toContainText(text);
    await expect(msgs.nth(i)).toHaveAttribute("aria-label", who);
  }
  // Read-only, with one calm line, until someone in it opens Miisiij.
  await expect(back.getByRole("status").filter({ hasText: RESTORED_LINE })).toBeVisible();
  await expect(back.getByRole("textbox", { name: "Message" })).toHaveCount(0);
  await shoot(back, "46-restored-conversation");

  // Mira opens Miisiij: her app lets the new browser in and the line goes.
  const miraAgain = await mira.ctx.newPage();
  await miraAgain.goto("/");
  await expect(miraAgain.getByRole("button", { name: "Settings" })).toBeVisible();
  await expect(back.getByRole("textbox", { name: "Message" })).toBeVisible({ timeout: 90_000 });
  await expect(back.getByText(RESTORED_LINE)).toHaveCount(0);
  await send(back, "Back again from Nico");
  await openChat(miraAgain, "Nico");
  await expect(message(miraAgain, "Back again from Nico")).toBeVisible({ timeout: 30_000 });

  await fresh.ctx.close();
  await mira.ctx.close();
});

test("turning backup off removes the copy, so a recovery finds no backup", async ({ browser }) => {
  const jun = await signUpWithCode(browser, "Jun");
  await jun.page.goto("/settings/privacy");
  await jun.page.getByRole("button", { name: "Make a recovery kit" }).click();
  await jun.page.getByRole("button", { name: "Make it now" }).click();
  const kit = (await jun.page.getByTestId("recovery-kit").innerText()).trim();
  await jun.page.getByRole("checkbox", { name: "I wrote it down" }).check();
  await jun.page.getByRole("button", { name: "Done" }).click();

  await openBackup(jun.page);
  await backupSwitch(jun.page).click();
  await expect(backupSwitch(jun.page)).toBeChecked();
  await expect(jun.page.getByTestId("backup-last")).toContainText("Last backed up today at", { timeout: 30_000 });

  // Off asks first, then removes the server copy.
  await backupSwitch(jun.page).click();
  const confirm = jun.page.getByRole("dialog", { name: "Turn off message backup?" });
  await expect(confirm.getByText("This removes the copy on the server.")).toBeVisible();
  await shoot(jun.page, "47-backup-turn-off");
  await confirm.getByRole("button", { name: "Turn off" }).click();
  await expect(backupSwitch(jun.page)).not.toBeChecked();
  await expect(jun.page.getByTestId("backup-notice")).toHaveCount(0);
  await jun.ctx.close();

  const fresh = await newPage(browser);
  const back = await recover(fresh, kit);
  await expect(back.getByRole("heading", { name: "There was no message backup" })).toBeVisible({ timeout: 60_000 });
  await shoot(back, "48-restore-no-backup");
  await back.getByRole("button", { name: "Open Miisiij" }).click();
  await expect(back.getByRole("button", { name: "Settings" })).toBeVisible();
  await fresh.ctx.close();
});
