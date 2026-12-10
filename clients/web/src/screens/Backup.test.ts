// The backup screen in each of its states, rendered to markup.
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, it } from "vitest";
import type { ArchiveStatus } from "../core/types";
import { BackupView, type BackupViewProps } from "./Backup";

const NOTICE =
  "Miisiij keeps an encrypted copy of your messages on your family's server. Your devices and your recovery kit can open it. Anyone who gets your recovery kit could read it too.";
const NOW = new Date(2026, 11, 10, 15, 0).getTime();
const status = (over: Partial<ArchiveStatus> = {}): ArchiveStatus => ({ enabled: false, last_success: null, size: 0, last_error: null, due: false, notice: NOTICE, ...over });
const noop = () => undefined;

function render(over: Partial<BackupViewProps>): { html: string; text: string } {
  const props: BackupViewProps = { status: status(), keeps: true, busy: null, needsKit: null, note: null, now: NOW, onSwitch: noop, onBackUpNow: noop, onMakeKit: noop, ...over };
  const html = renderToStaticMarkup(createElement(BackupView, props));
  const text = html.replace(/<[^>]+>/g, " ").replace(/&#x27;/g, "'").replace(/\s+/g, " ");
  return { html, text };
}
const switchTag = (html: string) => html.match(/<input[^>]*role="switch"[^>]*>/)?.[0] ?? "";

describe("the message backup screen", () => {
  it("off: an unchecked switch named Back up my messages, no notice, no button", () => {
    const { html, text } = render({});
    const sw = switchTag(html);
    expect(sw).toContain('aria-label="Back up my messages"');
    expect(sw).not.toContain("checked");
    expect(sw).not.toContain("disabled");
    expect(text).not.toContain(NOTICE);
    expect(text).not.toContain("Back up now");
    expect(text).toContain("This browser backs up only while Miisiij is open in it, about once a day.");
  });

  it("on: the engine's notice, the last backup in words, Back up now", () => {
    const { html, text } = render({ status: status({ enabled: true, last_success: new Date(2026, 11, 10, 3, 10).getTime(), size: 65_571 }) });
    expect(switchTag(html)).toContain("checked");
    expect(text).toContain(NOTICE);
    expect(text).toMatch(/Last backed up today at 3:10\sAM\. The copy on the server is 64 KB\./);
    expect(html).toMatch(/<button[^>]*>Back up now<\/button>/);
  });

  it("on, while backing up: the button says so and waits", () => {
    const { html } = render({ status: status({ enabled: true }), busy: "now" });
    expect(html).toMatch(/<button[^>]*disabled=""[^>]*>Backing up<\/button>/);
  });

  it("needs a kit: the engine's sentence and a button to make one", () => {
    const { html, text } = render({ needsKit: "Make a recovery kit first, so a new phone can open your backup." });
    expect(html).toMatch(/role="alert"[^>]*>Make a recovery kit first, so a new phone can open your backup\.</);
    expect(html).toMatch(/<button[^>]*>Make a recovery kit<\/button>/);
    expect(switchTag(html)).not.toContain("checked");
    expect(text).not.toContain(NOTICE);
  });

  it("a server that keeps no backups: the switch is disabled with one sentence", () => {
    const { html, text } = render({ keeps: false });
    expect(switchTag(html)).toContain("disabled");
    expect(text).toContain("This server does not keep message backups.");
  });

  it("a server that stopped keeping backups still lets the switch be turned off", () => {
    const { html } = render({ keeps: false, status: status({ enabled: true }) });
    expect(switchTag(html)).not.toContain("disabled");
  });

  it("error: the last error exactly as the engine gives it", () => {
    const err = "Your messages are too large to back up on this server, which keeps backups of up to 67.1 MB. Ask the person who runs it to raise the limit.";
    const { html } = render({ status: status({ enabled: true, last_error: err }) });
    expect(html).toContain(`role="alert" data-testid="backup-error">${err}</p>`);
  });

  it("removal waiting for the network is said plainly", () => {
    const { text } = render({ note: { text: "Backups are off on this device. The copy on the server will be removed when the network is back.", tone: "info" } });
    expect(text).toContain("The copy on the server will be removed when the network is back.");
  });

  it("while status is read the switch cannot be pressed", () => {
    expect(switchTag(render({ status: null }).html)).toContain("disabled");
  });
});
