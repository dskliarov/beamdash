#!/usr/bin/env bash
# The gate for one worktree: compile, tests, and the Playwright UI checks when the diff touches the web UI.
# Usage: verify.sh <worktree> [port]. The port must be unique per running worktree.
set -euo pipefail

wt="$(cd "${1:-.}" && pwd)"
port="${2:-4100}"
cd "$wt"

mix format --check-formatted
mix compile --force --warnings-as-errors
mix test

changed="$({ git diff --name-only origin/main; git ls-files --others --exclude-standard; } | sort -u)"
if grep -Eq '^(lib/beamdash_web/|priv/static/)' <<<"$changed"; then
  echo "UI paths changed: running Playwright on port $port"
  PORT="$port" npm --prefix e2e exec -- playwright test --config e2e/playwright.config.ts
else
  echo "No UI paths changed: Playwright skipped"
fi
