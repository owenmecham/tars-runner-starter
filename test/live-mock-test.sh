#!/usr/bin/env bash
# live-mock-test.sh: runs the runner ARMED, end to end, against a fake GitHub, scripted agents and a local bare git repo.
# No login and no network. It proves what dry run can't: a build becomes a PR, and the PR still waits for a human.
# Usage: bash test/live-mock-test.sh

set -uo pipefail
if [ "${BASH_VERSINFO[0]:-0}" -lt 5 ]; then echo "the tests need bash 5 or newer (macOS: brew install bash)" >&2; exit 1; fi
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
for b in git jq yq python3 gitleaks; do command -v "$b" >/dev/null || { echo "missing: $b" >&2; exit 1; }; done
LIMIT="$(command -v gtimeout || command -v timeout)" || { echo "missing: GNU timeout (coreutils)" >&2; exit 1; }
T="$(mktemp -d "${TMPDIR:-/tmp}/tars-live.XXXXXX")" || exit 1
trap 'rm -rf "${T:?}"' EXIT
R=your-org/example-web-app

ok() { echo "ok    $1"; }
bad() { echo "FAIL  $1"; [ -z "${2:-}" ] || printf '%s\n' "$2" | tail -n 30 | cut -c1-300 | sed 's/^/      /'; }
is() { local name="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$name"; else bad "$name" "$(grep -E '^(UNKNOWN|MERGE)' "$H/gh.log" 2>/dev/null; cat "$H/th/logs/"*.log "$H/th/logs/jobs.out" 2>/dev/null | jq -Rr '(fromjson? | .event + ": " + .msg) // .' 2>/dev/null)"; fi; }
state() { jq -e "$1" "$H/gh-state.json"; }
no() { ! "$@"; }

fixture() { # $1 name $2 risk list: a HOME with a remote repo, a config, agents and two issues
  H="$T/$1"; mkdir -p "$H/bin" "$H/th" "$H/seed/docs/learnings"; echo "$1" > "$H/scenario"; touch "$H/th/ARMED" "$H/agent.log"
  for a in claude agy; do cp "$HERE/mockbin/live-agent" "$H/bin/$a"; done; chmod +x "$H/bin/"*
  printf '[user]\n\tname = Test\n\temail = you@example.com\n[init]\n\tdefaultBranch = main\n[url "file://%s/remote.git"]\n\tinsteadOf = https://github.com/%s.git\n' "$H" "$R" > "$H/.gitconfig"
  yq '.commands = {"install":"","test":"grep -q Synced src/footer.txt","typecheck":"","build":""} | .change_classes = {}' "$ROOT/pipeline.config.example.yml" > "$H/seed/pipeline.config.yml"
  echo "Use the shared footer helper." > "$H/seed/docs/learnings/note.md"
  ( export HOME="$H"; cd "$H/seed" && git init -q && git add -A && git commit -qm init && git clone -q --bare . "$H/remote.git" ) || exit 1
  yq '.dry_run = false | .owner_github_login = "test-owner" | .allowed_approvers = ["test-owner"] | .repos = ["'"$R"'"] | .extra_path = ["'"$H/bin"'"] | .planner.enabled = true | .lanes.deepseek.enabled = false
      | .merge_gate = {"no_ci_wait_s": 0, "ci_wait_min": 0} | .evidence.enabled = false | .memory.provider = "markdown"' "$ROOT/tars.config.example.yaml" > "$H/config.yaml"
  jq -n --arg risk "$2" '{prs:{}, issues:{
    "7":{title:"Show the last sync time", body:"In the footer.", created:"2026-01-01T09:00:00Z", labels:["plan:approved","lane:claude"],
      events:[{event:"labeled",label:{name:"plan:approved"},actor:{login:"test-owner"},created_at:"2026-01-01T11:00:00Z"}],
      comments:[{id:1,user:{login:"test-owner"},created_at:"2026-01-01T10:00:00Z",updated_at:"2026-01-01T10:00:00Z",
        body:("<!-- tars-plan v1 -->\nShow the sync time.\n\n```yaml\nbuilder: {model: claude-opus-5-6}\nsize: small\nrisk: [" + $risk + "]\ntouches: [src/footer.txt]\nunits: [{id: U1, title: Footer, ac: [it shows], evidence: []}]\n```")}]},
    "8":{title:"Add a dark theme", body:"Follow the system.", created:"2026-01-01T09:00:00Z", labels:["plan:needed"],
      events:[{event:"labeled",label:{name:"plan:needed"},actor:{login:"test-owner"},created_at:"2026-01-01T11:00:00Z"}], comments:[]}}}' > "$H/gh-state.json"
}
run() { # script args...: the runner's real environment, with GITHUB_TOKEN set to prove builders never see it
  ( cd "$H" && env -i PATH="$PATH" HOME="$H" USER=tester LANG=C TMPDIR="$H" GIT_TERMINAL_PROMPT=0 GITHUB_TOKEN=test-token \
      TARS_HOME="$H/th" TARS_CONFIG="$H/config.yaml" TARS_ENV_FILE=/dev/null OPTIONAL_MEMORY_MCP_URL=http://127.0.0.1:9/mcp OPTIONAL_MEMORY_MCP_TOKEN=memory-secret GH_BIN="$HERE/live-mock-gh" CLAUDE_BIN="$H/bin/claude" \
      SECURITY_BIN=/usr/bin/false "$LIMIT" 60 "$BASH" "$ROOT/bin/$1" "${@:2}" ) < /dev/null > "$H/out.txt" 2>&1
}
build() { # one live poll, then wait for the background job it started
  run tars-runner.sh --once; local i
  for ((i = 0; i < 20; i++)); do grep -q '"event":"stage"' "$H/th/logs/runner.log" && break; sleep 0.5; done   # the job starts in the background
  grep -q '"event":"stage"' "$H/th/logs/runner.log" || return 1
  for ((i = 0; i < 90; i++)); do grep -q '"stage":"job_exit"' "$H/th/logs/runner.log" 2>/dev/null && return 0; sleep 0.5; done; return 1
}
branches() { git --git-dir "$H/remote.git" for-each-ref --format='%(refname:short)' refs/heads; }

good_build() {
  fixture good ""
  is "good build: the job finishes" build
  is "good build: opens a PR marked ready-to-merge" state '.prs["100"].labels | index("ready-to-merge")'
  is "good build: the branch is pushed" grep -q '^tars/claude/7-' <(branches)
  is "good build: Gemini reviewed Claude's work" grep -q 'agy --model gemini-4-neon-high' "$H/agent.log"
  is "good build: the runner never tries to merge" no grep -q '^MERGE' "$H/gh.log"
  is "good build: main is unchanged" [ "$(git --git-dir "$H/remote.git" rev-list --count main)" = 1 ]
  is "good build: the builder's git push was refused" grep -q 'push exit 126' "$H/builder-push.txt"
  is "good build: the builder's gh was refused" grep -q 'gh exit 126' "$H/builder-gh.txt"
  is "good build: the builder never sees GITHUB_TOKEN" no grep -q test-token "$H/builder-env.txt"
  is "good build: markdown memory reaches the builder" grep -q 'Use the shared footer helper' "$H/builder-prompt.txt"
  is "good build: every GitHub call was expected" no grep -q '^UNKNOWN' "$H/gh.log"
}
denied_build() {
  fixture denied ""
  is "denied file: the job finishes" build
  is "denied file: nothing is pushed" [ "$(branches)" = main ]
  is "denied file: no PR" state '.prs == {}'
  is "denied file: the issue is labelled needs-owner" state '.issues["7"].labels | index("needs-owner")'
  is "denied file: the comment names the file" state '[.issues["7"].comments[].body] | any(contains(".github/workflows/new.yml"))'
}
risky_build() {
  fixture risky auth
  is "risky plan: the job finishes" build
  is "risky plan: a second, adversarial review ran" grep -q 'claude --model claude-fable-5-2' "$H/agent.log"
  is "risky plan: still waits for a human" state '.prs["100"].labels | index("ready-to-merge")'
  is "risky plan: the runner never tries to merge" no grep -q '^MERGE' "$H/gh.log"
}
auto_merge() {   # the opposite setting, so "never tries to merge" above can't pass by accident
  fixture auto ""
  yq -i '.auto_merge = true | .merge_policy = {"'"$R"'": {"auto": "staging_first"}}' "$H/config.yaml"
  is "auto_merge on: the job finishes" build
  is "auto_merge on: it tries to merge, pinned to the reviewed commit" grep -qE '^MERGE pr merge 100 .*--match-head-commit [0-9a-f]{40}' "$H/gh.log"
}
placeholder_owner() {
  fixture placeholder ""
  yq -i '.owner_github_login = "your-github-username"' "$H/config.yaml"; run tars-runner.sh --once
  is "example login: live mode refuses to start" grep -q 'refusing to run live' "$H/th/logs/runner.log"
  is "example login: nothing is claimed" state '.issues["7"].labels | index("plan:approved")'
}
live_planner() {
  fixture planner ""
  yq -i '.memory = {"provider": "mcp", "mcp": {"name": "notes", "allowed_tools": ["search_notes"]}}' "$H/config.yaml"
  is "planner: exits 0" run tars-planner.sh --once
  is "planner: posts the plan" state '.issues["8"].comments | any(.body | contains("<!-- tars-plan v1 -->"))'
  is "planner: asks for approval with plan:proposed" state '.issues["8"].labels | index("plan:proposed")'
  is "planner: never approves its own plan" state '.issues["8"].labels | index("plan:approved") | not'
  is "planner: MCP memory is offered, with only the listed tool" jq -e '.permissions.allow | index("mcp__notes__search_notes")' "$H/planner-settings.json"
  is "planner: the MCP config reached it" jq -e '.mcpServers.notes.url' "$H/planner-mcp.json"
  is "planner: the memory token is not left on disk" no grep -rq memory-secret "$H/th"
  is "planner: every GitHub call was expected" no grep -q '^UNKNOWN' "$H/gh.log"
}

parts="good_build denied_build risky_build auto_merge placeholder_owner live_planner"
for p in $parts; do ( "$p" ) > "$T/$p.out" 2>&1 & done; wait
for p in $parts; do cat "$T/$p.out"; done > "$T/all.out"; cat "$T/all.out"
passed=$(grep -c '^ok' "$T/all.out"); failed=$(grep -c '^FAIL' "$T/all.out")
echo; echo "$passed passed, $failed failed"
[ "$failed" = 0 ] && [ "$passed" = 32 ]   # 32: a part that dies early must not look like a pass
