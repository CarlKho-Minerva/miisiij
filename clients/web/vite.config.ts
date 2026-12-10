import { defineConfig, type Plugin } from "vite";
import react from "@vitejs/plugin-react";
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";

const pkg = JSON.parse(readFileSync(new URL("./package.json", import.meta.url), "utf8")) as { version: string };
import { fileURLToPath } from "node:url";

// The Miisiij server and the LiveKit call server for local development.
// The dev and preview servers proxy /v1 and /rtc to them, so the app is
// same-origin exactly as it is when the Miisiij server serves the build.
const API = process.env.MIISIIJ_DEV_SERVER ?? "http://127.0.0.1:7490";
const RTC = process.env.MIISIIJ_DEV_LIVEKIT ?? "http://127.0.0.1:7890";
const PORT = Number(process.env.MIISIIJ_WEB_PORT ?? 5199);

// Building without the optional extensions: the app imports "@extensions",
// which resolves to an empty registry when MIISIIJ_NO_EXTENSIONS is set, so
// the src/extensions folder can be deleted without breaking the build.
const noExtensions = process.env.MIISIIJ_NO_EXTENSIONS === "1";
const extensionsEntry = fileURLToPath(
  new URL(noExtensions ? "./src/extensions-off.ts" : "./src/extensions/index.ts", import.meta.url),
);

// The same security headers the Miisiij server sends with the web app
// (crates/server/src/routes/mod.rs, web_router), so preview runs under them.
const serverHeaders: Record<string, string> = {
  "content-security-policy":
    "default-src 'self'; connect-src 'self' wss: https:; img-src 'self' blob: data:; media-src 'self' blob:; worker-src 'self' blob:; script-src 'self' 'wasm-unsafe-eval'; style-src 'self' 'unsafe-inline'; frame-ancestors 'none'",
  "cross-origin-opener-policy": "same-origin",
  "cross-origin-embedder-policy": "require-corp",
  "x-content-type-options": "nosniff",
  "referrer-policy": "no-referrer",
};

const proxy = {
  "/v1": { target: API, ws: true, changeOrigin: false },
  "/rtc": { target: RTC, ws: true, changeOrigin: true },
};

/** Writes sw.js with the exact list of files in this build, so the
 *  service worker can cache the app shell. Its version is a hash of that
 *  list, so a new build replaces the old cache. */
function serviceWorker(): Plugin {
  return {
    name: "miisiij-service-worker",
    apply: "build",
    generateBundle(_opts, bundle) {
      const files = Object.keys(bundle)
        .filter((f) => !f.endsWith(".map"))
        .map((f) => "/" + f);
      const shell = ["/", "/index.html", "/manifest.webmanifest", ...publicFiles(), ...files];
      const unique = [...new Set(shell)].sort();
      const version = createHash("sha256").update(unique.join("\n")).digest("hex").slice(0, 16);
      const template = readFileSync(new URL("./src/sw-template.js", import.meta.url), "utf8");
      const source = template
        .replace("__VERSION__", JSON.stringify(version))
        .replace("__SHELL__", JSON.stringify(unique));
      this.emitFile({ type: "asset", fileName: "sw.js", source });
    },
  };
}

function publicFiles(): string[] {
  return ["/icon.svg", "/icon-192.png", "/icon-512.png", "/icon-maskable-512.png", "/apple-touch-icon.png"];
}

export default defineConfig({
  plugins: [react(), serviceWorker()],
  define: { __APP_VERSION__: JSON.stringify(pkg.version) },
  resolve: { alias: { "@extensions": extensionsEntry } },
  build: { target: "es2022", sourcemap: false, chunkSizeWarningLimit: 1500 },
  worker: { format: "es" },
  server: { host: "127.0.0.1", port: PORT, strictPort: true, proxy },
  preview: { host: "127.0.0.1", port: PORT, strictPort: true, proxy, headers: serverHeaders },
  test: { include: ["src/**/*.test.ts"], environment: "node" },
} as any);
