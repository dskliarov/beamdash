import { test, expect } from "@playwright/test";
import { mkdirSync, writeFileSync } from "node:fs";

// Responsive check at three widths. Measures visible interactive controls and
// attaches a screenshot per page and width so they can be read by eye.
const WIDTHS = [375, 768, 1280];
const PAGES = ["/", "/logs", "/compare", "/settings"];

for (const width of WIDTHS) {
  for (const path of PAGES) {
    test(`${path} at ${width}px: no page errors, controls measured`, async ({ page }, testInfo) => {
      const errors: string[] = [];
      page.on("pageerror", (e) => errors.push(`pageerror: ${e.message}`));
      page.on("console", (m) => {
        if (m.type() === "error") errors.push(`console: ${m.text()}`);
      });

      await page.setViewportSize({ width, height: 900 });
      await page.goto(path);
      await page.waitForLoadState("networkidle");

      const controls = await page
        .locator("button, a[href], [role=button], input, select, textarea")
        .evaluateAll((els) =>
          els
            .map((el) => {
              const r = el.getBoundingClientRect();
              const style = getComputedStyle(el);
              const visible = r.width > 0 && r.height > 0 && style.visibility !== "hidden" && style.display !== "none";
              return {
                tag: el.tagName.toLowerCase(),
                text: (el.textContent || (el as HTMLInputElement).value || el.getAttribute("aria-label") || "").trim().slice(0, 40),
                w: Math.round(r.width),
                h: Math.round(r.height),
                visible,
              };
            })
            .filter((c) => c.visible),
        );

      const small = controls.filter((c) => c.h < 44 || c.w < 44);

      mkdirSync("test-results/responsive", { recursive: true });
      writeFileSync(
        `test-results/responsive/${testInfo.project.name}-${path.replace(/\//g, "_") || "root"}-${width}.json`,
        JSON.stringify({ total: controls.length, under44: small }, null, 2),
      );
      await testInfo.attach(`${path.replace(/\//g, "_") || "root"}-${width}-controls.json`, {
        body: JSON.stringify({ total: controls.length, under44: small }, null, 2),
        contentType: "application/json",
      });
      const png = await page.screenshot({ fullPage: true });
      writeFileSync(`test-results/responsive/${testInfo.project.name}-${path.replace(/\//g, "_") || "root"}-${width}.png`, png);
      await testInfo.attach(`${path.replace(/\//g, "_") || "root"}-${width}.png`, {
        body: png,
        contentType: "image/png",
      });

      expect(errors, errors.join("\n")).toEqual([]);
    });
  }
}
