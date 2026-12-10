// Joins a deployed server from the demo account's invitation link, checks the
// demo greets and answers, then deletes the test account. The server needs
// MIISIIJ_DEMO=1; the link comes from `miisiij-demo invite` on that server
// (with MIISIIJ_DEMO_DIR set to the demo's folder in the data directory).
//   LINK=<invitation link from the demo account> node tests/live/demo.mjs
import path from "node:path";
import { fileURLToPath } from "node:url";
const HERE = path.dirname(fileURLToPath(import.meta.url));
const { chromium } = await import(path.join(HERE, "../../clients/web/node_modules/playwright/index.mjs"));
const LINK = process.env.LINK; if (!LINK) throw new Error("set LINK");
const browser = await chromium.launch({ headless: true });
const page = await (await browser.newContext({ viewport: { width: 1100, height: 800 } })).newPage();
const username = `livetest_d${Date.now().toString(36).slice(-6)}`;
const out = { ok: false };
try {
  await page.goto(LINK);
  await page.getByRole("heading", { name: /invited you/ }).waitFor({ timeout: 30000 });
  out.invited_by = (await page.getByRole("heading", { name: /invited you/ }).innerText()).trim();
  await page.getByLabel("Your name").fill("Live Test");
  await page.getByRole("button", { name: "Continue" }).click();
  await page.getByLabel("Username").fill(username);
  await page.getByRole("button", { name: "Create my account" }).click();
  await page.getByRole("region", { name: /Conversation with/ }).waitFor({ timeout: 60000 });
  const greeting = page.getByTestId("message").filter({ hasText: "I am the Miisiij demo account" });
  let t = Date.now(); await greeting.first().waitFor({ timeout: 60000 }); out.greeting_after_ms = Date.now() - t;
  const box = page.getByRole("textbox", { name: "Message" });
  await box.fill("kumusta from the live test"); t = Date.now(); await box.press("Enter");
  await page.getByTestId("message").filter({ hasText: 'You wrote: "kumusta from the live test"' }).first().waitFor({ timeout: 60000 });
  out.answer_after_ms = Date.now() - t;
  out.ok = true;
} catch (e) { out.error = String(e.message ?? e).slice(0, 300); }
try {
  await page.getByRole("button", { name: "Settings" }).click();
  await page.getByText("Sign out or delete account").first().click();
  await page.getByRole("button", { name: "Delete my account" }).click();
  await page.getByLabel("Type your username to confirm").fill(username);
  await page.getByRole("button", { name: "Delete everything" }).click();
  await page.getByRole("button", { name: /I have an invitation/ }).waitFor({ timeout: 30000 });
  out.cleanup = "account deleted";
} catch (e) { out.cleanup = "NOT deleted: " + String(e.message).slice(0, 120); }
await browser.close();
console.log(JSON.stringify(out));
process.exit(out.ok ? 0 : 1);
