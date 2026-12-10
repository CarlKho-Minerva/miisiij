// What the welcome screen offers. A server that lets people start without an
// invitation answers server.info with open_signup: true; then "Start a new
// family" is the main way in. Anything else (closed, an older server that
// leaves the field out, unreachable, or no answer yet) shows the screen as it
// always was.

export type Door = "open" | "closed";

export type ServerInfoAnswer = { ok: true; info: { open_signup?: boolean } | null | undefined } | { ok: false } | null;

export function doorFrom(answer: ServerInfoAnswer): Door {
  return answer && answer.ok && answer.info?.open_signup === true ? "open" : "closed";
}

export interface WelcomeCopy {
  lead: string;
  /** Start a new family is offered only when the door is open. */
  startNew: boolean;
}

export function welcomeCopy(door: Door): WelcomeCopy {
  return door === "open"
    ? { lead: "Start a family of your own, or join one with an invitation. Your keys are made in this browser and never leave it.", startNew: true }
    : { lead: "A private messenger for your family. Only the people you talk to can read what you send.", startNew: false };
}

/** The refusals that mean "this server will not let you start without an invitation". */
export const SIGNUP_REFUSALS = ["signup_closed", "signup_full", "signup_limited"] as const;

export function isSignupRefusal(code: string | undefined): boolean {
  return !!code && (SIGNUP_REFUSALS as readonly string[]).includes(code);
}

/** A first suggestion for the family's name, from the person's own name. */
export function suggestFamilyName(displayName: string): string {
  const words = displayName.trim().split(/\s+/).filter(Boolean);
  if (words.length >= 2) return `${words[words.length - 1]} family`;
  return "Family";
}
