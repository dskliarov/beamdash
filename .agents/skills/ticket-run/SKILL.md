---
name: ticket-run
description: Takes one GitHub issue from plan to a draft PR in its own worktree, with compile, test, UI and review gates. Use when the user runs /ticket-run <issue-number>.
---

# ticket-run

Input: a GitHub issue number (`/ticket-run 42`). Never work in the main checkout. Every edit happens in the worktree this skill creates.

Prerequisite: the harness (`scripts/harness/`, `e2e/`, this skill) must already be on `origin/main`. A worktree is cut from `origin/main`, so an unlanded harness does not exist there. If it is not landed, stop and tell the user.

## Steps

1. **Read the ticket.** `gh issue view <n> --json title,body,labels,comments`. If the acceptance criteria are unclear, stop and ask the user one question.
2. **Create the worktree.** Run `scripts/harness/new-worktree.sh <n>` from the main checkout. It prints an absolute path, `<abs>/wt-<n>`. Use that absolute path in every later command. Shell working directories do not persist between calls.
3. **Plan.** Write `<abs>/.harness/PLAN.md`: files to change, LiveView assigns and events, persistence changes (Settings, Store, LastConnection), and edge cases including empty, error and busy states. Call the `advisor` agent on the plan and act on its verdict before coding.
4. **Implement.** Follow the `elixir-liveview` and `ui-ux-auditor` skills. Add a test for every new branch.
5. **Gates.** Run `scripts/harness/verify.sh <abs>/wt-<n> <port>`, where `<port>` is `4100 + n % 800`. It runs format, compile with warnings as errors, the tests, and Playwright whenever the diff touches `lib/beamdash_web/` or `priv/static/`. Playwright skipping is decided by the script, not by you. Repeat until it exits 0. If the same error appears twice, call `advisor`. Stop after 5 failed attempts and report what is still failing.
6. **UI checks.** When verify.sh ran Playwright, add or extend a spec in `e2e/` following the `playwright-visual-qa` skill, then rerun step 5. Read the desktop and mobile screenshots yourself before the digest.
7. **Review.** Write the diff to `<abs>/.harness/DIFF.patch` with `git -C <abs>/wt-<n> add -N . && git -C <abs>/wt-<n> diff origin/main > <abs>/.harness/DIFF.patch`. The `add -N` only marks untracked files for the diff. It does not commit. Spawn the `pr-reviewer` agent and give it the path to that patch file. Fix every CONFIRMED finding, then rerun steps 5 and 6. Report PLAUSIBLE findings in the digest, do not silently drop them.
8. **Stop for confirmation.** Show the user the branch name, the gate results and the review summary, and ask whether to commit, push and open a draft PR. Do not commit, push or open a PR until the user says yes.
9. **Publish, only after yes.** Commit on `feat/issue-<n>` with a message that says why. Push the branch. Write the PR body with the `pr-digest-writer` skill to `<abs>/.harness/DIGEST.md`, then run `gh pr create --draft --title "<title>" --body-file <abs>/.harness/DIGEST.md`. The body must contain `Closes #<n>`.

## Limits

- PRs are drafts only. Never mark a PR ready, merge it, force-push, or delete a branch.
- Never touch the main checkout's uncommitted files.
- Report at the end: the PR URL, each gate's result, and any reviewer finding that was not fixed.
