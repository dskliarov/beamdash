import { test } from "@playwright/test";
import { execSync } from "node:child_process";
import { mkdirSync, writeFileSync } from "node:fs";

// Measures each route's shell: navigation timing, transferred JS/CSS bytes, DOM
// size. No node is connected, so this measures the page shell, not connected
// content. Writes test-results/perf/<label>-<project>.json for before/after comparison.
// Skipped while a fixture node is up: the connected specs share this server, so
// the shells would be measured with a connection open.
function fixtureUp() {
  if (process.env.FIXTURE_NODE) return true;
  try {
    return execSync("epmd -names", { stdio: ["ignore", "pipe", "ignore"] }).toString().includes("name beamdash_fixture at ");
  } catch {
    return false;
  }
}

const LABEL = process.env.PERF_LABEL ?? "run";
const ROUTES = [
  "/",
  "/processes",
  "/system",
  "/nodes",
  "/load",
  "/apps",
  "/modules",
  "/console",
  "/memory",
  "/compare",
  "/kubernetes",
  "/logs",
  "/gc",
  "/trace",
  "/seq",
  "/profile",
  "/crashes",
  "/insights",
  "/snapshots",
  "/settings",
];

test("measure route shells", async ({ browser }, testInfo) => {
  test.setTimeout(600_000);
  test.skip(fixtureUp(), "a fixture node is connected; the shells would not be disconnected");
  const results: Record<string, unknown> = {};

  for (const route of ROUTES) {
    // Fresh context per route so the browser cache cannot hide transfer sizes.
    const context = await browser.newContext({ viewport: { width: 1280, height: 900 } });
    const page = await context.newPage();
    const client = await context.newCDPSession(page);
    await client.send("Network.enable");
    const bytes: Record<string, number> = {};
    client.on("Network.loadingFinished", (e: { encodedDataLength: number; requestId: string }) => {
      bytes[e.requestId] = e.encodedDataLength;
    });
    const types: Record<string, string> = {};
    client.on("Network.responseReceived", (e: { requestId: string; type: string; response: { url: string } }) => {
      types[e.requestId] = `${e.type}|${e.response.url}`;
    });

    const started = Date.now();
    let status: number | string = "ok";
    try {
      const resp = await page.goto(route, { waitUntil: "load", timeout: 30_000 });
      status = resp?.status() ?? "no response";
    } catch (e) {
      status = `error: ${(e as Error).message.split("\n")[0]}`;
    }
    await page.waitForTimeout(300);

    const timing = await page.evaluate(() => {
      const nav = performance.getEntriesByType("navigation")[0] as PerformanceNavigationTiming | undefined;
      const fcp = performance.getEntriesByName("first-contentful-paint")[0];
      return {
        domContentLoaded: nav ? Math.round(nav.domContentLoadedEventEnd) : null,
        load: nav ? Math.round(nav.loadEventEnd) : null,
        fcp: fcp ? Math.round(fcp.startTime) : null,
        domNodes: document.getElementsByTagName("*").length,
      };
    });

    let js = 0;
    let css = 0;
    for (const [id, info] of Object.entries(types)) {
      const [type, url] = [info.split("|")[0], info.split("|").slice(1).join("|")];
      const size = bytes[id] ?? 0;
      if (url.includes("/assets/") && url.endsWith(".js")) js += size;
      else if (url.includes("/assets/") && url.endsWith(".css")) css += size;
      void type;
    }

    results[route] = {
      status,
      wallMs: Date.now() - started,
      ...timing,
      jsBytes: js,
      cssBytes: css,
    };
    await client.detach();
    await context.close();
  }

  mkdirSync("test-results/perf", { recursive: true });
  writeFileSync(`test-results/perf/${LABEL}-${testInfo.project.name}.json`, JSON.stringify(results, null, 2));
});
