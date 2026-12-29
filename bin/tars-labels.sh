#!/usr/bin/env bash
# tars-labels.sh: create the GitHub labels the runner uses.
#
# Prints what it would create. Add --apply to create them; existing labels keep their name and get this color and text.
# Usage: tars-labels.sh owner/repo [--apply]

set -uo pipefail
GH_BIN="${GH_BIN:-gh}"
REPO="" APPLY=false
for a in "$@"; do
  case "$a" in
    --apply) APPLY=true ;;
    -h|--help) sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    */*) REPO="$a" ;;
    *) echo "unknown argument: $a" >&2; exit 2 ;;
  esac
done
[[ "$REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || { echo "usage: tars-labels.sh owner/repo [--apply]" >&2; exit 2; }

failed=0
while IFS='|' read -r name color text; do
  [ -n "$name" ] || continue
  if [ "$APPLY" != true ]; then printf 'would create  %-20s %s\n' "$name" "$text"; continue; fi
  if "$GH_BIN" label create "$name" -R "$REPO" --color "$color" --description "$text" --force >/dev/null; then echo "ok  $name"
  else echo "failed  $name" >&2; failed=1; fi
done <<'LABELS'
plan:needed|fbca04|You: ask the planner for a plan
plan:proposed|c5def5|Planner: a plan is waiting for your review
plan:needs-input|d93f0b|Planner: it has questions for you
plan:approved|0e8a16|You: build this plan
lane:claude|5319e7|Build with Claude Code
lane:deepseek|5319e7|Build with DeepSeek through OpenCode
lane:mac-agy|5319e7|Build with Antigravity
building|1d76db|Runner: a build is running
verifying|1d76db|Runner: checks and review are running
needs-changes|e99695|Runner: the review found problems
in-review|bfdadc|Runner: a PR is open
ready-to-merge|0e8a16|Runner: checks and review passed, your turn
merged|6f42c1|Runner: merged
needs-owner|b60205|Runner: it stopped and needs you
agent-built|ededed|Runner: an agent wrote this PR
pipeline:hold|000000|You: leave this item alone
owner:interactive|000000|You: a person is working on this by hand
priority|fbca04|You: build this first
stall:snooze|ededed|You: no stall reports while this is on
merge:owner|b60205|You: never auto-merge this
class:prod|b60205|You: production change, a human merges
deploy:approved|b60205|You: allow one deploy command (docs/advanced.md)
allow:denied-model|b60205|You: allow a model that model_deny_regex blocks
LABELS
[ "$APPLY" = true ] || echo "Nothing was created. Re-run with --apply."
exit "$failed"
