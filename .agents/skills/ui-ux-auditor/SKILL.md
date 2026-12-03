---
name: ui-ux-auditor
description: Design rules for beamdash's LiveView UI (custom CSS, button classes, busy and error states, keyboard and responsive behaviour). Use when a change adds or alters any HEEx template or CSS.
---

# ui-ux-auditor

## Stack facts

- Styling is hand-written CSS in `priv/static/assets/app.css`. There is no Tailwind. Do not add a CSS framework or inline `style=` attributes for layout; add a class in `app.css`.
- Existing button classes: `small-btn` (compact), `secondary` (lower emphasis), `danger` (destructive), `conn-action`. Reuse these before inventing one.
- Dialogs use the native `<dialog>` element, as the keyboard shortcuts dialog does (`lib/beamdash_web/layouts.ex`, around line 839: `<dialog id="shortcuts" aria-label="Keyboard shortcuts" phx-update="ignore">`). Give every dialog an `aria-label`, and check that Escape closes it and focus returns to the opener.

## Rules

1. **Controls are real buttons or links.** Never a `<div phx-click>`. Use `type="button"` for actions that are not form submits.
2. **Busy states disable the control.** When an action runs in the background, set `disabled` while the `connecting`-style assign is set, as the saved-connection checkboxes and "Connect selected" do.
3. **Errors are shown in the existing error pattern**: set the `error` assign and clear it on the next successful action. Do not `IO.puts` or silently drop failures.
4. **Empty states say what to do.** A list with nothing in it shows one sentence and the action that fills it.
5. **Every checkbox and icon-only button has an accessible name** (`aria-label` or visible text).
6. **Destructive actions use `danger` and are named by what they affect** ("Disconnect all", not "Clear").
7. **Responsive.** Check the mobile screenshot. Long names (plugin names, node names, file paths) must wrap or truncate, not push other controls off screen.
8. **Contrast.** Text on backgrounds must meet WCAG AA (4.5:1 for normal text). Compute it from the hex values in `app.css`; do not guess from the screenshot.

## Checklist for the PR digest

- Which of rules 1 to 8 the change touches, and how each was checked.
- Screenshot names for desktop and mobile.
- States not covered and why.
