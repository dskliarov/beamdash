import { mkdirSync } from "node:fs";
import { defineConfig, devices } from "@playwright/test";

const port = Number(process.env.PORT ?? 4000);
const configDir = process.env.BEAMDASH_CONFIG_DIR ?? `/tmp/beamdash-e2e-${port}`;
mkdirSync(configDir, { recursive: true });

export default defineConfig({
  testDir: ".",
  testMatch: "**/*.spec.ts",
  outputDir: "test-results",
  reporter: [["list"], ["html", { outputFolder: "playwright-report", open: "never" }]],
  use: {
    baseURL: `http://localhost:${port}`,
    trace: "retain-on-failure",
  },
  projects: [
    { name: "desktop", use: { ...devices["Desktop Chrome"] } },
    { name: "mobile", use: { ...devices["Pixel 5"] } },
  ],
  webServer: {
    command: "mix phx.server",
    cwd: "..",
    url: `http://localhost:${port}`,
    reuseExistingServer: false,
    timeout: 240_000,
    env: {
      PORT: String(port),
      BEAMDASH_CONFIG_DIR: configDir,
      BEAMDASH_STORE_FILE: `${configDir}/events.sqlite3`,
    },
  },
});
