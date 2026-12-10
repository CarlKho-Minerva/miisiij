import { StrictMode } from "react";
import { createRoot } from "react-dom/client";
import { Root } from "./app/Root";
import { applyTheme } from "./settings/prefs";
import "./styles/app.css";

applyTheme();

// The static pages live at /privacy/ and /support/. A server that answers
// /privacy with the app (its fallback) lands here: go to the real page.
if (location.pathname === "/privacy" || location.pathname === "/support") location.replace(`${location.pathname}/`);

if (import.meta.env.PROD && "serviceWorker" in navigator && !("__TAURI_INTERNALS__" in window)) {
  window.addEventListener("load", () => {
    navigator.serviceWorker.register("/sw.js").catch(() => undefined);
  });
}

createRoot(document.getElementById("root")!).render(
  <StrictMode>
    <Root />
  </StrictMode>,
);
