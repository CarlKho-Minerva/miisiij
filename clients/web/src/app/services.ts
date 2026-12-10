// The live engine connection and the stores built on it. Set once the
// engine worker is ready; replaced when the tab takes the store back.
import type { EngineClient } from "../core/client";
import type { AppStore } from "../state/store";
import type { CallManager } from "../calls/CallManager";

export const services: { engine: EngineClient | null; store: AppStore | null; calls: CallManager | null } = {
  engine: null,
  store: null,
  calls: null,
};

export function engine(): EngineClient {
  if (!services.engine) throw new Error("The engine is not ready.");
  return services.engine;
}

export function appStore(): AppStore {
  if (!services.store) throw new Error("The engine is not ready.");
  return services.store;
}

export function callManager(): CallManager {
  if (!services.calls) throw new Error("Calls are not ready.");
  return services.calls;
}

/** A readable device name for this browser, such as "Chrome on Mac". */
export function defaultDeviceName(): string {
  const ua = navigator.userAgent;
  const browser = /Edg\//.test(ua)
    ? "Edge"
    : /Firefox\//.test(ua)
      ? "Firefox"
      : /Chrome\//.test(ua)
        ? "Chrome"
        : /Safari\//.test(ua)
          ? "Safari"
          : "Browser";
  const os = /iPhone|iPad/.test(ua)
    ? "iPhone"
    : /Android/.test(ua)
      ? "Android"
      : /Mac OS X|Macintosh/.test(ua)
        ? "Mac"
        : /Windows/.test(ua)
          ? "Windows"
          : /Linux/.test(ua)
            ? "Linux"
            : "a computer";
  const desktopShell = "__TAURI_INTERNALS__" in window;
  return desktopShell ? `Miisiij desktop on ${os}` : `${browser} on ${os}`;
}

/** Plain-words version of an engine error for the person. */
export function errorWords(e: unknown): string {
  const code = (e as { code?: string })?.code;
  const message = (e as Error)?.message ?? String(e);
  switch (code) {
    case "network":
      return "The server could not be reached. Check your connection and try again.";
    case "invite_invalid":
      return "This invitation has expired or was already used. Ask for a new one.";
    case "username_taken":
      return "That username is taken. Try another.";
    case "rate_limited":
      return "Too many tries in a short time. Wait a minute and try again.";
    case "unauthorized":
      return "This device was signed out.";
    case "untrusted":
      return `A security check failed, so Miisiij stopped. ${message}`;
    case "too_large":
      return "That file is too large for this server.";
    case "storage":
      return "This device's storage failed. Close Miisiij and open it again.";
    default:
      return message.endsWith(".") ? message : `${message}.`;
  }
}
