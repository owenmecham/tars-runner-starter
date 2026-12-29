#!/usr/bin/env bash
# smoke-test.sh: checks the scripts, the guards and one dry-run cycle against a fake GitHub.
# It needs no login and no network, and writes only to a temp folder. live-mock-test.sh covers live mode.
# Usage: bash test/smoke-test.sh

set -uo pipefail
if [ "${BASH_VERSINFO[0]:-0}" -lt 5 ]; then echo "the tests need bash 5 or newer (macOS: brew install bash)" >&2; exit 1; fi
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
for b in git jq yq python3; do command -v "$b" >/dev/null || { echo "missing: $b" >&2; exit 1; }; done
LIMIT="$(command -v gtimeout || command -v timeout || true)"   # a hang must fail, not wait; optional
T="$(mktemp -d "${TMPDIR:-/tmp}/tars-smoke.XXXXXX")" || exit 1
T="$(cd "$T" && pwd)"   # macOS's TMPDIR ends in a slash
trap 'rm -rf "${T:?}"' EXIT

pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok    $1"; }
bad() { fail=$((fail + 1)); echo "FAIL  $1"; [ -z "${2:-}" ] || printf '%s\n' "$2" | tail -n 25 | sed 's/^/      /'; }
check() { local name="$1" out; shift; if out=$("$@" 2>&1); then ok "$name"; else bad "$name" "$out"; fi; }
has() { grep -qF -- "$2" "$1" 2>/dev/null; }

# ── fixture: a temp HOME and TARS_HOME, so an installed runner is never read or touched ──
HOME_T="$T/home"; TH="$T/tars-home"; WORK="$T/work"
mkdir -p "$HOME_T/.local/bin" "$TH" "$WORK"
for a in claude agy opencode; do cp "$HERE/mockbin/agent" "$HOME_T/.local/bin/$a"; chmod +x "$HOME_T/.local/bin/$a"; done
MOCK_GH="$HERE/mock-gh"; chmod +x "$MOCK_GH" 2>/dev/null
CONF="$T/tars.config.yaml"
yq '.repos = ["your-org/example-web-app"] | .planner.enabled = true | .extra_path = ["'"$HOME_T/.local/bin"'"]' "$ROOT/tars.config.example.yaml" > "$CONF" || exit 1
GH_LOG="$T/gh.log"; AGENT_LOG="$T/agent.log"; : > "$GH_LOG"; : > "$AGENT_LOG"

run() { # [VAR=value ...] script args...: run a script in the fixture with a clean environment
  local -a extra=()
  while [[ "${1:-}" =~ ^[A-Z_]+= ]]; do extra+=("$1"); shift; done
  local script="$1"; shift
  ( cd "$WORK" && env -i PATH="$PATH" HOME="$HOME_T" USER=tester LANG=C TMPDIR="$T" GIT_TERMINAL_PROMPT=0 \
      TARS_HOME="$TH" TARS_CONFIG="$CONF" TARS_ENV_FILE=/dev/null GH_BIN="$MOCK_GH" \
      CLAUDE_BIN="$HOME_T/.local/bin/claude" OPENCODE_BIN="$HOME_T/.local/bin/opencode" SECURITY_BIN=/usr/bin/false \
      MOCK_GH_LOG="$GH_LOG" MOCK_AGENT_LOG="$AGENT_LOG" ${extra[@]+"${extra[@]}"} ${LIMIT:+"$LIMIT" 60} "$BASH" "$ROOT/bin/$script" "$@" ) < /dev/null
}
no_writes() { # $1 name: the fake GitHub saw only known reads, and no agent was started
  if grep -qE '^(WRITE|UNKNOWN) ' "$GH_LOG"; then bad "$1" "$(grep -E '^(WRITE|UNKNOWN) ' "$GH_LOG")"
  elif [ -s "$AGENT_LOG" ]; then bad "$1" "$(cut -c1-200 "$AGENT_LOG")"
  else ok "$1"; fi
}
event() { jq -se --arg e "$2" --arg n "$3" 'any(.[]; .event == $e and .issue == $n)' "$1" >/dev/null 2>&1; }   # $1 log $2 event $3 issue

echo "1. Syntax"
for f in "$ROOT"/bin/*.sh "$ROOT/install.sh"; do check "bash -n ${f#"$ROOT"/}" "$BASH" -n "$f"; done
for f in "$ROOT"/bin/*.py; do check "py_compile ${f#"$ROOT"/}" env PYTHONPYCACHEPREFIX="$T/pyc" python3 -m py_compile "$f"; done
for f in tars.config.example.yaml pipeline.config.example.yml; do check "valid YAML: $f" yq -e 'type == "!!map"' "$ROOT/$f"; done
check "the example config is safe: dry run, no auto-merge, no prod deploy" \
  yq -e '.dry_run == true and .auto_merge == false and .prod_deploy == false' "$ROOT/tars.config.example.yaml"

echo "2. Guard self-test"
out=$(run tars-runner.sh --selftest-guard 2>&1); rc=$?
if [ "$rc" = 0 ] && [[ "$out" == *"guard self-test passed"* ]]; then ok "tars-runner.sh --selftest-guard ($(grep -c '^ok' <<<"$out") cases)"
else bad "tars-runner.sh --selftest-guard (exit $rc)" "$(grep -v '^ok' <<<"$out")"; fi

if run tars-runner.sh --status >/dev/null 2>&1; then ok "tars-runner.sh --status works before the first poll"; else bad "tars-runner.sh --status works before the first poll"; fi

echo "3. Runner: one dry-run cycle"
out=$(run DRY_RUN=1 tars-runner.sh --once 2>&1); rc=$?
RLOG="$TH/logs/runner.log"
if [ "$rc" = 0 ]; then ok "exits 0"; else bad "exits 0 (got $rc)" "$out"; fi
if has "$GH_LOG" "issue list"; then ok "polls the task source"; else bad "polls the task source" "$(cat "$GH_LOG")"; fi
if event "$RLOG" would_build 7; then ok "logs what it would build"; else bad "logs what it would build" "$(cat "$RLOG" 2>/dev/null)"; fi
if event "$RLOG" cycle_done ""; then ok "finishes the cycle"; else bad "finishes the cycle" "$(cat "$RLOG" 2>/dev/null)"; fi
no_writes "writes nothing to GitHub and starts no agent"
if [ -z "$(find "$TH/repos" "$TH/wt" "$TH/runs" -mindepth 1 2>/dev/null | head -1)" ]; then ok "clones nothing"; else bad "clones nothing"; fi

echo "4. Approvals the runner must ignore"
: > "$RLOG"; run DRY_RUN=1 MOCK_APPROVER=somebody-else tars-runner.sh --once >/dev/null 2>&1
if ! event "$RLOG" would_build 7 && event "$RLOG" skip 7; then ok "an approval by someone not on the list"; else bad "an approval by someone not on the list" "$(cat "$RLOG")"; fi
: > "$RLOG"; run DRY_RUN=1 MOCK_PLAN_UPDATED=2026-01-01T12:00:00Z tars-runner.sh --once >/dev/null 2>&1
if ! event "$RLOG" would_build 7 && event "$RLOG" skip 7; then ok "a plan edited after it was approved"; else bad "a plan edited after it was approved" "$(cat "$RLOG")"; fi

echo "5. Live mode needs both keys"
mode_is() { # $1 name $2 expected mode
  local out; out=$(run tars-runner.sh --status 2>&1)
  if [[ "$out" == *"mode: $2 "* ]]; then ok "$1"; else bad "$1" "$out"; fi
}
dry_cycle() { # $1 name, then what goes before and after the script name: "VAR=x" or flags. Both scripts must only read and log
  local name="$1" var="$2" flag="$3"; : > "$GH_LOG"; : > "$AGENT_LOG"; rm -f "$TH/logs/runner.log" "$TH/logs/planner.log"
  run ${var:+"$var"} tars-runner.sh --once ${flag:+"$flag"} >/dev/null 2>&1; run ${var:+"$var"} tars-planner.sh --once ${flag:+"$flag"} >/dev/null 2>&1
  if event "$TH/logs/runner.log" would_build 7 && event "$TH/logs/planner.log" would_plan 8; then no_writes "$name"
  else bad "$name" "$(cat "$TH/logs/runner.log" "$TH/logs/planner.log" 2>&1)"; fi
}
yq -i '.dry_run = false' "$CONF"
mode_is "dry_run: false without ARMED reports dry run" dry_run
dry_cycle "dry_run: false without ARMED: a real cycle only reads" "" ""
touch "$TH/ARMED"
mode_is "both together report live" live
dry_cycle "both keys, but --dry-run: a real cycle only reads" "" --dry-run
dry_cycle "both keys, but DRY_RUN=1: a real cycle only reads" DRY_RUN=1 ""
yq -i '.dry_run = true' "$CONF"
mode_is "ARMED without dry_run: false reports dry run" dry_run
dry_cycle "ARMED without dry_run: false: a real cycle only reads" "" ""
rm -f "$TH/ARMED"

: > "$GH_LOG"; : > "$RLOG"; yq -i '.poll_interval_sec = 1' "$CONF"
run DRY_RUN=1 tars-runner.sh --loop >/dev/null 2>&1 & loop=$!
for ((i = 0; i < 40; i++)); do [ "$(grep -c '"event":"cycle_done"' "$RLOG")" -lt 2 ] || break; sleep 0.5; done
touch "$TH/STOP"; pkill -TERM -P "$loop" 2>/dev/null; kill "$loop" 2>/dev/null; wait "$loop" 2>/dev/null; rm -f "$TH/STOP"
if [ "$(grep -c '"event":"cycle_done"' "$RLOG")" -ge 2 ]; then no_writes "--loop keeps polling, and only reads"; else bad "--loop keeps polling" "$(cat "$RLOG")"; fi

echo "6. Planner: one dry run"
: > "$GH_LOG"; : > "$AGENT_LOG"
out=$(run DRY_RUN=1 tars-planner.sh --once 2>&1); rc=$?
PLOG="$TH/logs/planner.log"
if [ "$rc" = 0 ]; then ok "exits 0"; else bad "exits 0 (got $rc)" "$out"; fi
if event "$PLOG" would_plan 8; then ok "logs what it would plan"; else bad "logs what it would plan" "$(cat "$PLOG" 2>/dev/null)"; fi
no_writes "writes nothing to GitHub and starts no model"

echo "7. Board, stall detector, labels and QA helper"
: > "$GH_LOG"
out=$(run tars-board.sh 2>&1); rc=$?
if [ "$rc" = 0 ] && [[ "$out" == *"example-web-app #7"* ]]; then ok "tars-board.sh lists the work"; else bad "tars-board.sh lists the work (exit $rc)" "$out"; fi
out=$(run tars-stall.sh 2>&1); rc=$?
if [ "$rc" = 0 ] && [[ "$out" == *"example-web-app #7"* ]]; then ok "tars-stall.sh reports old work"; else bad "tars-stall.sh reports old work (exit $rc)" "$out"; fi
out=$(run tars-labels.sh your-org/example-web-app 2>&1); rc=$?
if [ "$rc" = 0 ] && [[ "$out" == *plan:approved* ]]; then ok "tars-labels.sh previews without --apply"; else bad "tars-labels.sh previews (exit $rc)" "$out"; fi
no_writes "none of them write to GitHub"
out=$(printf '12 1A 2B' | python3 "$ROOT/bin/tars-qa.py" reply)
if jq -e '.issue == 12 and (.picks | length) == 2' <<<"$out" >/dev/null; then ok "tars-qa.py reads a reply"; else bad "tars-qa.py reads a reply" "$out"; fi

echo "8. launchd templates"
if python3 - "$ROOT"/launchd/*.example <<'PY'
import plistlib, sys
want = {"com.tars-runner.daemon": 120, "com.tars-runner.planner": 300}
got = {}
for path in sys.argv[1:]:
    p = plistlib.loads(open(path, "rb").read().replace(b"__TARS_HOME__", b"/tmp/t").replace(b"__HOME__", b"/tmp/h"))
    assert "--once" in p["ProgramArguments"], path
    got[p["Label"]] = p["StartInterval"]
assert got == want, got
PY
then ok "both parse, with the right intervals"; else bad "both parse, with the right intervals"; fi

echo "9. Installer (temp HOME; it never loads a LaunchAgent here)"
mkdir -p "$T/ghbin"; printf '#!/bin/sh\nexit 0\n' > "$T/ghbin/gh"; chmod +x "$T/ghbin/gh"
inst() { env -i PATH="$PATH:$T/ghbin" HOME="$T/inst" TMPDIR="$T" "$BASH" "$ROOT/install.sh" --yes "$@" < /dev/null; }
mkdir -p "$T/inst"; I="$T/inst/tars-runner"
out=$(inst --github-login test-owner 2>&1); rc=$?
if [ "$rc" = 0 ] && [ -x "$I/bin/tars-runner.sh" ] && yq -e '.dry_run == true and .owner_github_login == "test-owner"' "$I/tars.config.yaml" >/dev/null 2>&1; then
  ok "installs in dry run with your login"; else bad "installs in dry run with your login (exit $rc)" "$out"; fi
if [ ! -e "$I/ARMED" ]; then ok "never creates ARMED"; else bad "never creates ARMED"; fi
if [ "$(uname -s)" = Darwin ]; then
  if ! grep -rq '__[A-Z_]*__' "$T/inst/Library/LaunchAgents" && grep -rqF "$I/bin/tars-runner.sh" "$T/inst/Library/LaunchAgents"; then ok "fills in the LaunchAgent paths"
  else bad "fills in the LaunchAgent paths" "$(cat "$T"/inst/Library/LaunchAgents/*.plist)"; fi
fi
echo "# mine" >> "$I/tars.config.yaml"; inst >/dev/null 2>&1
if has "$I/tars.config.yaml" "# mine"; then ok "keeps an existing config"; else bad "keeps an existing config"; fi
touch "$I/ARMED"; echo old > "$I/bin/tars-runner.sh"
if ! inst >/dev/null 2>&1 && has "$I/bin/tars-runner.sh" old; then ok "refuses to touch an armed runner"; else bad "refuses to touch an armed runner"; fi
rm -f "$I/ARMED"; yq -i '.dry_run = false' "$I/tars.config.yaml"
if ! inst >/dev/null 2>&1 && has "$I/bin/tars-runner.sh" old; then ok "refuses to touch a live config"; else bad "refuses to touch a live config"; fi

echo
echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
