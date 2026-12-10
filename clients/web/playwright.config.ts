import { defineConfig } from "@playwright/test";

// End-to-end tests run against the production build served by `vite
// preview` on 5199 (same headers as the Miisiij server), which proxies
// /v1 and /rtc to the local server on 7490 and LiveKit on 7890. Start
// those with scripts/local-servers.sh first.
export default defineConfig({
  testDir: "e2e",
  outputDir: "test-results/playwright",
  timeout: 120_000,
  expect: { timeout: 20_000 },
  workers: 1,
  fullyParallel: false,
  reporter: [["list"]],
  use: {
    baseURL: "http://127.0.0.1:5199",
    trace: "retain-on-failure",
    launchOptions: {
      args: [
        "--use-fake-device-for-media-stream",
        "--use-fake-ui-for-media-stream",
        "--autoplay-policy=no-user-gesture-required",
        // LiveKit on this machine only offers 127.0.0.1 candidates; Chrome
        // leaves loopback out of WebRTC unless told otherwise.
        "--allow-loopback-in-peer-connection",
      ],
    },
    permissions: ["microphone", "camera", "notifications", "clipboard-read", "clipboard-write"],
  },
  webServer: {
    command: "npx vite preview",
    url: "http://127.0.0.1:5199",
    reuseExistingServer: true,
  },
});
