import { test, expect } from "@playwright/test";

const routes = ["/", "/settings", "/compare", "/logs", "/plugins/none/page"];

for (const route of routes) {
  test(`${route} renders with no page errors`, async ({ page }, testInfo) => {
    const errors: string[] = [];
    page.on("pageerror", (error) => errors.push(error.message));
    page.on("console", (message) => {
      if (message.type() === "error") errors.push(message.text());
    });

    await page.goto(route);
    await expect(page.locator("body")).toBeVisible();

    await testInfo.attach(`screenshot${route.replace(/\//g, "_")}`, {
      body: await page.screenshot({ fullPage: true }),
      contentType: "image/png",
    });

    expect(errors).toEqual([]);
  });
}
