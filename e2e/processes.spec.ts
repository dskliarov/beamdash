import { test, expect } from "@playwright/test";
import { execSync } from "node:child_process";
import { mkdirSync, writeFileSync } from "node:fs";
import { hostname } from "node:os";

// Connected Processes page at desktop and mobile widths. Needs the fixture node
// running (see e2e/connected.spec.ts). Saves screenshots and a list of controls
// under 44px to test-results/processes/.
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

for (const [label, width] of [["desktop", 1280], ["mobile", 375]] as const) {
  test(`Processes page connected at ${label}`, async ({ page }, testInfo) => {
    test.setTimeout(240_000);
    test.skip(!fixtureUp(), "needs the fixture node running, or FIXTURE_NODE set");
    const errors: string[] = [];
    page.on("pageerror", (e) => errors.push(`pageerror: ${e.message}`));
    page.on("console", (m) => {
      if (m.type() === "error") errors.push(`console: ${m.text()}`);
    });

    await page.setViewportSize({ width, height: 900 });
    await page.goto("/");
    // The server keeps the connection across tests, so connect only when the form is shown.
    if (await page.locator("#conn-node").isVisible()) {
      await page.locator("#conn-node").fill(NODE);
      await page.getByLabel("Cookie").fill(COOKIE);
      await page.getByRole("button", { name: "Connect" }).click();
    }
    await expect(page.locator('nav[aria-label="Main"]')).toBeVisible({ timeout: 30_000 });
    await expect(page.getByText(/Not connected/i)).toHaveCount(0, { timeout: 30_000 });

    await page.locator('nav[aria-label="Main"] a[href="/"]').first().click();
    await page.goto("/processes");
    await page.waitForLoadState("networkidle");

    const measure = await page.evaluate(() => {
      const table = document.querySelector<HTMLElement>(".processes-table");
      const rows = Array.from(document.querySelectorAll<HTMLElement>(".processes-table tbody tr"));
      const cells = Array.from(document.querySelectorAll<HTMLElement>(".processes-table tbody tr:first-child td"));
      return {
        pageScrollWidth: document.documentElement.scrollWidth,
        pageHeight: document.documentElement.scrollHeight,
        tableWidth: table ? Math.round(table.getBoundingClientRect().width) : null,
        tableHeight: table ? Math.round(table.getBoundingClientRect().height) : null,
        rowCount: rows.length,
        firstRowHeights: rows.slice(0, 5).map((r) => Math.round(r.getBoundingClientRect().height)),
        firstRowCellWidths: cells.map((c) => Math.round(c.getBoundingClientRect().width)),
        firstRowCellHeights: cells.map((c) => Math.round(c.getBoundingClientRect().height)),
        statusPillOverflow: Array.from(document.querySelectorAll<HTMLElement>(".processes-table tbody td:nth-child(4) > *")).some((el) => el.scrollWidth > el.parentElement!.clientWidth),
      };
    });
    mkdirSync("test-results/processes", { recursive: true });
    writeFileSync(`test-results/processes/${testInfo.project.name}-${label}-measure.json`, JSON.stringify(measure, null, 2));

    const small = await page
      .locator("button, a[href], [role=button], input, select, textarea")
      .evaluateAll((els) =>
        els
          .filter((el) => {
            const r = el.getBoundingClientRect();
            return r.width > 0 && r.height > 0;
          })
          .map((el) => {
            const r = el.getBoundingClientRect();
            return { tag: el.tagName.toLowerCase(), text: (el.textContent || "").trim().slice(0, 40), w: Math.round(r.width), h: Math.round(r.height) };
          })
          .filter((c) => c.h < 44 || c.w < 44),
      );

    mkdirSync("test-results/processes", { recursive: true });
    const png = await page.screenshot({ fullPage: true });
    writeFileSync(`test-results/processes/${testInfo.project.name}-${label}.png`, png);
    writeFileSync(`test-results/processes/${testInfo.project.name}-${label}-small-controls.json`, JSON.stringify(small, null, 2));
    expect(errors, errors.join("\n")).toEqual([]);
  });
}
