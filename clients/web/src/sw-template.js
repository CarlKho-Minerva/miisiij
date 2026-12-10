// Miisiij service worker. Built by vite.config.ts with the exact file list
// of this build. It caches the app shell so Miisiij opens offline and shows
// what is stored on this device. It never caches or touches /v1 (the
// server API), /rtc (calls) or anything from another origin.
const VERSION = __VERSION__;
const SHELL = __SHELL__;
const CACHE = `miisiij-shell-${VERSION}`;

self.addEventListener("install", (event) => {
  event.waitUntil(
    caches
      .open(CACHE)
      .then((c) => c.addAll(SHELL.map((u) => new Request(u, { cache: "reload" }))))
      .then(() => self.skipWaiting()),
  );
});

self.addEventListener("activate", (event) => {
  event.waitUntil(
    caches
      .keys()
      .then((keys) => Promise.all(keys.filter((k) => k.startsWith("miisiij-shell-") && k !== CACHE).map((k) => caches.delete(k))))
      .then(() => self.clients.claim()),
  );
});

function passThrough(url) {
  return url.origin !== self.location.origin || url.pathname.startsWith("/v1") || url.pathname.startsWith("/rtc") || url.pathname === "/sw.js";
}

self.addEventListener("fetch", (event) => {
  const req = event.request;
  if (req.method !== "GET") return;
  const url = new URL(req.url);
  if (passThrough(url)) return;
  if (req.mode === "navigate") {
    // Network first so updates arrive; the cached shell when offline.
    event.respondWith(
      fetch(req).catch(() => caches.match("/index.html", { cacheName: CACHE, ignoreVary: true }).then((r) => r || Response.error())),
    );
    return;
  }
  // ignoreVary: module scripts and the wasm are fetched with an Origin
  // header that the install-time requests did not have.
  event.respondWith(caches.match(req, { cacheName: CACHE, ignoreVary: true }).then((hit) => hit || fetch(req)));
});
