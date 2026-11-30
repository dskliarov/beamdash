#!/usr/bin/env bash
# Creates an isolated worktree for one GitHub issue: ../wt-<n> on feat/issue-<n>, from origin/main.
set -euo pipefail

issue="${1:?usage: new-worktree.sh <issue-number>}"
[[ "$issue" =~ ^[0-9]+$ ]] || { echo "issue must be a number, got: $issue" >&2; exit 2; }

root="$(git rev-parse --show-toplevel)"
wt="$(cd "$root/.." && pwd)/wt-$issue"
branch="feat/issue-$issue"

if [[ -e "$wt" ]]; then
  echo "$wt already exists; remove it or pick another issue" >&2
  exit 1
fi

git -C "$root" fetch -q origin main
git -C "$root" worktree add -b "$branch" "$wt" origin/main

(cd "$wt" && mix deps.get >/dev/null)
if [[ -f "$wt/e2e/package-lock.json" ]]; then
  (cd "$wt/e2e" && npm ci --silent)
fi

mkdir -p "$wt/.harness"
echo "$wt"
