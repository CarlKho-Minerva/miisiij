import { test, expect } from "@playwright/test";
import { inviteAndJoin, message, openChat, send, signUpWithCode } from "./helpers";

test("two people join through a real invitation and talk both ways; history survives a reload", async ({ browser }) => {
  const nico = await signUpWithCode(browser, "Nico");
  const mira = await inviteAndJoin(browser, nico, "Mira");

  // Mira's app opened the conversation with Nico at once. Mira writes first.
  await send(mira.page, "kumusta from Mira");
  await openChat(nico.page, "Mira");
  await expect(message(nico.page, "kumusta from Mira")).toBeVisible();

  await send(nico.page, "hello back from Nico");
  await expect(message(mira.page, "hello back from Nico")).toBeVisible();

  // Delivery state on Nico's side reaches delivered or read.
  await expect(message(nico.page, "hello back from Nico").getByTestId("delivery")).toHaveAttribute("aria-label", /Delivered|Read/);

  // Reload: the encrypted store keeps identity and history.
  await mira.page.reload();
  await openChat(mira.page, "Nico");
  await expect(message(mira.page, "kumusta from Mira")).toBeVisible();
  await expect(message(mira.page, "hello back from Nico")).toBeVisible();
  await send(mira.page, "after reload");
  await expect(message(nico.page, "after reload")).toBeVisible();

  await nico.ctx.close();
  await mira.ctx.close();
});
