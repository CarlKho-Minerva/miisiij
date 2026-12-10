// Screenshots of every primary screen, light and dark, phone and desktop,
// into test-results/screens/. Run, then look at them.
import { test, expect, type Page } from "@playwright/test";
import { readFileSync } from "node:fs";
import { callDebug, inviteAndJoin, message, newPage, openChat, send, signUpWithCode } from "./helpers";

test.describe.configure({ timeout: 1_200_000 });

const OUT = new URL("../test-results/screens/", import.meta.url).pathname;
const VARIANTS = [
  { name: "phone", width: 390, height: 844 },
  { name: "desktop", width: 1280, height: 800 },
] as const;

async function shoot(page: Page, name: string, prepare?: (p: Page) => Promise<void>) {
  for (const v of VARIANTS) {
    await page.setViewportSize({ width: v.width, height: v.height });
    for (const scheme of ["light", "dark"] as const) {
      await page.emulateMedia({ colorScheme: scheme, reducedMotion: "reduce" });
      if (prepare) await prepare(page);
      await page.waitForTimeout(700);
      await page.screenshot({ path: `${OUT}${name}-${scheme}-${v.name}.png` });
    }
  }
  await page.setViewportSize({ width: 1200, height: 820 });
}

test("screenshots of the primary screens", async ({ browser }) => {
  const { ctx: fresh, page: welcome } = await newPage(browser);
  await welcome.goto("/");
  await expect(welcome.getByRole("heading", { name: "Welcome" })).toBeVisible();
  await shoot(welcome, "01-welcome");
  await welcome.getByRole("button", { name: /I have an invitation/ }).click();
  await shoot(welcome, "02-invitation-code");
  await welcome.getByRole("button", { name: "Back" }).click();
  await welcome.getByRole("button", { name: /I already use Miisiij/ }).click();
  await welcome.getByRole("button", { name: "Show the code" }).click();
  await expect(welcome.getByTestId("link-payload")).toBeVisible();
  await shoot(welcome, "03-link-this-device");
  await fresh.close();

  const nico = await signUpWithCode(browser, "Nico", { debug: true });
  const mira = await inviteAndJoin(browser, nico, "Mira", { debug: true });
  await shoot(mira.page, "04-chat-empty");
  await send(mira.page, "kumusta. Are you coming for dinner on Sunday?");
  await openChat(nico.page, "Mira");
  await send(nico.page, "Yes. I'll bring the mangoes.");
  await send(nico.page, "And the photo from last week:");
  await nico.page.getByTestId("file-input").setInputFiles([{ name: "mark.png", mimeType: "image/png", buffer: readFileSync(new URL("../public/icon-512.png", import.meta.url)) }]);
  await nico.page.getByRole("button", { name: "Send", exact: true }).click();
  await expect(mira.page.getByTestId("image")).toBeVisible({ timeout: 30_000 });
  await nico.page.getByTestId("file-input").setInputFiles([{ name: "recipe.pdf", mimeType: "application/pdf", buffer: Buffer.from("%PDF-1.4 sample") }]);
  await nico.page.getByRole("button", { name: "Send", exact: true }).click();
  // A voice message from the fake microphone.
  await mira.page.getByRole("button", { name: "Record a voice message" }).click();
  await mira.page.waitForTimeout(2500);
  await mira.page.getByRole("button", { name: "Send voice message" }).click();
  await expect(nico.page.getByTestId("voice")).toBeVisible({ timeout: 30_000 });
  // A reply and a reaction.
  const q = message(mira.page, "mangoes");
  await q.hover();
  await q.getByRole("button", { name: "Reply" }).click();
  await send(mira.page, "Perfect, see you then.");
  const r = message(nico.page, "Are you coming");
  await r.hover();
  await r.getByRole("button", { name: "React", exact: true }).click();
  await r.getByRole("button", { name: "React with ❤️" }).click();
  await expect(message(mira.page, "Perfect, see you then.")).toBeVisible();
  await mira.page.mouse.move(0, 0);
  await shoot(mira.page, "05-chat", async (p) => {
    await p.mouse.move(0, 0);
  });
  // A family group with three people, so the list, the group chat and the
  // Family tab look like the iPhone pictures.
  const jun = await inviteAndJoin(browser, nico, "Jun", { debug: true });
  await nico.page.getByRole("button", { name: /Start a conversation/ }).click();
  await nico.page.getByRole("dialog").getByRole("button", { name: "New group" }).click();
  await nico.page.getByLabel("Group name").fill("Family");
  await nico.page.getByRole("checkbox", { name: /Mira/ }).check();
  await nico.page.getByRole("checkbox", { name: /Jun/ }).check();
  await nico.page.getByRole("button", { name: /Create group/ }).click();
  await expect(nico.page.getByRole("region", { name: "Conversation with Family" })).toBeVisible();
  await send(nico.page, "Sunday lunch at our house. I am making adobo.");
  await openChat(mira.page, "Family");
  await expect(message(mira.page, "Sunday lunch")).toBeVisible({ timeout: 30_000 });
  await send(mira.page, "I will be there by noon. Should I bring anything?");
  await expect(message(nico.page, "by noon")).toBeVisible({ timeout: 30_000 });
  await send(nico.page, "Just bring yourself, and a jacket. It gets cold in the evening.");
  await openChat(jun.page, "Family");
  await expect(message(jun.page, "a jacket")).toBeVisible({ timeout: 30_000 });
  await send(jun.page, "I will pick up the leche flan on the way.");
  await expect(message(mira.page, "leche flan")).toBeVisible({ timeout: 30_000 });
  await mira.page.mouse.move(0, 0);
  await shoot(mira.page, "05b-group-chat", async (p) => {
    await p.mouse.move(0, 0);
  });
  await openChat(mira.page, "Nico");
  await mira.page.goto("/");
  await expect(mira.page.getByRole("button", { name: "Settings" })).toBeVisible();
  await shoot(mira.page, "06-conversations");
  // Keyboard focus stays visible: search, settings, then the first chip.
  await mira.page.keyboard.press("Tab");
  await mira.page.keyboard.press("Tab");
  await mira.page.keyboard.press("Tab");
  await shoot(mira.page, "06c-keyboard-focus");
  await mira.page.goto("/family");
  await expect(mira.page.getByRole("button", { name: "Show the family code" })).toBeVisible();
  await shoot(mira.page, "06b-family-tab");
  await mira.page.goto("/");

  await mira.page.getByRole("button", { name: /Start a conversation/ }).click();
  await mira.page.getByRole("dialog").getByRole("button", { name: "Invite someone" }).click();
  await expect(mira.page.getByTestId("invite-url")).toBeVisible();
  await shoot(mira.page, "07-invite");
  await mira.page.getByRole("button", { name: "Close" }).click();

  // A voice call, then the call as a floating tile over the conversation.
  await openChat(nico.page, "Mira");
  await nico.page.getByRole("button", { name: "Voice call" }).click();
  await expect(mira.page.getByTestId("accept-call")).toBeVisible({ timeout: 30_000 });
  await mira.page.getByTestId("accept-call").click();
  await expect(mira.page.getByTestId("e2ee-verified")).toBeVisible();
  await mira.page.waitForTimeout(2500);
  await shoot(mira.page, "08a-voice-call");
  await mira.page.getByRole("button", { name: "Go to the chat" }).click();
  await expect(mira.page.getByRole("button", { name: "Return to the call with Nico" })).toBeVisible();
  await shoot(mira.page, "08b-chat-with-voice-tile");
  await mira.page.getByRole("button", { name: "Return to the call with Nico" }).click();
  await mira.page.getByTestId("hangup").click();
  await expect(nico.page.getByTestId("call-screen")).toBeHidden({ timeout: 15_000 });

  // Calls.
  await openChat(nico.page, "Mira");
  await nico.page.getByRole("button", { name: "Video call" }).click();
  await expect(mira.page.getByTestId("accept-call")).toBeVisible({ timeout: 30_000 });
  await shoot(mira.page, "08-incoming-call");
  await mira.page.getByTestId("accept-call").click();
  await expect(mira.page.getByTestId("e2ee-verified")).toBeVisible();
  await expect.poll(async () => (await callDebug(mira.page)).remotes[0]?.framesDecoded ?? 0, { timeout: 30_000 }).toBeGreaterThan(5);
  await mira.page.waitForTimeout(2500);
  await shoot(mira.page, "09-video-call");
  await mira.page.getByRole("button", { name: "More call options" }).click();
  await mira.page.getByText("Connection health").click();
  await shoot(mira.page, "10-call-health");
  await mira.page.getByRole("button", { name: "Done" }).click();
  await mira.page.getByTestId("toggle-mic").click();
  await shoot(mira.page, "11-call-muted");
  await mira.page.getByRole("button", { name: "Go to the chat" }).click();
  await expect(mira.page.getByRole("button", { name: "Return to the call with Nico" })).toBeVisible();
  await mira.page.waitForTimeout(1500);
  await shoot(mira.page, "11b-chat-with-video-tile");
  // The tile can be dragged and snaps to the nearest corner.
  const tile = mira.page.getByRole("button", { name: "Return to the call with Nico" });
  const box = (await tile.boundingBox())!;
  await mira.page.mouse.move(box.x + box.width / 2, box.y + box.height / 2);
  await mira.page.mouse.down();
  await mira.page.mouse.move(80, 700, { steps: 8 });
  await mira.page.mouse.up();
  await expect(tile).toHaveClass(/corner-bl/);
  await tile.click();
  await mira.page.getByTestId("hangup").click();
  await expect(mira.page.getByTestId("call-screen")).toBeHidden({ timeout: 15_000 });
  // The side that did not press End also gets the "call ended" line.
  await expect(nico.page.getByTestId("system-note").filter({ hasText: /^You called Mira\. The video call lasted/ })).toBeVisible({ timeout: 20_000 });
  await expect(mira.page.getByTestId("system-note").filter({ hasText: /^Nico called you\. The video call lasted/ })).toBeVisible({ timeout: 20_000 });

  // Settings.
  await mira.page.goto("/settings");
  await shoot(mira.page, "12-settings");
  for (const [section, name] of [
    ["privacy", "13-privacy"],
    ["devices", "14-linked-devices"],
    ["diagnostics", "15-diagnostics"],
    ["media", "16-audio-video"],
    ["notifications", "17-notifications"],
    ["assistants", "18-assistants"],
    ["account", "19-sign-out-delete"],
    ["about", "20-about"],
  ] as const) {
    await mira.page.goto(`/settings/${section}`);
    await expect(mira.page.getByRole("button", { name: "Back to settings" })).toBeVisible();
    await mira.page.waitForTimeout(400);
    await shoot(mira.page, name);
  }
  await mira.page.goto("/settings/diagnostics");
  await mira.page.getByTestId("diag-list").getByRole("button").first().click();
  await expect(mira.page.getByTestId("diag-json")).toBeVisible();
  await shoot(mira.page, "21-call-report");
  await mira.page.goto("/settings/privacy");
  await mira.page.getByRole("main").getByRole("button", { name: /Nico/ }).click();
  await expect(mira.page.getByTestId("safety-number")).toBeVisible();
  await shoot(mira.page, "22-safety-number");
  await mira.page.goto("/settings/privacy");
  await mira.page.getByRole("button", { name: "Make a recovery kit" }).click();
  await mira.page.getByRole("button", { name: "Make it now" }).click();
  await expect(mira.page.getByTestId("recovery-kit")).toBeVisible();
  await shoot(mira.page, "23-recovery-kit");

  await mira.page.getByRole("checkbox", { name: "I wrote it down" }).check();
  await mira.page.getByRole("button", { name: "Done" }).click();

  // Family group code, the person sheet, and the iPhone invitation page.
  await mira.page.goto("/");
  await mira.page.getByRole("button", { name: /Start a conversation/ }).click();
  await mira.page.getByRole("dialog").getByRole("button", { name: "Start a family group" }).click();
  await mira.page.getByRole("button", { name: "Make the group" }).click();
  await expect(mira.page.getByTestId("group-invite-url")).toBeVisible();
  await shoot(mira.page, "24-family-qr");
  await mira.page.getByRole("button", { name: "Close" }).click();
  await openChat(mira.page, "Nico");
  await mira.page.getByRole("button", { name: "About Nico" }).click();
  await expect(mira.page.getByRole("button", { name: "Block Nico" })).toBeVisible();
  await shoot(mira.page, "25-person-block-report");
  const iphone = await browser.newContext({
    userAgent: "Mozilla/5.0 (iPhone; CPU iPhone OS 19_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/19.0 Mobile/15E148 Safari/604.1",
    hasTouch: true,
    isMobile: true,
  });
  const ip = await iphone.newPage();
  await ip.goto("/i/somecode123#uabc.token_1");
  await expect(ip.getByRole("link", { name: "Open in the Miisiij app" })).toBeVisible();
  await shoot(ip, "26-iphone-invitation");
  await iphone.close();

  await nico.ctx.close();
  await mira.ctx.close();
  await jun.ctx.close();
});
