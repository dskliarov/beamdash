---
name: playwright-visual-qa
description: Runs and writes the Playwright UI checks for beamdash LiveView pages (desktop and mobile, console errors, accessibility snapshot, screenshots). Use for any change under lib/beamdash_web/ or priv/static/.
---

# playwright-visual-qa

## Running

- One-time per machine: `npm --prefix e2e exec -- playwright install chromium`.
- Normally the run is part of `scripts/harness/verify.sh <worktree> <port>`, which runs Playwright only when the diff touches the web UI.
- To run it alone from a worktree: `PORT=4100 npm --prefix e2e exec -- playwright test --config e2e/playwright.config.ts`. The config sets `BEAMDASH_CONFIG_DIR` to `/tmp/beamdash-e2e-<port>`, which holds the settings, saved connections, plugins and event store for that run. The user's real `~/.config/beamdash` is not touched.
- The config starts `mix phx.server` itself. Use a different `PORT` per worktree so runs don't collide.
- Output: list results on stdout, screenshots as attachments in `e2e/playwright-report/` (run `npx playwright show-report e2e/playwright-report`).

## Writing a spec

Put it in `e2e/<feature>.spec.ts`. Each spec must check:

1. **No page errors.** Collect `pageerror` and console `error` messages, as `smoke.spec.ts` does.
2. **Accessibility tree.** Use `expect(page.locator("main")).toMatchAriaSnapshot(...)` or `locator.ariaSnapshot()` to assert the roles and names of the controls the feature adds. Every button and link needs an accessible name.
3. **Keyboard.** Tab to the new control and activate it with Enter or Space.
4. **States.** Cover the empty state, the error state (the `error` assign set by `BeamdashWeb.Connection`), and any busy state (`connecting` disables its controls). Happy path only is not enough.
5. **Both viewports.** The `desktop` and `mobile` projects run every spec. Read both screenshots.
6. **Screenshot attachment.** Attach a full-page screenshot with `testInfo.attach`, as `smoke.spec.ts` does, so the digest can point to it.

## Limits

- No real Erlang node is connected in e2e. Connected-state screens need a fixture, which does not exist yet. Say so in the digest instead of claiming those states were checked.
- Color contrast is not computed automatically. Check it by reading the screenshots against `app.css` values, and say that in the digest.
- `smoke.spec.ts` only checks that the page renders without errors. It does not check content. Do not rely on it for correctness.
