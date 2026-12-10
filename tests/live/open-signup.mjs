// Live check of "start without an invitation": on a deployed server, with the
// door open, a person with no invitation creates an account, starts a
// family, sees its code, and then deletes the account again.
//   BASE=https://miisiij.example.org node tests/live/open-signup.mjs
// Prints one JSON object. Exit 0 only when every step passed AND the test
// account was deleted. Run it from clients/web so Playwright resolves.
import { chromium } from "playwright";

if (!process.env.BASE) throw new Error("set BASE to the server's address, for example https://chat.example.org");
const base = process.env.BASE.replace(/\/$/, "");
const username = "livetest_" + Math.random().toString(36).slice(2, 10);
const out = { base, username, steps: [] };
const step = (name) => out.steps.push(name);

const info = await (await fetch(base + "/v1/info")).json();
out.open_signup = info.open_signup === true;
if (!out.open_signup) {
  out.result = "the server says open_signup is not true; nothing was created";
  console.log(JSON.stringify(out, null, 2));
  process.exit(2);
}

const browser = await chromium.launch();
const page = await (await browser.newContext({ viewport: { width: 390, height: 844 } })).newPage();
let created = false;
try {
  await page.goto(base + "/", { waitUntil: "domcontentloaded" });
  await page.getByRole("button", { name: "Start a new family" }).click({ timeout: 45000 });
  step("welcome offers Start a new family");
  await page.getByLabel("Username").fill(username);
  await page.getByRole("button", { name: "Continue" }).click();
  await page.getByLabel("Your name").fill("Live Test");
  await page.getByRole("button", { name: "Create my account" }).click();
  await page.getByRole("heading", { name: /What is your family called/ }).waitFor({ timeout: 90000 });
  created = true;
  step("account created with no invitation");
  await page.getByLabel("Name of the family").fill("Live Test family");
  await page.getByRole("button", { name: "Make the family" }).click();
  await page.getByRole("heading", { name: /Your family code/ }).waitFor({ timeout: 60000 });
  step("family started and its code shown");
  await page.getByRole("button", { name: "Open the family chat" }).click();
  await page.getByRole("textbox", { name: "Message" }).waitFor({ timeout: 30000 });
  step("family chat opened");
  out.result = "passed";
} catch (e) {
  out.result = "FAILED: " + String(e.message).split("\n")[0].slice(0, 200);
  try { out.screen = (await page.locator("body").innerText()).slice(0, 400); } catch { /* page gone */ }
}

if (created) {
  try {
    await page.goto(base + "/", { waitUntil: "domcontentloaded" });
    await page.getByRole("button", { name: "Settings" }).click({ timeout: 45000 });
    await page.getByText("Sign out or delete account").first().click();
    await page.getByRole("button", { name: "Delete my account" }).click();
    await page.getByLabel("Type your username to confirm").fill(username);
    await page.getByRole("button", { name: "Delete everything" }).click();
    await page.getByRole("button", { name: /Start a new family|I have an invitation/ }).first().waitFor({ timeout: 45000 });
    out.cleanup = "account deleted";
  } catch (e) {
    out.cleanup = "NOT deleted: " + String(e.message).split("\n")[0].slice(0, 160);
  }
} else {
  out.cleanup = "nothing to delete";
}
await browser.close();
console.log(JSON.stringify(out, null, 2));
process.exit(out.result === "passed" && out.cleanup !== undefined && !out.cleanup.startsWith("NOT") ? 0 : 1);
