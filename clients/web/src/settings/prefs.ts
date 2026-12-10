// Preferences that belong to this browser only (not to the account).
// Nothing secret lives here.
import { useSyncExternalStore } from "react";

export interface Prefs {
  theme: "system" | "light" | "dark";
  sound: boolean;
  notifications: boolean;
  echoCancellation: boolean;
  noiseSuppression: boolean;
  autoGainControl: boolean;
  micId: string;
  speakerId: string;
  cameraId: string;
  /** Optional assistant: the address of the person's own model. Empty is off. */
  assistantUrl: string;
  assistantModel: string;
}

const KEY = "miisiij.prefs.v1";
const defaults: Prefs = {
  theme: "system",
  sound: true,
  notifications: true,
  echoCancellation: true,
  noiseSuppression: true,
  autoGainControl: true,
  micId: "",
  speakerId: "",
  cameraId: "",
  assistantUrl: "",
  assistantModel: "",
};

function load(): Prefs {
  try {
    return { ...defaults, ...(JSON.parse(localStorage.getItem(KEY) ?? "{}") as Partial<Prefs>) };
  } catch {
    return { ...defaults };
  }
}

let prefs: Prefs = typeof localStorage !== "undefined" ? load() : { ...defaults };
const listeners = new Set<() => void>();

export function getPrefs(): Prefs {
  return prefs;
}

export function setPrefs(patch: Partial<Prefs>) {
  prefs = { ...prefs, ...patch };
  try {
    localStorage.setItem(KEY, JSON.stringify(prefs));
  } catch {
    /* private mode: keep in memory */
  }
  applyTheme();
  for (const l of listeners) l();
}

export function usePrefs(): Prefs {
  return useSyncExternalStore(
    (l) => {
      listeners.add(l);
      return () => listeners.delete(l);
    },
    () => prefs,
  );
}

export function applyTheme() {
  const root = document.documentElement;
  if (prefs.theme === "system") root.removeAttribute("data-theme");
  else root.setAttribute("data-theme", prefs.theme);
}

export function clearPrefs() {
  try {
    localStorage.removeItem(KEY);
  } catch {
    /* nothing to clear */
  }
  prefs = { ...defaults };
}
