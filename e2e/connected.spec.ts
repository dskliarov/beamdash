import { test, expect } from "@playwright/test";
import { execSync } from "node:child_process";
import { mkdirSync, writeFileSync } from "node:fs";
import { hostname } from "node:os";

// Connects to a standalone fixture node that must already be running (started
// by hand with `elixir --sname beamdash_fixture --cookie beamdash_test_cookie`),
// then records which side-stripe rows are present and their computed box-shadow.
const NODE = process.env.FIXTURE_NODE ?? `beamdash_fixture@${hostname().split(".")[0]}`;
const COOKIE = process.env.FIXTURE_COOKIE ?? "beamdash_test_cookie";

// Skipped when no fixture node is up, so the ordinary UI run (scripts/harness/verify.sh) does not need one.
function fixtureUp() {
  if (process.env.FIXTURE_NODE) return true;
  try {
    return execSync("epmd -names", { stdio: ["ignore", "pipe", "ignore"] }).toString().includes("name beamdash_fixture at ");
  } catch {
    return false;
  }
}

const PAGES = ["/", "/processes", "/load", "/apps", "/memory", "/logs"];
const STRIPE_SELECTORS = [
  "tr.traced td:first-child",
  "tr.growing td:first-child",
  ".forecast-growing td:first-child",
  ".logs-tree-row.has-problems td:first-child",
];

test("connect to fixture node and record stripe states", async ({ page }, testInfo) => {
  test.setTimeout(240_000);
  test.skip(!fixtureUp(), "needs the fixture node running, or FIXTURE_NODE set");
  const errors: string[] = [];
  page.on("pageerror", (e) => errors.push(`pageerror: ${e.message}`));
  page.on("console", (m) => {
    if (m.type() === "error") errors.push(`console: ${m.text()}`);
  });

  await page.setViewportSize({ width: 1280, height: 900 });
  await page.goto("/");
  // The server keeps the connection across tests, so connect only when the form is shown.
  if (await page.locator("#conn-node").isVisible()) {
    await page.locator("#conn-node").fill(NODE);
    await page.getByLabel("Cookie").fill(COOKIE);
    await page.getByRole("button", { name: "Connect" }).click();
  }
  await expect(page.locator('nav[aria-label="Main"]')).toBeVisible({ timeout: 30_000 });
  await expect(page.getByText(/Not connected/i)).toHaveCount(0, { timeout: 30_000 });

  const report: Record<string, unknown> = {};
  for (const path of PAGES) {
    await page.locator(`nav[aria-label="Main"] a[href="${path}"]`).first().click();
    await page.waitForURL(`**${path}`);
    await page.waitForLoadState("networkidle");
    const found = await page.evaluate((selectors: string[]) => {
      return selectors.map((sel) => {
        const els = Array.from(document.querySelectorAll<HTMLElement>(sel));
        return {
          selector: sel,
          count: els.length,
          boxShadow: els[0] ? getComputedStyle(els[0]).boxShadow : null,
        };
      });
    }, STRIPE_SELECTORS);
    report[path] = found;
    await testInfo.attach(`connected${path.replace(/\//g, "_")}.png`, {
      body: await page.screenshot({ fullPage: true }),
      contentType: "image/png",
    });
  }

  mkdirSync("test-results/connected", { recursive: true });
  writeFileSync(`test-results/connected/stripes-${testInfo.project.name}.json`, JSON.stringify(report, null, 2));
  expect(errors, errors.join("\n")).toEqual([]);
});
