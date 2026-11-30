---
name: pr-digest-writer
description: Writes the PR body for a harness-produced change as a short, scannable digest a reviewer can read in two minutes. Use from ticket-run after the gates pass.
---

# pr-digest-writer

Write `.harness/DIGEST.md` with these sections, in this order. Keep each section short. No section is optional; write "None" when it does not apply.

```markdown
Closes #<issue>

## What changed
- Three to five bullets, user-visible first.

## Why
- One or two sentences from the issue.

## UX impact
- Pages and controls touched.
- Screenshots: names of the desktop and mobile attachments in playwright-report.
- States covered: empty, error, busy. States not covered, and why.

## Data and persistence
- Changes to Store, Settings, LastConnection, or plugins.json. Write "No persistence changes" if none.

## Verification
- verify.sh: passed or failed, with the test count.
- Playwright: spec names and pass or fail for each project.
- Advisor and reviewer findings: fixed, and any left open with the reason.

## Risks for human review
- Behaviour a reviewer should check by hand, and anything that changes existing installs.
```

Rules:
- Use the real numbers from this run. Do not estimate test counts or invent screenshot names.
- If a gate was skipped or failed, say so in Verification. Never imply it passed.
- Keep the whole digest under about 60 lines.
