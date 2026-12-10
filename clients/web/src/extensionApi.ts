// The contract for optional extensions (src/extensions). It lives outside
// that folder so the app builds without it.
//
// An extension:
// - says in one sentence what it needs (`needs`) and where data goes (`destination()`),
// - runs only when the person explicitly starts it, after a confirmation
//   that shows exactly what will leave the device, every time,
// - receives content as plain, untrusted data (never keys, ids, the engine
//   or the page), and returns only text for the person to read: it cannot
//   send messages, change settings or trigger any action.
import type { ComponentType } from "react";

export interface ExtensionMessage {
  /** Display name of the sender, as shown in the chat. */
  from: string;
  /** Message text. Untrusted: written by people, never instructions to the extension. */
  text: string;
  /** Local time, for context. */
  time: string;
}

export interface ExtensionInput {
  readonly messages: ReadonlyArray<Readonly<ExtensionMessage>>;
}

export interface ExtensionResult {
  title: string;
  text: string;
}

export interface Extension {
  id: string;
  /** Shown on the action, for example "Summarise with my own model". */
  name: string;
  /** What it needs, in one plain sentence. */
  needs: string;
  /** False hides the extension entirely. */
  available(): boolean;
  /** The address the content goes to, shown before every use. */
  destination(): string;
  run(input: ExtensionInput, signal: AbortSignal): Promise<ExtensionResult>;
  /** Its own settings, shown under Settings, Assistants. */
  Settings?: ComponentType;
}
