// A tiny path router. Paths: "/", "/family", "/c/<conv id>", "/settings", "/settings/<section>",
// "/i/<invitation code>" (handled by onboarding).
import { useSyncExternalStore } from "react";

const listeners = new Set<() => void>();

function emit() {
  for (const l of listeners) l();
}

if (typeof window !== "undefined") window.addEventListener("popstate", emit);

export function navigate(path: string, replace = false) {
  if (path === location.pathname) return;
  if (replace) history.replaceState(null, "", path);
  else history.pushState(null, "", path);
  emit();
}

export function usePath(): string {
  return useSyncExternalStore(
    (l) => {
      listeners.add(l);
      return () => listeners.delete(l);
    },
    () => location.pathname,
  );
}

export type Route =
  | { name: "list" }
  | { name: "family" }
  | { name: "chat"; convId: string }
  | { name: "settings"; section: string | null }
  | { name: "diagnostics" };

export function parseRoute(path: string): Route {
  const parts = path.split("/").filter(Boolean).map(decodeURIComponent);
  if (parts[0] === "c" && parts[1]) return { name: "chat", convId: parts[1] };
  if (parts[0] === "family") return { name: "family" };
  if (parts[0] === "settings") return { name: "settings", section: parts[1] ?? null };
  return { name: "list" };
}

export function chatPath(convId: string) {
  return `/c/${encodeURIComponent(convId)}`;
}
