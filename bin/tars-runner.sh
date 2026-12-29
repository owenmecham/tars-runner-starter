#!/usr/bin/env bash
# tars-runner.sh: check in for approved work, build it, have a different model family review it, open a PR.
#
# One cycle (--once, what launchd or cron runs):
#   1. find open issues labelled `plan:approved` plus exactly one `lane:*` label in the configured repos;
#   2. check who applied the approval and that the plan comment was not edited afterwards;
#   3. build the plan in a throwaway git worktree with the lane's agent CLI;
#   4. run the repo's checks and a secret scan, then have a different model family review the diff;
#   5. push a branch, open a PR, and hand it to a human to merge.
#
# DRY RUN is the default. In dry run the runner only READS GitHub and logs what it WOULD build: it never
# claims issues, changes labels, comments, runs builders or pushes.
# Live mode needs BOTH `dry_run: false` in the config AND a file named ARMED in TARS_HOME.
# DRY_RUN=1 in the environment, or --dry-run, always forces dry run.
#
# Usage: tars-runner.sh [--once (default) | --loop | --status | --selftest-guard] [--dry-run]
#                       [--only owner/repo#N] [--force-lane deepseek|mac-agy]   (--force-lane needs --only)
#        tars-runner.sh --hard-stops owner/repo#PR            scan a PR for changes that always need a human
#        tars-runner.sh --prod-deploy-dry-run owner/repo      prove a prod deploy block (docs/advanced.md)
#        tars-runner.sh --prod-deploy-ack owner/repo [sha]    record a production deploy you did yourself
#
# Config: $TARS_CONFIG, else ./tars.config.yaml, else ./runner.yml, else the same two names in $TARS_HOME.
# Files in TARS_HOME: ARMED (second key for live mode), PAUSE (stop polling), STOP (stop and kill running jobs).
#
# Guardrails:
#   - merging is off unless `auto_merge: true`; production deploys are off unless `prod_deploy: true`;
#   - builders get PATH shims that refuse gh, wrangler, fly, `git push`, `npm run deploy` and friends, plus
#     per-lane command and file allowlists. These are guardrails, not a sandbox: see "Safety" in README.md;
#   - the reviewer is always a different model family from the builder.

# shellcheck disable=SC2034,SC2046,SC2088  # globals read by the scripts that source this one; "~/" is matched as text
if [ "${BASH_VERSINFO[0]:-0}" -lt 5 ]; then
  echo "tars-runner needs bash 5 or newer (this is ${BASH_VERSION:-not bash}). macOS: brew install bash" >&2; exit 1
fi
set -uo pipefail

VERSION="1.0.0"
USER="${USER:-$(id -un)}"   # cron may not set it
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# ── settings: .env file, TARS_HOME, config path ──────────────────────────────
# .env is parsed, never sourced: only these names are read, and the environment wins over the file.
# Only GITHUB_TOKEN is exported (gh and git need it). Model keys stay unexported, so check commands, git hooks
# and builders don't inherit them; each key is handed only to the agent CLI that needs it.
load_env_file() { # $1 path
  local line k v
  [ -f "$1" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Z_]+)=(.*)$ ]] || continue
    k="${BASH_REMATCH[2]}"; v="${BASH_REMATCH[3]%$'\r'}"
    case "$k" in
      TARS_HOME|TARS_CONFIG|ANTHROPIC_API_KEY|DEEPSEEK_API_KEY|GITHUB_TOKEN|OPTIONAL_MEMORY_MCP_URL|OPTIONAL_MEMORY_MCP_TOKEN|TARS_NOTIFY_WEBHOOK_URL) ;;
      *) continue ;;
    esac
    case "$v" in
      \"*\") v="${v#\"}"; v="${v%\"}" ;;
      \'*\') v="${v#\'}"; v="${v%\'}" ;;
      *) v="${v%%[[:space:]]#*}"; v="${v%"${v##*[![:space:]]}"}" ;;
    esac
    case "$v" in "~/"*) v="$HOME/${v#\~/}" ;; "\$HOME/"*) v="$HOME/${v#\$HOME/}" ;; esac
    if [ -n "$v" ] && [ -z "${!k:-}" ]; then printf -v "$k" '%s' "$v"; fi
  done < "$1"
}
load_env_file "${TARS_ENV_FILE:-$APP_ROOT/.env}"
BASE="${TARS_HOME:-$HOME/tars-runner}"
case "$BASE" in /*) ;; *) BASE="$PWD/$BASE" ;; esac
while [[ "$BASE" == ?*/ ]]; do BASE="${BASE%/}"; done
[ "$BASE" = "$APP_ROOT" ] || load_env_file "$BASE/.env"
[ -z "${GITHUB_TOKEN:-}" ] || export GITHUB_TOKEN

resolve_config() { # prints an absolute path, or nothing
  local c
  if [ -n "${TARS_CONFIG:-}" ]; then
    case "$TARS_CONFIG" in /*) printf '%s' "$TARS_CONFIG" ;; *) printf '%s' "$PWD/$TARS_CONFIG" ;; esac; return 0
  fi
  for c in "$PWD/tars.config.yaml" "$PWD/runner.yml" "$BASE/tars.config.yaml" "$BASE/runner.yml"; do
    if [ -f "$c" ]; then printf '%s' "$c"; return 0; fi
  done
}
CFG="$(resolve_config)"
PROMPTS_DIR="${TARS_PROMPTS_DIR:-$APP_ROOT/prompts}"
LOG="$BASE/logs/runner.log"
GH_BIN="${GH_BIN:-$(command -v gh 2>/dev/null || echo gh)}"
SECURITY_BIN="${SECURITY_BIN:-security}"   # macOS Keychain CLI; unused on Linux
CLAUDE_BIN="${CLAUDE_BIN:-claude}"         # resolved on AGENT_PATH
OPENCODE_BIN="${OPENCODE_BIN:-opencode}"
TIMEOUT_BIN="${TIMEOUT_BIN:-$(command -v gtimeout 2>/dev/null || command -v timeout 2>/dev/null || echo timeout)}"   # GNU coreutils
RUNNER_PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"   # runner-owned processes (preview server): no shims
AGENT_PATH="$BASE/shims:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$HOME/.local/bin:$HOME/.opencode/bin"
# Work-state labels: an issue may carry only one. plan:needed and plan:proposed are not listed, because a human
# who approves a plan usually just adds plan:approved next to them; the runner removes them when it claims.
STATE_LABELS="plan:approved building verifying needs-changes ready-to-merge merged"
PRE_LABELS="plan:needed plan:proposed plan:needs-input"

# Claude builder permissions (lane:claude).
# Passed per run as a --settings file together with --restricted (ignores your user and project settings,
# removes all tools not named in --tools), --strict-mcp-config (no MCP servers, so a builder can't reach
# whatever your own Claude has connected) and --permission-mode dontAsk (anything not allowed is denied,
# never prompted). Config can add write paths per repo (lanes.claude.repo_write_paths) but no commands.
CLAUDE_TOOLS="Read,Edit,Write,Glob,Grep,Bash"
CLAUDE_BASH_OK=(
  "git status" "git diff" "git add" "git commit" "git log" "git show" "git switch" "git checkout"
  "git restore" "git branch --show-current"
  "npm ci" "npm test" "npm run test" "npm run build" "npm run lint" "npm run dev" "npm install" "npm i"
  "npx vitest run" "npx vitest list" "npx playwright test" "npx playwright install"
  "flutter pub get" "flutter analyze" "flutter test" "flutter build ios --simulator --no-codesign"
  "dart format" "dart analyze"
  "supabase db reset" "supabase db diff" "supabase db lint" "supabase test db" "supabase gen types"
  # pnpm monorepos. Named forms only: trailing args are fine (rules match "<form> *"), but no
  # generic `pnpm exec`, `pnpm --filter`/`-F` or `pnpm run` prefix, which would run arbitrary binaries/scripts.
  "pnpm install" "pnpm i" "pnpm add"
  # Upgrade/remove, workspace-targeted add/update/remove, yarn, Playwright installs. Named forms only (no generic
  # `pnpm --filter * exec`, `yarn run`, `pnpm dlx`); publish, global installs and deploy scripts stay denied below.
  "npm update" "npm up" "npm uninstall" "npm remove" "npm rm" "npm dedupe" "npm run typecheck" "npm run check" "npm run test:unit"
  "npm run test:e2e" "npm run e2e" "npm run build:test" "npm run lint:fix" "npm run format"
  "pnpm update" "pnpm up" "pnpm remove" "pnpm rm" "pnpm uninstall" "pnpm dedupe" "pnpm install --no-frozen-lockfile"
  "pnpm --filter * add" "pnpm --filter * remove" "pnpm --filter * update" "pnpm --filter * install" "pnpm --filter * test"
  "pnpm --filter * build" "pnpm --filter * typecheck" "pnpm --filter * lint" "pnpm -F * add" "pnpm -F * remove" "pnpm -F * update"
  "pnpm --dir * add" "pnpm --dir * remove" "pnpm --dir * update" "pnpm --dir * install" "pnpm --dir * test" "pnpm --dir * build"
  "pnpm --dir * typecheck" "pnpm --dir * lint" "pnpm -C * add" "pnpm -C * remove" "pnpm -C * update" "pnpm -C * install"
  "pnpm run typecheck" "pnpm run build" "pnpm test:e2e"
  "yarn install" "yarn add" "yarn remove" "yarn upgrade" "yarn up" "yarn dedupe" "yarn workspace * add" "yarn workspace * remove"
  "yarn test" "yarn build" "yarn lint" "yarn typecheck" "yarn playwright test" "yarn playwright install chromium"
  "yarn vitest run" "yarn tsc --noEmit"
  # Playwright named forms. Never a generic `pnpm exec`.
  "pnpm exec playwright test" "pnpm exec playwright install chromium" "npx playwright install chromium"
  "pnpm e2e"
  "pnpm test" "pnpm -w test" "pnpm run test" "pnpm test:unit"
  "pnpm -r test" "pnpm -r build" "pnpm -r typecheck" "pnpm build" "pnpm typecheck"
  "pnpm lint" "pnpm lint:fix" "pnpm format" "pnpm biome check" "pnpm biome format" "pnpm exec biome check" "pnpm exec biome format"
  "pnpm vitest run" "pnpm vitest list" "pnpm exec vitest run" "pnpm exec vitest list" "pnpm exec tsc --noEmit" "pnpm tsc --noEmit"
  "pnpm turbo run test" "pnpm turbo run test:unit" "pnpm turbo run test:integration" "pnpm turbo run typecheck"
  "pnpm turbo run build" "pnpm turbo run lint"
)
# Env-prefixed forms the plans use (Claude Code does not strip VAR=x prefixes before matching), e.g.
# `EVIDENCE_BASE_URL=http://127.0.0.1:8787 EVIDENCE_PHASE=before npx playwright test`.
CLAUDE_ENV_PREFIXES=("EVIDENCE_*" "PLAYWRIGHT_*" "CI=*" "UPDATE_EVIDENCE=*")
CLAUDE_ENV_CMDS=("npx playwright test" "pnpm exec playwright test" "npm test" "npm run test" "npm run build" "npx vitest run")
CLAUDE_WRITE_OK=(
  "src/**" "lib/**" "scripts/**" "test/**" "tests/**" "integration_test/**" "e2e/**" "public/**" "docs/**"
  "supabase/migrations/**" ".pipeline/**" "AGENTS.md" "package.json" "pubspec.yaml"
  # test/build tooling config a builder writes when it adds Playwright, vitest, vite or tsc
  "playwright.config.*" "vitest.config.*" "vite.config.*" "tsconfig*.json" "apps/*/playwright.config.*" "apps/*/vitest.config.*"
  "apps/*/vite.config.*" "apps/*/tsconfig*.json" "packages/*/playwright.config.*" "packages/*/vitest.config.*"
  "packages/*/vite.config.*" "packages/*/tsconfig*.json" "packages/*/*/package.json" "packages/*/*/playwright.config.*"
  "packages/*/*/vitest.config.*" "packages/*/*/vite.config.*" "packages/*/*/tsconfig*.json" "packages/*/*/e2e/**"
  "packages/*/*/src/**" "packages/*/*/test/**" "packages/*/*/tests/**"
  # monorepo workspaces: app/package source and tests, DB migrations, workspace package.json files
  "apps/*/src/**" "apps/*/test/**" "apps/*/tests/**" "apps/*/e2e/**" "apps/*/package.json"
  "packages/*/src/**" "packages/*/test/**" "packages/*/tests/**" "packages/*/package.json"
  "packages/db/migrations/**"
)
CLAUDE_BASH_DENY=(
  "git push" "git remote" "gh" "curl" "wget" "ssh" "scp" "rm -rf" "npm run deploy" "npm publish"
  "npm install -g" "npm i -g" "wrangler" "npx wrangler" "fly" "flyctl" "supabase db push" "vercel" "netlify"
  "pnpm publish" "pnpm deploy" "pnpm dlx" "pnpx" "pnpm add -g" "pnpm add --global" "pnpm exec wrangler" "pnpm wrangler"
  "pnpm run deploy"
  # Workspace add/update are allowed above, so only the risky `--filter`/`-F` subcommands are denied here.
  "pnpm --filter * exec wrangler" "pnpm --filter * publish" "pnpm --filter * deploy" "pnpm --filter * run deploy"
  "pnpm -F * publish" "pnpm -F * deploy" "pnpm -F * run deploy" "pnpm --filter * dlx" "pnpm -F * dlx"
  "yarn publish" "yarn npm publish" "yarn dlx" "yarn global" "yarn deploy" "yarn run deploy" "yarn workspace * publish"
  "npm install --global" "npm i --global" "npm add -g" "yarn add -g" "yarn add --global"
)

DRY=true          # effective dry-run flag for this invocation (decided in decide_mode)
MODE=dry_run
_MERGE=0          # set to 1 only around the merge gate's `gh pr merge`
_STAGING=0        # set to 1 only around the staging follower's `gh workflow run`
_REQUEUE=0        # set to 1 only when putting back an approval a human already gave
REPO="" ISSUE="" RUN_ID=""
DS_KEY_PRESENT=false
FORCE_LANE="" ONLY=""

# ── helpers ───────────────────────────────────────────────────────────────────
cfg() { yq -r "$1" "$CFG" 2>/dev/null; }
cfgd() { local v; v=$(cfg "$1"); if [ -z "$v" ] || [ "$v" = null ]; then printf '%s' "$2"; else printf '%s' "$v"; fi; }

package_policy_enabled() { [ "$(cfgd .package_policy.enabled true)" != false ]; }   # config package_policy.enabled (default true)
auto_merge_on() { [ "$(cfg .auto_merge)" = true ]; }     # master switch: only the literal `true` turns merging on
prod_deploy_on() { [ "$(cfg .prod_deploy)" = true ]; }   # master switch for every production deploy path
owner_login() { cfgd .owner_github_login ""; }           # empty means unset: preflight refuses to go live
runner_login() { cfgd .runner_github_login "$(owner_login)"; }   # the login gh runs as (posts plans, opens PRs)
mtime_of() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || echo 0; }   # GNU, then BSD/macOS

# extra_path: folders that hold node, flutter or an agent CLI when they aren't in the standard places
while IFS= read -r _p; do
  case "$_p" in "~/"*) _p="$HOME/${_p#\~/}" ;; esac
  case "$_p" in /*) AGENT_PATH="$BASE/shims:$_p:${AGENT_PATH#"$BASE/shims:"}"; RUNNER_PATH="$_p:$RUNNER_PATH" ;; esac
done < <([ -n "$CFG" ] && cfg '.extra_path // [] | .[]')

log() { # lvl event msg [extra-json-object]
  local extra="${4:-}" line
  [ -n "$extra" ] || extra='{}'
  line=$(jq -cn --arg lvl "$1" --arg ev "$2" --arg msg "${3:-}" --arg repo "$REPO" --arg n "$ISSUE" \
           --arg run "$RUN_ID" --arg mode "$MODE" --arg lt "$(date '+%FT%T%z')" --argjson x "$extra" \
           '{ts:(now|todate),local:$lt,lvl:$lvl,mode:$mode,event:$ev,repo:$repo,issue:$n,run:$run,msg:$msg}+$x' 2>/dev/null) \
    || line="{\"lvl\":\"$1\",\"event\":\"$2\",\"msg\":\"log encode failed\"}"
  printf '%s\n' "$line" >> "$LOG"
  if [ -t 1 ]; then printf '%s\n' "$line"; fi
}

log_every() { # key seconds lvl event msg: log at most once per <seconds> per key (keeps 2-min cycles quiet)
  local f last
  f="$BASE/state/cache/logonce.$(printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_')"
  last=$(cat "$f" 2>/dev/null || echo 0)
  [ $(( $(date +%s) - last )) -ge "$2" ] || return 0
  date +%s > "$f"; log "$3" "$4" "$5"
}

redact() { sed -E 's/(ghp_|github_pat_|gho_|sk-|sk_live_|rk_live_|sk_test_|sbp_|AKIA|ya29\.)[A-Za-z0-9_.-]+/\1[REDACTED]/g; s/1\/\/0[A-Za-z0-9_-]{20,}/[GOOGLE-REFRESH-REDACTED]/g; s/eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+/[JWT-REDACTED]/g'; }

has_label() { jq -e --arg l "$2" 'index($l) != null' <<<"$1" >/dev/null 2>&1; }   # $1 labels json array

# ── gh guard: every gh call in this script goes through here ─────────────────
gh_is_mutating() { # rc 0 unless the call is on the read-only list, so an unknown subcommand counts as a write
  case "${1:-} ${2:-}" in
    "repo view"|"repo list"|"issue list"|"issue view"|"pr list"|"pr view"|"pr diff"|"pr checks"|"variable get"|"variable list"|"label list"|"auth status"|"project view"|"project field-list") return 1 ;;
  esac
  [ "${1:-}" = api ] || return 0
  local prev="" a
  for a in "$@"; do
    case "$a" in
      -XGET|--method=GET) ;;
      -f*|-F*|--field|--field=*|--raw-field|--raw-field=*|--input|--input=*|-X?*|--method=*) return 0 ;;
    esac
    if [ "$prev" = -X ] || [ "$prev" = --method ]; then [ "$a" = GET ] || return 0; fi
    prev="$a"
  done
  return 1
}

gh() {
  case "${1:-} ${2:-}" in
    "pr merge")   # only merge_gate (live, _MERGE=1), only with auto_merge: true, and only pinned to the verified head
      if ! auto_merge_on; then log error guardrail "refused gh pr merge: auto_merge is not true, so a human merges"; return 97; fi
      if [ "$_MERGE" != 1 ] || [ "$DRY" != false ] || ! printf '%s\n' "$@" | grep -qx -- '--match-head-commit'; then
        log error guardrail "refused gh pr merge outside the merge gate (live mode, --match-head-commit required)"; return 97
      fi ;;
    "workflow run")   # only the staging follower dispatches workflows, and only a staging_deploy workflow
      if [ "$_STAGING" != 1 ] || [ "$DRY" != false ]; then
        log error guardrail "refused gh workflow run outside the staging follower (live mode only)"; return 96
      fi ;;
    "issue edit"|"pr edit")   # approvals come from humans
      local a prev=""
      for a in "$@"; do
        case "$a" in --add-label=*) prev=--add-label; a="${a#--add-label=}" ;; esac
        if [ "$prev" = --add-label ] && [ "$_REQUEUE" != 1 ] && [[ ",$a," == *",plan:approved,"* || ",$a," == *",deploy:approved,"* ]]; then
          log error guardrail "refused to add an approval label: only a human approves"; return 95
        fi
        prev="$a"
      done ;;
  esac
  if [ "$DRY" != false ] && gh_is_mutating "$@"; then
    log error guardrail "refused mutating gh call in dry run: gh ${1:-} ${2:-}"; return 98
  fi
  command "$GH_BIN" "$@"
}

denied_model() { # $1 model slug or text. Only config model_deny_regex (unset: nothing is denied).
  local re; re=$(cfgd .model_deny_regex ""); re="${re#\(\?i\)}"
  [ -n "$re" ] || return 1
  printf '%s' "$1" | grep -qiE -- "$re"
}

# Resolve a model name from a plan or the config to an id listed in lanes.claude.allowed_models. Accepts the id,
# a spoken form ("Opus 5.6") or a bare family name ("opus": the first allowed model of that family).
# rc 1 when it isn't allowed, so swapping models only ever means editing the config.
claude_model() { # $1 free-text model
  local m id allowed
  m=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//; s#^(anthropic|claude-code)/##; s/[[:space:]._]+/-/g')
  if [ -z "$m" ] || denied_model "$m"; then return 1; fi
  m="claude-${m#claude-}"
  allowed=$(cfg '.lanes.claude.allowed_models // [] | .[]')
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    if [ "$id" = "$m" ]; then printf '%s' "$id"; return 0; fi
    case "$m" in claude-opus|claude-sonnet|claude-haiku|claude-fable) case "$id" in "$m"-*) printf '%s' "$id"; return 0 ;; esac ;; esac
  done <<<"$allowed"
  return 1
}

utc_dow_hour() { printf '%s' "${TARS_TEST_UTC_DOW_HOUR:-$(date -u '+%u %H')}"; }
is_ds_peak() {
  local d h; read -r d h <<<"$(utc_dow_hour)"; h=$((10#$h))
  [ "$d" -le 5 ] || return 1
  { [ "$h" -ge 1 ] && [ "$h" -lt 4 ]; } || { [ "$h" -ge 6 ] && [ "$h" -lt 10 ]; }
}
lane_exhausted() { local f="$BASE/state/quota/$1"; [ -f "$f" ] && [ "$(cat "$f")" -gt "$(date +%s)" ]; }
claude_strikes() { cat "$BASE/state/quota/claude.strikes" 2>/dev/null || echo 0; }   # consecutive usage-limit hits
ds_key() { # prints the DeepSeek key: macOS Keychain first, then DEEPSEEK_API_KEY. Called at spawn time only; never logged
  local k=""
  [ "$(uname -s)" = Darwin ] && k=$("$SECURITY_BIN" find-generic-password -s "$(cfgd .lanes.deepseek.keychain_service tars-deepseek)" -w 2>/dev/null)
  printf '%s' "${k:-${DEEPSEEK_API_KEY:-}}"
}
ds_key_present() { # presence check only; never reads the Keychain secret itself
  [ -n "${DEEPSEEK_API_KEY:-}" ] && return 0
  [ "$(uname -s)" = Darwin ] && "$SECURITY_BIN" find-generic-password -s "$(cfgd .lanes.deepseek.keychain_service tars-deepseek)" >/dev/null 2>&1
}
claude_auth_env() { # -> CLAUDE_AUTH: empty (Claude Code's own login) unless lanes.claude.use_api_key is true
  CLAUDE_AUTH=()
  if [ "$(cfg .lanes.claude.use_api_key)" = true ] && [ -n "${ANTHROPIC_API_KEY:-}" ]; then CLAUDE_AUTH=("ANTHROPIC_API_KEY=$ANTHROPIC_API_KEY"); fi
}

# ── mode, dirs, rotation ─────────────────────────────────────────────────────
decide_mode() {
  DRY=true; MODE=dry_run
  case "${DRY_RUN:-}" in 1|true|yes) return 0 ;; esac
  [ "$(cfg .dry_run)" = false ] || return 0
  if [ ! -f "$BASE/ARMED" ]; then
    log warn mode "dry_run is false in the config but $BASE/ARMED is missing: staying in dry run"
    return 0
  fi
  DRY=false; MODE=live
}

setup_dirs() {
  mkdir -p "$BASE"/{state/slots,state/quota,state/cache,logs,runs,wt,repos,shims}
  write_shims
}

put_shim() { # atomic shim write. $1 name, content on stdin. Temp file + chmod + rename, skipped when unchanged:
  # truncating a live shim in place would let a running builder execute an empty file.
  local dst="$BASE/shims/$1" tmp
  tmp=$(mktemp "$BASE/shims/.$1.XXXXXX") || return 1
  cat > "$tmp" && chmod 755 "$tmp" || { rm -f "$tmp"; return 1; }
  if [ -x "$dst" ] && cmp -s "$tmp" "$dst"; then rm -f "$tmp"; else mv -f "$tmp" "$dst"; fi
}

write_shims() { # PATH shims so a builder can't reach gh/wrangler/fly or push/deploy (belt and braces)
  local s
  for s in gh wrangler fly flyctl vercel netlify firebase; do
    printf '#!/bin/sh\necho "tars-runner: %s is not available to builder agents" >&2\nexit 126\n' "$s" | put_shim "$s"
  done
  # git: find the real subcommand past global options (`git -C dir push`), refuse network and config-injection forms
  put_shim git <<'SHIM'
#!/bin/sh
deny() { echo "tars-runner: git $1 is not available to builder agents" >&2; exit 126; }
skip=0; sub=""
for a in "$@"; do
  if [ "$skip" = 1 ]; then skip=0; case "$a" in alias.*|[Aa][Ll][Ii][Aa][Ss].*) deny "-c alias" ;; esac; continue; fi
  case "$a" in
    -C|-c|--git-dir|--work-tree|--namespace|--config-env|--exec-path) skip=1 ;;
    -c*|--config-env=*) case "$a" in *[Aa][Ll][Ii][Aa][Ss].*) deny "-c alias" ;; esac ;;
    -*) ;;
    *) sub="$a"; break ;;
  esac
done
case "$sub" in push|remote|send-pack|http-push|credential) deny "$sub" ;; esac
me=$(cd "$(dirname "$0")" && pwd); IFS=:
for d in $PATH; do [ "$d" -ef "$me" ] && continue; [ -x "$d/git" ] && exec "$d/git" "$@"; done
echo "git not found" >&2; exit 127
SHIM
  put_shim npm <<'SHIM'
#!/bin/sh
for a in "$@"; do case "$a" in deploy|deploy:*|publish) echo "tars-runner: npm $a is not available to builder agents" >&2; exit 126;; esac; done
# Global/location flags (any spelling or abbreviation) are refused for install-type subcommands only, so `npm test -- -g foo` (a test grep) still works
inst=0; for a in "$@"; do case "$a" in install|i|add|isntall|in|update|upgrade|up|uninstall|unlink|remove|rm|r|link|ln|exec|x|ci) inst=1;; esac; done
if [ "$inst" = 1 ]; then for a in "$@"; do case "$a" in -g*|-[a-zA-Z]*g*|--glo*|--loc*) echo "tars-runner: npm $a is not available to builder agents" >&2; exit 126;; esac; done; fi
me=$(cd "$(dirname "$0")" && pwd); IFS=:
for d in $PATH; do [ "$d" -ef "$me" ] && continue; [ -x "$d/npm" ] && exec "$d/npm" "$@"; done
echo "npm not found" >&2; exit 127
SHIM
  put_shim npx <<'SHIM'
#!/bin/sh
for a in "$@"; do case "$a" in wrangler|wrangler@*|firebase|firebase-tools*|vercel|vercel@*|netlify|netlify-cli*|fly|flyctl|gh) echo "tars-runner: npx $a is not available to builder agents" >&2; exit 126;; esac; done
me=$(cd "$(dirname "$0")" && pwd); IFS=:
for d in $PATH; do [ "$d" -ef "$me" ] && continue; [ -x "$d/npx" ] && exec "$d/npx" "$@"; done
echo "npx not found" >&2; exit 127
SHIM
  # pnpm/pnpx: the real one is the next on PATH after this shims dir (repo toolchain, extra_path or Homebrew).
  put_shim pnpm <<'SHIM'
#!/bin/sh
for a in "$@"; do case "$a" in publish|deploy|deploy:*|dlx|-g|--global|--global=*) echo "tars-runner: pnpm $a is not available to builder agents" >&2; exit 126;; esac; done
me=$(cd "$(dirname "$0")" && pwd); IFS=:
for d in $PATH; do [ "$d" -ef "$me" ] && continue; [ -x "$d/pnpm" ] && exec "$d/pnpm" "$@"; done
echo "pnpm not found" >&2; exit 127
SHIM
  printf '#!/bin/sh\necho "tars-runner: pnpx is not available to builder agents" >&2\nexit 126\n' | put_shim pnpx
  # yarn (classic or berry): publish, global, dlx and deploy are blocked like npm/pnpm.
  put_shim yarn <<'SHIM'
#!/bin/sh
for a in "$@"; do case "$a" in publish|deploy|deploy:*|dlx|global|-g|--global|--global=*) echo "tars-runner: yarn $a is not available to builder agents" >&2; exit 126;; esac; done
me=$(cd "$(dirname "$0")" && pwd); IFS=:
for d in $PATH; do [ "$d" -ef "$me" ] && continue; [ -x "$d/yarn" ] && exec "$d/yarn" "$@"; done
echo "yarn not found" >&2; exit 127
SHIM
  chmod 755 "$BASE"/shims/*
}

use_repo_toolchain() { # $1 repo. config repo_toolchains.<repo>.node: N -> $BASE/toolchains/nodeN/bin right after the shims
  local n tc; n=$(cfg ".repo_toolchains[\"$1\"].node // \"\"")
  [ -z "$n" ] || [ "$n" = null ] && return 0
  [[ "$n" =~ ^[0-9]+$ ]] || { log error toolchain "repo_toolchains.$1.node must be a major version number, got: $n"; return 1; }
  tc="$BASE/toolchains/node$n/bin"
  [ -x "$tc/node" ] || { log error toolchain "$1 wants Node $n but $tc/node is missing (see docs/advanced.md: repo toolchains)"; return 1; }
  case ":$AGENT_PATH:" in *":$tc:"*) ;; *) AGENT_PATH="$BASE/shims:$tc:${AGENT_PATH#"$BASE/shims:"}" ;; esac
  log info toolchain "$1: Node $n from $tc ($("$tc/node" --version 2>/dev/null))"
}

rotate_logs() {
  local today keep; today=$(date +%F); keep=$(cfgd .retention_days 30)
  if [ -f "$LOG" ] && [ "$(date -r "$LOG" +%F 2>/dev/null || echo "$today")" != "$today" ]; then
    mv "$LOG" "$LOG.$(date -r "$LOG" +%F)"
  fi
  find "$BASE/logs" -name 'runner.log.*' -mtime +"$keep" -delete 2>/dev/null
  find "$BASE/runs" -mindepth 1 -maxdepth 1 -type d -mtime +"$keep" -exec rm -rf {} + 2>/dev/null
  return 0
}

acquire_cycle_lock() {
  local l="$BASE/state/lock.cycle"
  if mkdir "$l" 2>/dev/null; then echo $$ > "$l/pid"; return 0; fi
  if ! kill -0 "$(cat "$l/pid" 2>/dev/null || echo 0)" 2>/dev/null; then
    rm -rf "$l"; mkdir "$l" 2>/dev/null && { echo $$ > "$l/pid"; return 0; }
  fi
  return 1
}
release_cycle_lock() { rm -rf "$BASE/state/lock.cycle"; }

# ── preflight ────────────────────────────────────────────────────────────────
agents_needed() { # the agent CLIs this config uses, one per line: enabled lanes plus the reviewers they need
  local c d m a; c=$(cfg .lanes.claude.enabled); d=$(cfg .lanes.deepseek.enabled); a=$(cfg '.lanes["mac-agy"].enabled')
  { [ "$c" = true ] && { echo claude; m=$(cfgd .verifier.for_anthropic_builder gemini-4-neon-high); [ "$(model_family "$m")" = google ] && echo agy; }
    [ "$d" = true ] && echo opencode
    [ "$a" = true ] && echo agy
    { [ "$d" = true ] || [ "$a" = true ]; } && echo claude
    [ "$(cfg .planner.enabled)" = true ] && echo claude
  } | sort -u
}
missing_tool() { # $1 what: a warning in dry run, fatal in live mode (sets fatal in preflight)
  if [ "$DRY" = false ]; then log error preflight "missing $1"; fatal=1
  else log_every "missing-$1" 3600 warn preflight "missing $1 (needed before live mode)"; fi
}
preflight() {
  local fatal=0 b need
  if [ -z "$CFG" ] || [ ! -f "$CFG" ]; then log error preflight "no config found (${CFG:-set TARS_CONFIG or create $BASE/tars.config.yaml})"; return 1; fi
  for b in "$GH_BIN" jq yq git; do
    command -v "$b" >/dev/null 2>&1 || { log error preflight "missing required tool: $b"; fatal=1; }
  done
  [ "$fatal" = 0 ] || return 1
  yq --version 2>/dev/null | grep -qi mikefarah || { log error preflight "yq must be mikefarah/yq v4 (https://github.com/mikefarah/yq); the Python yq has different syntax"; return 1; }
  yq -e 'type == "!!map"' "$CFG" >/dev/null 2>&1 || { log error preflight "$CFG is not valid YAML"; return 1; }
  need=$(agents_needed)
  for b in "$TIMEOUT_BIN" gitleaks python3; do command -v "$b" >/dev/null 2>&1 || missing_tool "$b"; done
  for b in $need; do
    case "$b" in
      claude) (PATH="$AGENT_PATH"; command -v -- "$CLAUDE_BIN") >/dev/null 2>&1 || missing_tool "claude (Claude Code)" ;;
      agy) (PATH="$AGENT_PATH"; command -v agy) >/dev/null 2>&1 || missing_tool "agy (Antigravity)" ;;
      opencode) opencode_resolve_bin || missing_tool "opencode" ;;
    esac
  done
  local own; own=$(owner_login)
  case "$own" in
    ""|your-github-username)
      if [ "$DRY" = false ]; then log error preflight "owner_github_login is not set: refusing to run live"; fatal=1
      else log_every owner-unset 3600 warn preflight "owner_github_login is not set yet: approvals can't be checked"; fi ;;
  esac
  if [ "$DRY" = false ] && approver_logins plan "" | grep -qx your-github-username; then
    log error preflight "allowed_approvers still has the placeholder your-github-username: refusing to run live"; fatal=1
  fi
  if [ -n "${ANTHROPIC_API_KEY:-}" ] && [ "$(cfg .lanes.claude.use_api_key)" != true ]; then
    log_every anthropic-key 3600 info preflight "ANTHROPIC_API_KEY is set but not passed to claude (lanes.claude.use_api_key is not true): Claude Code uses its own login"
  fi
  if grep -qx agy <<<"$need" && [ "$(cfg '.lanes["mac-agy"].allow_api_billing')" != true ] \
     && jq -e 'has("modelProvider")' "$AGY_SETTINGS" >/dev/null 2>&1; then
    log error preflight "modelProvider is set in the agy settings, which bills an API. Remove it, or set lanes.mac-agy.allow_api_billing: true"; fatal=1
  fi
  if ds_key_present; then DS_KEY_PRESENT=true
  else
    DS_KEY_PRESENT=false
    [ "$(cfg .lanes.deepseek.enabled)" = true ] && log_every ds-key 3600 warn preflight "no DeepSeek key (Keychain service $(cfgd .lanes.deepseek.keychain_service tars-deepseek) or DEEPSEEK_API_KEY): lane:deepseek work can't run there"
  fi
  local m cm; cm=$(cfg '.lanes.claude.allowed_models // [] | join(" ")')
  for m in "$(cfg .lanes.deepseek.model)" "$(cfg .lanes.deepseek.escalate_model)" "$(cfg '.lanes["mac-agy"].default_model')" $cm; do
    if denied_model "$m"; then log error preflight "the config names a denied model: $m"; fatal=1; fi
  done
  if grep -qx agy <<<"$need"; then check_agy_models; fi
  if ! gh auth status >/dev/null 2>&1; then log error preflight "gh is not authenticated (run: gh auth login)"; fatal=1; fi
  return "$fatal"
}

check_agy_models() { # at most hourly: is the default agy slug listed?
  local stamp="$BASE/state/cache/agy-models.checked" want
  (PATH="$AGENT_PATH"; command -v agy) >/dev/null 2>&1 || return 0
  if [ -f "$stamp" ] && [ $(( $(date +%s) - $(cat "$stamp") )) -lt 3600 ]; then return 0; fi
  want=$(cfgd '.lanes["mac-agy"].default_model' gemini-4-neon-high)
  if PATH="$AGENT_PATH" agy models 2>/dev/null | grep -q -- "^$want"; then log info preflight "agy model $want is listed"
  else log warn preflight "agy default model $want not listed by 'agy models'"; fi
  date +%s > "$stamp"
}

# ── heartbeat ────────────────────────────────────────────────────────────────
HB_LOCAL="" HB_REMOTE="skipped"
heartbeat() {
  local now iso repo var every last
  now=$(date +%s); iso=$(date -u +%FT%TZ)
  printf '%s %s %s\n' "$iso" "$MODE" "$VERSION" > "$BASE/state/heartbeat_local"; HB_LOCAL="$iso"
  [ "$(cfg .heartbeat_remote)" = true ] || { HB_REMOTE="disabled"; return 0; }
  [ "$DRY" = false ] || { HB_REMOTE="dry_run"; return 0; }
  repo=$(cfg .heartbeat_repo); var=$(cfgd .heartbeat_variable PIPELINE_HEARTBEAT); every=$(cfgd .heartbeat_every_min 10)
  case "$repo" in */*) ;; *) HB_REMOTE="no-repo"; return 0 ;; esac
  last=$(cat "$BASE/state/heartbeat" 2>/dev/null || echo 0)
  [ $(( now - last )) -ge $(( every * 60 )) ] || { HB_REMOTE="throttled"; return 0; }
  if gh variable set "$var" --body "$iso" -R "$repo" >/dev/null 2>&1; then
    echo "$now" > "$BASE/state/heartbeat"; HB_REMOTE="updated"
    log info heartbeat_remote "$var=$iso on $repo"
  else
    HB_REMOTE="failed"; log warn heartbeat_remote "could not set $var on $repo"
  fi
}

# ── repo + issue selection (read-only) ───────────────────────────────────────
SKIP_REASON="" REPO_DEFAULT="" REPO_CFG_FILE=""
repo_enabled() { # $1 repo
  local v en
  v=$(gh variable get PIPELINE_ENABLED -R "$1" 2>/dev/null || true)
  [ "$v" != false ] || { SKIP_REASON="repo variable PIPELINE_ENABLED=false"; return 1; }
  REPO_DEFAULT=$(gh repo view "$1" --json defaultBranchRef --jq .defaultBranchRef.name 2>/dev/null) \
    || { SKIP_REASON="cannot read repo (access?)"; return 1; }
  REPO_CFG_FILE="$BASE/state/cache/${1//\//__}.pipeline.config.yml"
  # Write to a temp file and rename: parallel jobs share this cache, and a truncated file would read as "nothing to run".
  local cfgtmp="$REPO_CFG_FILE.tmp.$$"
  if ! gh api -H "Accept: application/vnd.github.raw" "repos/$1/contents/pipeline.config.yml?ref=$REPO_DEFAULT" > "$cfgtmp" 2>/dev/null \
     || ! yq -e '.project' "$cfgtmp" >/dev/null 2>&1; then
    rm -f "$cfgtmp"; SKIP_REASON="no pipeline.config.yml on $REPO_DEFAULT (bootstrap PR not merged yet?)"; return 1   # keeps the last good cache: running jobs still read it
  fi
  mv -f "$cfgtmp" "$REPO_CFG_FILE"
  en=$(yq -r '.project.enabled' "$REPO_CFG_FILE" 2>/dev/null)
  [ "$en" = true ] || { SKIP_REASON="pipeline.config.yml project.enabled=$en"; return 1; }
  return 0
}

repo_cfg() { yq -r "$1" "$REPO_CFG_FILE" 2>/dev/null; }

# ── managed repos: config .repos plus auto-discovered ones (discovery.*, off by default) ─────
listed_repos() { cfg '.repos[]?' | grep -vx 'null' | sed '/^$/d'; }
discovered_repos() { # cached list of owner/name; refreshed at most every discovery.interval_min
  [ "$(cfgd .discovery.enabled false)" = true ] || return 0
  local f="$BASE/state/discovered-repos.txt" seen="$BASE/state/discovered-seen.txt" iv mt age o r ok=true tmp en
  iv=$(cfgd .discovery.interval_min 60); [[ "$iv" =~ ^[0-9]+$ ]] || iv=60
  mkdir -p "$BASE/state/cache"
  if [ -f "$f" ]; then mt=$(mtime_of "$f"); age=$(( ($(date +%s) - mt) / 60 )); else age=$((iv + 1)); fi
  if [ "$age" -ge "$iv" ]; then
    tmp=$(mktemp "$BASE/state/.discovered.XXXXXX")
    while IFS= read -r o; do
      { [ -n "$o" ] && [ "$o" != null ]; } || continue
      local names; names=$(gh repo list "$o" --limit 500 --no-archived --json nameWithOwner --jq '.[].nameWithOwner' 2>/dev/null) || { ok=false; break; }
      while IFS= read -r r; do
        [ -n "$r" ] || continue
        en=$(gh api -H "Accept: application/vnd.github.raw" "repos/$r/contents/pipeline.config.yml" 2>/dev/null | yq -r '.project.enabled' 2>/dev/null)
        [ "$en" = true ] && printf '%s\n' "$r" >> "$tmp"
      done <<<"$names"
    done < <(cfg '.discovery.owners[]?')
    if [ "$ok" = true ]; then
      sort -u "$tmp" -o "$tmp"; mv "$tmp" "$f"
      local listed; listed=$(listed_repos)
      while IFS= read -r r; do
        [ -n "$r" ] || continue
        grep -qxF -- "$r" "$seen" 2>/dev/null && continue
        printf '%s\n' "$r" >> "$seen"
        grep -qxF -- "$r" <<<"$listed" || log info discovery "discovered $r (pipeline.config.yml enabled; no merge_policy means a human merges)"
      done < "$f"
    else
      rm -f "$tmp"; log_every discovery-failed 3600 warn discovery "GitHub API failed listing repos; keeping the last discovered list"
    fi
  fi
  cat "$f" 2>/dev/null || true
}
managed_repos() { { listed_repos; discovered_repos; } | awk 'NF && $0 != "null" && !seen[$0]++'; }

# Who may approve. Per-repo maps win, then the global list, then owner_github_login. An empty result allows nobody.
#   plan     who may apply plan:needed and plan:approved   allowed_approvers_by_repo.<repo>, allowed_approvers
#   planner  whose plan comments are trusted               planner_logins, runner_github_login
#   deploy   who may apply deploy:approved                 deploy_approvers_by_repo.<repo>
cfg_logins() { # $1 yq expression that should yield a list (or null). Always rc 0 (empty is ok).
  # mikefarah yq v4 reports lists as !!seq, not "array", so just splat with a null fallback.
  yq -r "$1 // [] | .[]" "$CFG" 2>/dev/null || true
}
approver_logins() { # $1 kind (plan|planner|deploy)  $2 repo -> logins, one per line
  local kind="$1" repo="$2" list=""
  case "$kind" in
    plan)
      list=$(cfg_logins ".allowed_approvers_by_repo[\"$repo\"]")
      [ -n "$list" ] || list=$(cfg_logins ".allowed_approvers")
      [ -n "$list" ] || list=$(owner_login) ;;
    planner)
      list=$(cfg_logins ".planner_logins")
      [ -n "$list" ] || list=$(runner_login) ;;
    deploy)
      list=$(cfg_logins ".deploy_approvers_by_repo[\"$repo\"]")
      [ -n "$list" ] || list=$(owner_login) ;;
    *) return 1 ;;
  esac
  printf '%s\n' "$list" | sed '/^$/d'
}
login_allowed() { # $1 login  $2 kind  $3 repo
  [ -n "$1" ] && approver_logins "$2" "$3" | grep -qxF -- "$1"
}
approver_logins_json() { # $1 kind  $2 repo -> JSON array of logins
  approver_logins "$1" "$2" | jq -R . | jq -s -c .
}

# Trust checks: who applied plan:approved, and is the approved plan comment still the one they read?
# Sets APPROVED_AT PLAN_ID PLAN_SIZE PLAN_MODELS PLAN_BODY MODEL_OK, or SKIP_REASON.
APPROVED_AT="" PLAN_DEPENDS="" PLAN_ID="" PLAN_SIZE="" PLAN_MODELS="" PLAN_BUILDER_MODEL="" PLAN_VERIFIER_MODEL="" PLAN_META="" PLAN_BODY="" MODEL_OK=false TRUST_NOTES=""
trust_check() { # $1 repo $2 issue $3 labels-json
  local owner planner marker events who comments plan upd created spoofs meta body
  owner=$(owner_login); planner=$(approver_logins planner "$1" | paste -sd, -)
  marker=$(cfgd .plan_marker '<!-- tars-plan v1 -->')
  APPROVED_AT="" PLAN_DEPENDS="" PLAN_ID="" PLAN_SIZE="" PLAN_MODELS="" PLAN_BUILDER_MODEL="" PLAN_VERIFIER_MODEL="" PLAN_META="" PLAN_BODY="" MODEL_OK=false TRUST_NOTES=""

  events=$(gh api "repos/$1/issues/$2/events?per_page=100" --paginate --jq '.[]' 2>/dev/null | jq -s '.') \
    || { SKIP_REASON="issue events API failed"; return 1; }
  who=$(jq -r '[.[]|select(.event=="labeled" and .label.name=="plan:approved")]|last|.actor.login // ""' <<<"$events")
  APPROVED_AT=$(jq -r '[.[]|select(.event=="labeled" and .label.name=="plan:approved")]|last|.created_at // ""' <<<"$events")
  [ -n "$who" ] || { SKIP_REASON="no 'labeled plan:approved' event found"; return 1; }
  if ! login_allowed "$who" plan "$1"; then
    SKIP_REASON="plan:approved was applied by '$who', not an allowed plan approver for $1: ignored (collaborator labels never start work)"
    return 1
  fi

  if has_label "$3" allow:denied-model; then
    local fwho; fwho=$(jq -r '[.[]|select(.event=="labeled" and .label.name=="allow:denied-model")]|last|.actor.login // ""' <<<"$events")
    if [ -n "$owner" ] && [ "$fwho" = "$owner" ]; then MODEL_OK=true; else TRUST_NOTES="allow:denied-model not applied by the owner: ignored"; fi
  fi

  comments=$(gh api "repos/$1/issues/$2/comments?per_page=100" --paginate \
               --jq '.[]|{id,user:.user.login,created_at,updated_at,body}' 2>/dev/null | jq -s '.') \
    || { SKIP_REASON="issue comments API failed"; return 1; }
  local planners_json; planners_json=$(approver_logins_json planner "$1")
  plan=$(jq -c --arg m "$marker" --argjson p "$planners_json" '[.[]|select((.body|contains($m)) and (.user as $u | $p | index($u)))] | sort_by(.created_at)|last // empty' <<<"$comments")
  spoofs=$(jq -r --arg m "$marker" --argjson p "$planners_json" '[.[]|select((.body|contains($m)) and (.user as $u | $p | index($u) | not))]|length' <<<"$comments")
  [ "${spoofs:-0}" = 0 ] || TRUST_NOTES="${TRUST_NOTES:+$TRUST_NOTES; }$spoofs plan-marker comment(s) by other users ignored"
  [ -n "$plan" ] || { SKIP_REASON="no plan comment with marker '$marker' by $planner"; return 1; }
  PLAN_ID=$(jq -r .id <<<"$plan"); upd=$(jq -r .updated_at <<<"$plan"); created=$(jq -r .created_at <<<"$plan")
  if [[ "$created" > "$APPROVED_AT" ]]; then SKIP_REASON="newest plan comment ($created) was posted after plan:approved ($APPROVED_AT): approval is for an older plan"; return 1; fi
  if [[ "$upd" > "$APPROVED_AT" ]]; then SKIP_REASON="plan comment edited after plan:approved ($upd > $APPROVED_AT): approval void"; return 1; fi

  body=$(jq -r .body <<<"$plan")
  meta=$(printf '%s\n' "$body" | awk '/^```ya?ml/{inb=1;next} /^```/{inb=0} inb' )
  PLAN_SIZE=$(printf '%s\n' "$meta" | yq -r '.size // ""' 2>/dev/null || true)
  [ -n "$PLAN_SIZE" ] || PLAN_SIZE=$(printf '%s\n' "$body" | grep -oiE 'size:[[:space:]`*]*(large|small|medium)' | head -1 | grep -oiE 'large|small|medium' || true)
  PLAN_MODELS=$(printf '%s\n' "$meta" | yq -r '[.builder.model // "", .verifier.model // ""]|map(select(. != ""))|join(",")' 2>/dev/null || true)
  PLAN_BUILDER_MODEL=$(printf '%s\n' "$meta" | yq -r '.builder.model // ""' 2>/dev/null || true)
  PLAN_VERIFIER_MODEL=$(printf '%s\n' "$meta" | yq -r '.verifier.model // ""' 2>/dev/null || true)
  PLAN_META="$meta"; PLAN_BODY="$body"
  PLAN_DEPENDS=$( { printf '%s\n' "$meta" | yq -r '[.depends_on_pr // []] | flatten | .[]' 2>/dev/null
                    jq -r --arg o "$owner" '.[]|select(.user==$o)|.body' <<<"$comments" | grep -oiE '^[[:space:]]*`?tars:depends_on_pr:[[:space:]]*#?[0-9]+' | grep -oE '[0-9]+$'
                  } | grep -E '^[0-9]+$' | sort -un | tr '\n' ' ')
  if denied_model "$PLAN_MODELS" && [ "$MODEL_OK" != true ]; then
    SKIP_REASON="plan names a model denied by the config's model_deny_regex ($PLAN_MODELS) and the owner has not applied allow:denied-model"; return 1
  fi
  return 0
}

# Migrations land in number order. A plan's NEW migration numbers are the NNNN_*.sql it names that are above the
# highest number on the default branch. The issue waits while an open PR adds a new migration with a lower number.
MIG_FILE_RE='[0-9]{4}_[A-Za-z0-9_]+\.sql'
main_migration_tip() { # $1 repo -> highest NNNN in packages/db/migrations or supabase/migrations on the default branch (0 if none)
  local r="$1" d tip=0 t
  for d in packages/db/migrations supabase/migrations; do
    t=$(gh api "repos/$r/contents/$d?ref=$REPO_DEFAULT" --jq '.[].name' 2>/dev/null | grep -oE '^[0-9]{4}' | sort -n | tail -1)
    [ -n "$t" ] && [ "$((10#$t))" -gt "$tip" ] && tip=$((10#$t))
  done
  echo "$tip"
}
plan_new_migrations() { # $1 repo $2 issue $3 tip -> new migration numbers named in the issue's newest plan comment
  local planners_json raw bodies
  planners_json=$(approver_logins_json planner "$1")
  raw=$(gh api "repos/$1/issues/$2/comments?per_page=100" --paginate \
    --jq '.[] | {login: (.user.login // ""), body: (.body // "")}' 2>/dev/null)
  if bodies=$(printf '%s\n' "$raw" | jq -r --arg m "$(cfgd .plan_marker '<!-- tars-plan v1 -->')" --argjson p "$planners_json" 'select((.login as $u | $p | index($u)) and ((.body // "") | contains($m))) | .body' 2>/dev/null); then
    :
  else
    bodies=$raw
  fi
  printf '%s\n' "$bodies" | tail -c 60000 \
    | grep -oE "$MIG_FILE_RE" | grep -oE '^[0-9]{4}' | sort -un | while read -r m; do [ "$((10#$m))" -gt "$3" ] && echo "$((10#$m))"; done
}

migration_order_ok() { # $1 repo $2 issue; SKIP_REASON on wait
  local r="$1" n="$2" tip mine lowest i other pr
  tip=$(main_migration_tip "$r")
  mine=$(plan_new_migrations "$r" "$n" "$tip" | head -1)
  [ -n "$mine" ] || return 0
  # A repo with migrations.renumber_command never waits here: migration_renumber renames the PR's files at merge time.
  local rc; rc=$(repo_cfg '.migrations.renumber_command' 2>/dev/null)
  { [ -n "$rc" ] && [ "$rc" != null ]; } && return 0
  # Open PRs that add a lower new migration. A draft PR that isn't the runner's is parked human work, so it's ignored.
  for other in $(gh pr list -R "$r" --state open --limit 100 --json number,files,isDraft,headRefName \
                   --jq '.[] | select((.isDraft and (.headRefName | startswith("tars/") | not)) | not) | .number as $p | .files[].path | select(test("[0-9]{4}_[A-Za-z0-9_]+\\.sql$")) | "\($p):" + (split("/") | last)' 2>/dev/null); do
    pr=${other%%:*}; i=$(printf '%s' "${other#*:}" | grep -oE '^[0-9]{4}'); i=$((10#$i))
    if [ "$i" -gt "$tip" ] && [ "$i" -lt "$mine" ]; then
      SKIP_REASON="waits for migration $(printf '%04d' "$i") (PR #$pr) to merge first; this plan adds $(printf '%04d' "$mine")"; return 1
    fi
  done
  return 0
}

# depends_on_pr: an approved plan waits until every PR it depends on is merged (same repo). Declared in the
# plan-meta (`depends_on_pr: 12` or a list) or by the owner in an issue comment line `tars:depends_on_pr: #12`.
deps_merged() { # $1 repo; uses PLAN_DEPENDS; sets SKIP_REASON
  local d st
  for d in $PLAN_DEPENDS; do
    st=$(gh pr view "$d" -R "$1" --json state --jq .state 2>/dev/null) || st=unknown
    [ "$st" = MERGED ] || { SKIP_REASON="waits for PR #$d to merge (depends_on_pr; PR is ${st:-unknown})"; return 1; }
  done
  return 0
}

# Decide lane + model for a trusted candidate. Sets R_LANE R_MODEL R_NOTE.
R_LANE="" R_MODEL="" R_NOTE=""
resolve_lane() { # $1 requested lane  $2 labels-json
  local lane="$1" prio=false want
  R_NOTE=""
  has_label "$2" priority && prio=true
  if [ -n "$FORCE_LANE" ]; then lane="$FORCE_LANE"; R_NOTE="forced lane $FORCE_LANE"; fi
  if [ "$lane" = claude ]; then   # opt-in only: reached solely from a lane:claude label, never as a fallback
    if [ "$(cfg .lanes.claude.enabled)" != true ]; then
      R_NOTE="lane:claude requested but lanes.claude.enabled is not true (Claude is opt-in; no other lane is used)"; return 1
    fi
    want="$PLAN_BUILDER_MODEL"
    if [ -z "$want" ]; then want=$(cfgd .lanes.claude.default_model ""); R_NOTE="plan names no builder.model: using lanes.claude.default_model"; fi
    if ! R_MODEL=$(claude_model "$want"); then
      R_NOTE="lane:claude got builder model '${want:-<none>}', which is not in lanes.claude.allowed_models ($(cfg '.lanes.claude.allowed_models // [] | join(", ")'))"
      return 1
    fi
    if lane_exhausted claude; then
      local until; until=$(date -r "$(cat "$BASE/state/quota/claude")" '+%F %H:%M %Z' 2>/dev/null || date -d "@$(cat "$BASE/state/quota/claude")" '+%F %H:%M %Z' 2>/dev/null)
      R_NOTE="claude lane backed off until $until (usage limit, strike $(claude_strikes)): waiting, no other lane is used"; return 1
    fi
    R_LANE="$lane"
    if denied_model "$R_MODEL" && [ "$MODEL_OK" != true ]; then R_NOTE="denied model $R_MODEL"; return 1; fi
    return 0
  fi
  if [ "$lane" = deepseek ]; then
    local why=""
    if [ "$(cfg .lanes.deepseek.enabled)" != true ]; then why="deepseek lane disabled in the config"
    elif [ "$(cfg .lanes.deepseek.avoid_peak)" = true ] && is_ds_peak && [ "$prio" != true ]; then why="DeepSeek peak hours and no priority label"
    elif [ "$DS_KEY_PRESENT" != true ]; then why="no DeepSeek key"
    elif lane_exhausted deepseek; then why="deepseek lane backed off"
    fi
    if [ -n "$why" ]; then
      if [ "$(cfgd .lanes.deepseek.fallback_lane none)" != mac-agy ]; then R_NOTE="$why: waiting (lanes.deepseek.fallback_lane is not mac-agy)"; return 1; fi
      lane=mac-agy; R_NOTE="handed off to mac-agy: $why"
    fi
  fi
  if [ "$lane" = deepseek ]; then
    R_MODEL=$(cfgd .lanes.deepseek.model deepseek/deepseek-flash)
    case "$PLAN_SIZE" in [Ll]arge) R_MODEL=$(cfgd .lanes.deepseek.escalate_model "$R_MODEL") ;; esac
  else
    if [ "$(cfg '.lanes["mac-agy"].enabled')" != true ]; then
      R_NOTE="${R_NOTE:+$R_NOTE; }mac-agy lane disabled in the config: waiting"; return 1
    fi
    R_MODEL=$(repo_cfg '.lanes.builder["mac-agy"].model')
    { [ -n "$R_MODEL" ] && [ "$R_MODEL" != null ]; } || R_MODEL=$(cfgd '.lanes["mac-agy"].default_model' gemini-4-neon-high)
    if lane_exhausted mac-agy; then R_NOTE="${R_NOTE:+$R_NOTE; }mac-agy lane backed off: waiting"; return 1; fi
  fi
  R_LANE="$lane"
  if denied_model "$R_MODEL" && [ "$MODEL_OK" != true ]; then R_NOTE="denied model $R_MODEL"; return 1; fi
  return 0
}

# ── slots ────────────────────────────────────────────────────────────────────
active_jobs() { find "$BASE/state/slots" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' '; }
repo_busy() { find "$BASE/state/slots" -mindepth 1 -maxdepth 1 -type d -name "${1//\//__}__*" 2>/dev/null | grep -q .; }
# ── same-repo overlap check ──────────────────────────────────────────
repo_max_jobs() { local m; m=$(cfgd ".repo_limits[\"$1\"].max_jobs" ""); { [ -n "$m" ] && [ "$m" != null ]; } || m=$(cfgd .max_jobs_per_repo 1); echo "$m"; }
repo_slot_issues() { find "$BASE/state/slots" -mindepth 1 -maxdepth 1 -type d -name "${1//\//__}__*" 2>/dev/null | sed 's/.*__//'; }
touches_file() { echo "$BASE/state/touches/${1//\//__}__$2.json"; }
plan_body_paths() { # PLAN_BODY -> repo paths the plan text names (fallback when meta.touches is missing).
  # Over-inclusive on purpose (it also catches files the plan only cites): a false overlap means waiting, never a clash.
  printf '%s\n' "${PLAN_BODY:-}" \
    | grep -oE '(^|[^A-Za-z0-9_./-])(apps|packages|scripts|docs|deploy|tests|test|supabase|e2e|mobile|app|infra|tools|src|lib|\.github)/[A-Za-z0-9_@.$/-]+' \
    | sed -E 's/^[^A-Za-z.]//; s/[.,;:)]+$//' | grep -v '\.\.' | sort -u
  printf '%s\n' "${PLAN_BODY:-}" | grep -oE '(^|[` (])(package\.json|pnpm-lock\.yaml|package-lock\.json|pipeline\.config\.yml)([` ),.]|$)' \
    | grep -oE 'package\.json|pnpm-lock\.yaml|package-lock\.json|pipeline\.config\.yml' | sort -u
}
meta_touches_json() { # PLAN_META -> {"touches":[normalized prefixes], "adds_migration":bool}; falls back to plan_body_paths
  local derived='[]'
  if ! printf '%s\n' "${PLAN_META:-}" | yq -e '(.touches // []) | length > 0' >/dev/null 2>&1 && [ -n "${PLAN_BODY:-}" ]; then
    derived=$(plan_body_paths | jq -R . | jq -sc 'map(select(length > 0))')
  fi
  printf '%s\n' "${PLAN_META:-}" | yq -o=json '{"touches": (.touches // []), "appends": (.appends // []), "adds_migration": (.adds_migration // false)}' 2>/dev/null \
    | jq -c --argjson d "$derived" 'if ((.touches // []) | length) == 0 then .touches = $d else . end' 2>/dev/null \
    | jq -c '{touches: [.touches[]? | strings | gsub("^\\./"; "") | ltrimstr("/") | sub("[*?\\[{].*$"; "") | (if . == "" then "." else . end) | select(test("\\.\\.") | not)] | unique,
             appends: [.appends[]? | strings | gsub("^\\./"; "") | ltrimstr("/") | select(length > 0 and (test("[*?\\[{]|\\.\\.|/$") | not))] | unique,
             adds_migration: (.adds_migration == true or ([.touches[]? | strings | test("migrations/[0-9]{4}_")] | any))}' 2>/dev/null \
    || echo '{"touches":[],"appends":[],"adds_migration":false}'
}
HOT_RE='^$|^\.$|^(package\.json|pnpm-workspace\.yaml|turbo\.json|pipeline\.config\.yml)$|(^|/)(pnpm-lock\.yaml|package-lock\.json|yarn\.lock|bun\.lockb?|Cargo\.lock|pubspec\.lock|Gemfile\.lock|poetry\.lock|go\.sum)$|^\.github(/|$)'
touches_hot() { jq -r --arg re "$HOT_RE" '.touches[] | select(test($re))' <<<"$1" | head -1; }   # first hot touch, if any
touches_overlap() { # $1 $2 touches json -> first "a ~ b" pair where one prefix covers the other
  jq -rn --argjson a "$1" --argjson b "$2" '[ $a.touches[] as $x | $b.touches[] as $y | select(($x|startswith($y)) or ($y|startswith($x))) | "\($x) ~ \($y)" ] | first // empty'
}
mig_parallel_ok() { # rc 0 when the repo renumbers migrations at merge time: then migration files and their
  # plumbing (migrations.plumbing_paths) are rewritten on main's version just before merge, so two builds that both
  # add a migration no longer collide. Merges of migration PRs stay serialized (migration_renumber's per-repo lock).
  local rc; rc=$(repo_cfg '.migrations.renumber_command' 2>/dev/null); [ -n "$rc" ] && [ "$rc" != null ]
}
strip_mig_touches() { # $1 touches json -> same json without migration files and the repo's migration plumbing paths
  local dir paths
  dir=$(repo_cfg '.migrations.dir // ""'); [ "$dir" = null ] && dir=""
  paths=$(yq -o=json '.migrations.plumbing_paths // []' "$REPO_CFG_FILE" 2>/dev/null | jq -c . 2>/dev/null); [ -n "$paths" ] || paths='[]'
  jq -c --arg d "${dir%/}" --argjson p "$paths" '
    .touches |= map(select(. as $t |
      (($d != "" and ($t | startswith($d))) or ($p | any(. as $x | $t | startswith($x)))) | not))' <<<"$1"
}
# A plan's `appends` are shared files it only adds to at a registration point (registry entry, route mount, allow-list
# entry, new test case). Two plans that only append to the same file build in parallel: sync_with_base merges such
# additions (append_union), and the checks plus a fresh review run on the result. An edit (touches) still conflicts with
# an append to the same file. Config repo_limits.<repo>.append_paths (exact files, dir prefixes ending in /, or
# re:<regex>) treats matching touches as appends.
append_paths_json() { # $1 repo -> json array
  local j; j=$(yq -o=json -I0 ".repo_limits[\"$1\"].append_paths // []" "$CFG" 2>/dev/null)
  jq -e 'type == "array"' <<<"${j:-x}" >/dev/null 2>&1 && echo "$j" || echo '[]'
}
split_appends() { # $1 touches json $2 repo -> json with touches matching append_paths moved to appends (always has .appends)
  jq -c --argjson ap "$(append_paths_json "$2")" '
    def isap($t): $ap | any(. as $p | if ($p | startswith("re:")) then ($t | test($p[3:])) elif ($p | endswith("/")) then ($t | startswith($p)) else $t == $p end);
    .appends = (.appends // []) | .touches = (.touches // [])
    | .appends = ((.appends + [.touches[] | select(isap(.))]) | unique)
    | .touches = [.touches[] | select(isap(.) | not)]' <<<"$1"
}
scope_overlap() { # $1 $2 split json -> first overlap: touches~touches, touches~their appends, appends~their touches (never appends~appends)
  jq -rn --argjson a "$1" --argjson b "$2" '
    def ov($xs; $ys): [ $xs[] as $x | $ys[] as $y | select(($x|startswith($y)) or ($y|startswith($x))) | "\($x) ~ \($y)" ];
    (ov($a.touches; $b.touches) + ov($a.touches; $b.appends) + ov($a.appends; $b.touches)) | first // empty'
}
repo_slot_ok() { # $1 repo $2 issue $3 issues claimed this cycle in the repo; uses PLAN_META; sets OVERLAP_REASON
  local r="$1" n="$2" others o cnt max mine theirs h
  OVERLAP_REASON=""
  others=$( { repo_slot_issues "$r"; printf '%s\n' $3; } | grep -E '^[0-9]+$' | grep -vx -- "$n" | sort -un)
  cnt=$(printf '%s' "$others" | grep -c . || true)
  [ "${cnt:-0}" -eq 0 ] && return 0
  max=$(repo_max_jobs "$r")
  if [ "$cnt" -ge "$max" ]; then OVERLAP_REASON="repo at its limit of $max job(s) (#$(printf '%s' "$others" | paste -sd, - | sed 's/,/, #/g'))"; return 1; fi
  mine=$(meta_touches_json)
  if [ "$(jq '(.touches | length) + (.appends // [] | length)' <<<"$mine")" = 0 ]; then OVERLAP_REASON="this plan lists no touches (scope unknown): one job at a time"; return 1; fi
  local migpar=false; mig_parallel_ok && { migpar=true; mine=$(strip_mig_touches "$mine"); }
  mine=$(split_appends "$mine" "$r")
  h=$(jq -r --arg re "$HOT_RE" '(.touches + .appends)[] | select(test($re))' <<<"$mine" | head -1); [ -z "$h" ] || { OVERLAP_REASON="this plan touches shared file $h"; return 1; }
  for o in $others; do
    theirs=$(cat "$(touches_file "$r" "$o")" 2>/dev/null); [ -n "$theirs" ] || theirs='{"touches":[],"adds_migration":false}'
    if [ "$(jq '(.touches | length) + (.appends // [] | length)' <<<"$theirs")" = 0 ]; then OVERLAP_REASON="overlaps #$o (its scope is unknown)"; return 1; fi
    [ "$migpar" = true ] && theirs=$(strip_mig_touches "$theirs")
    theirs=$(split_appends "$theirs" "$r")
    h=$(jq -r --arg re "$HOT_RE" '(.touches + .appends)[] | select(test($re))' <<<"$theirs" | head -1); [ -z "$h" ] || { OVERLAP_REASON="overlaps #$o (it touches shared file $h)"; return 1; }
    if [ "$migpar" != true ] && [ "$(jq -r .adds_migration <<<"$mine")" = true ] && [ "$(jq -r .adds_migration <<<"$theirs")" = true ]; then OVERLAP_REASON="overlaps #$o (both add migrations)"; return 1; fi
    h=$(scope_overlap "$mine" "$theirs"); [ -z "$h" ] || { OVERLAP_REASON="overlaps #$o on $h"; return 1; }
  done
  OVERLAP_REASON="disjoint from #$(printf '%s' "$others" | paste -sd, - | sed 's/,/, #/g')"
  return 0
}
# clone-level git, serialized per repo (two builds in one repo share $BASE/repos/<repo>: fetch and worktree add/remove
# take ref and worktree locks). Uses the caller's $clone (bash dynamic scope).
cgit() {
  local l i op age rc mine=false; l="$BASE/state/lock.clone.$(basename "$clone")"
  mkdir -p "$BASE/state"
  for ((i = 0; i < 240; i++)); do   # up to ~2 min; clone-level git takes seconds, so an older lock is stale
    if mkdir "$l" 2>/dev/null; then echo "$BASHPID" > "$l/owner"; mine=true; break; fi
    op=$(cat "$l/owner" 2>/dev/null)
    [ "$op" = "$BASHPID" ] && break   # re-entrant: this process already holds it
    age=$(( $(date +%s) - $(mtime_of "$l") ))
    if { [ -n "$op" ] && ! kill -0 "$op" 2>/dev/null; } || [ "$age" -gt 120 ]; then rm -rf "$l"; continue; fi
    sleep 0.5
  done
  git -C "$clone" "$@"; rc=$?
  [ "$mine" = true ] && rm -rf "$l"
  return $rc
}
reap_slots() {
  local s
  for s in "$BASE"/state/slots/*/; do
    [ -d "$s" ] || continue
    kill -0 "$(cat "$s/pid" 2>/dev/null || echo 0)" 2>/dev/null && continue
    [ -f "$s/done" ] || log warn reap "job died without finishing: $s (the issue is still labelled building)"
    rm -rf "$s"
  done
}

# ── one poll cycle ───────────────────────────────────────────────────────────
poll_cycle() {
  local max active repos=0 enabled=0 cands=0 would=0 skipped=0 picked_this_cycle=0
  local PERM_APPLIED='{}'
  max=$(cfgd .max_parallel_jobs 2); active=$(active_jobs)
  local r mset
  mset=$(managed_repos | tr '\n' ' ' | sed 's/ $//')   # log the managed repo set whenever it changes
  if [ "$mset" != "$(cat "$BASE/state/managed-repos.last" 2>/dev/null)" ]; then
    log info repos "managed repos ($(wc -w <<<"$mset" | tr -d ' ')): $mset"; printf '%s' "$mset" > "$BASE/state/managed-repos.last"
  fi
  while IFS= read -r r; do
    if [ -z "$r" ] || [ "$r" = null ]; then continue; fi
    REPO="$r"; ISSUE=""; repos=$((repos+1))
    if ! repo_enabled "$r"; then log_every "repo-skip-$r-$SKIP_REASON" 1800 info repo_skip "$SKIP_REASON"; continue; fi
    enabled=$((enabled+1))
    local pst
    pst=$(opencode_perm_report)
    PERM_APPLIED=$(jq -c --arg repo "$r" --argjson st "$pst" '. + {($repo):$st}' <<<"$PERM_APPLIED")
    if [ "$(active_jobs)" -lt "$max" ]; then verify_poll "$r"; fi
    local list
    list=$(gh issue list -R "$r" --state open --label plan:approved --limit 100 --json number,title,labels \
             --jq 'sort_by(.number)|.[]|{number,title,labels:[.labels[].name]}|@json' 2>/dev/null) \
      || { log warn poll "gh issue list failed"; continue; }
    local claimed_here="" row
    while IFS= read -r row; do
      [ -n "$row" ] || continue
      local n labels title lane nstate lanes_on
      n=$(jq -r .number <<<"$row"); labels=$(jq -c .labels <<<"$row"); title=$(jq -r .title <<<"$row")
      ISSUE="$n"
      if [ -n "$ONLY" ] && [ "$ONLY" != "$r#$n" ]; then continue; fi
      lanes_on=$(jq -r '[.[]|select(test("^lane:(deepseek|mac-agy|claude)$"))]|join(",")' <<<"$labels")
      case "$lanes_on" in
        "") lane="" ;;
        *,*) lane=ambiguous ;;
        *) lane="${lanes_on#lane:}" ;;
      esac
      [ -n "$lane" ] || continue          # no lane label yet: nothing to build
      cands=$((cands+1))
      if [ "$lane" = ambiguous ]; then log warn skip "multiple lane labels ($lanes_on): exactly one lane label allowed" "$(jq -cn --arg t "$title" '{title:$t}')"; skipped=$((skipped+1)); continue; fi
      if has_label "$labels" owner:interactive; then log info skip "owner:interactive present" "$(jq -cn --arg t "$title" '{title:$t}')"; skipped=$((skipped+1)); continue; fi
      if has_label "$labels" pipeline:hold; then log info skip "pipeline:hold present" "$(jq -cn --arg t "$title" '{title:$t}')"; skipped=$((skipped+1)); continue; fi
      nstate=$(jq -r --arg s "$STATE_LABELS" '[.[]|select(. as $l|($s|split(" "))|index($l))]|length' <<<"$labels")
      if [ "$nstate" != 1 ]; then log warn skip "$nstate work-state labels on the issue (exactly one of: $STATE_LABELS)"; skipped=$((skipped+1)); continue; fi
      if ! trust_check "$r" "$n" "$labels"; then
        log info skip "$SKIP_REASON" "$(jq -cn --arg t "$title" --arg l "$lane" '{title:$t,lane:$l}')"; skipped=$((skipped+1)); continue
      fi
      if ! deps_merged "$r"; then
        log_every "deps-$r-$n-$SKIP_REASON" 1800 info skip "$SKIP_REASON" "$(jq -cn --arg t "$title" --arg d "$PLAN_DEPENDS" '{title:$t,depends_on_pr:$d}')"; skipped=$((skipped+1)); continue
      fi
      if ! migration_order_ok "$r" "$n"; then
        log_every "migorder-$r-$n" 1800 info skip "$SKIP_REASON" "$(jq -cn --arg t "$title" '{title:$t}')"; skipped=$((skipped+1)); continue
      fi
      if ! resolve_lane "$lane" "$labels"; then
        log warn skip "$R_NOTE" "$(jq -cn --arg t "$title" '{title:$t}')"; skipped=$((skipped+1)); continue
      fi
      local slot_state="would_claim"
      if ! repo_slot_ok "$r" "$n" "$claimed_here"; then slot_state="queued_repo_busy"
      elif [ $((active + picked_this_cycle)) -ge "$max" ]; then slot_state="queued_no_free_slot"; fi
      local x
      x=$(jq -cn --arg t "$title" --arg rl "$lane" --arg l "$R_LANE" --arg m "$R_MODEL" \
            --arg at "$APPROVED_AT" --arg pid "$PLAN_ID" --arg sz "$PLAN_SIZE" --arg note "$R_NOTE" --arg tn "$TRUST_NOTES" --arg ss "$slot_state" \
            '{title:$t,requested_lane:$rl,lane:$l,model:$m,approved_at:$at,plan_comment:$pid,plan_size:$sz,note:$note,trust_notes:$tn,slot:$ss}')
      if [ "$DRY" != true ] && [ "$R_LANE" = deepseek ] && ! opencode_build_config >/dev/null; then
        log error permissions "$OPENCODE_PERM_ERROR"
        skipped=$((skipped+1)); continue
      fi
      if [ "$DRY" = true ]; then
        log info would_build "DRY RUN: would build #$n on $R_LANE ($R_MODEL)${R_NOTE:+; $R_NOTE} [$slot_state]" "$x"
        would=$((would+1))
        if [ "$slot_state" = would_claim ]; then claimed_here+=" $n"; picked_this_cycle=$((picked_this_cycle+1)); fi
      else
        if [ "$slot_state" != would_claim ]; then
          if [ "$slot_state" = queued_repo_busy ] && [ -n "$OVERLAP_REASON" ]; then log_every "overlap-$r-$n-$OVERLAP_REASON" 1800 info queued "#$n waits: $OVERLAP_REASON" "$x"
          else log info queued "#$n waits: $slot_state" "$x"; fi
          continue
        fi
        [ -n "$claimed_here$(repo_slot_issues "$r")" ] && log info overlap "#$n builds alongside other work in $r: $OVERLAP_REASON"
        log info claim "claiming #$n on $R_LANE ($R_MODEL)" "$x"
        mkdir -p "$BASE/state/touches"; meta_touches_json > "$(touches_file "$r" "$n")"
        claimed_here+=" $n"; picked_this_cycle=$((picked_this_cycle+1))
        ISSUE_LABELS="$labels"
        ( build_job "$r" "$n" "$R_LANE" "$R_MODEL" ) >> "$BASE/logs/jobs.out" 2>&1 &
        sleep 2
      fi
    done <<<"$list"
  done < <(managed_repos)
  REPO=""; ISSUE=""
  log info cycle_done "repos=$repos enabled=$enabled candidates=$cands would_build=$would skipped=$skipped active_jobs=$active" \
    "$(jq -cn --arg hl "$HB_LOCAL" --arg hr "$HB_REMOTE" --arg ds "$DS_KEY_PRESENT" --arg v "$VERSION" --argjson pa "$PERM_APPLIED" \
      '{heartbeat_local:$hl,heartbeat_remote:$hr,deepseek_key_present:($ds=="true"),permissions_applied:$pa,version:$v}')"
}

# ── live mode (needs dry_run: false + ARMED) ─────────────────────────────────
# ── opencode permissions (lanes.deepseek), from pipeline.config.yml builder_permissions ─
# OpenCode merges configs; later sources win (https://opencode.ai/docs/config/). OPENCODE_CONFIG sits
# before the project file, so a repo opencode.json could widen it. OPENCODE_CONFIG_CONTENT is the
# runtime override after project config and .opencode. OPENCODE_PERMISSION is the same permission
# value the file uses, merged last: the V1 `permission` object, or the V2 `permissions` array.
# OPENCODE_DISABLE_PROJECT_CONFIG skips the repo file.
# The file is one dialect, chosen from `opencode --version`. V1 (major < 2, or a version that cannot
# be read) is a `permission` object (last key wins): bash allow/deny patterns, edit limited to
# write paths, webfetch. It has no `permissions` key; OpenCode V1 rejects that with
# "V2 permissions are not supported by OpenCode V1". V2 (major >= 2) is `permissions` rules
# (last match wins) under `agents.build.permissions`, with no `permission` key.
# Hard denies (gh, any git push including to main, rm -rf, git reset --hard, git clean, sudo, curl,
# wget, ssh, scp) are appended last so a repo regex cannot re-allow them. Web fetch stays denied
# unless builder_permissions.webfetch says so. Missing or unparseable permissions: the run does not start.
OPENCODE_PERM_ERROR=""
OC_WRITE_N=0
OC_SHELL_N=0
OC_WEBFETCH=false
OC_PERM_DIALECT=""

oc_split_bar() { # $1 inner text -> OC_ALTS, split on | at paren depth 0
  local s="$1" i c depth=0 cur=""
  OC_ALTS=()
  local n=${#s}
  for ((i=0; i<n; i++)); do
    c=${s:i:1}
    if [ "$c" = '(' ]; then depth=$((depth+1)); cur+="$c"
    elif [ "$c" = ')' ]; then depth=$((depth-1)); cur+="$c"
    elif [ "$c" = '|' ] && [ "$depth" -eq 0 ]; then OC_ALTS+=("$cur"); cur=""
    else cur+="$c"; fi
  done
  OC_ALTS+=("$cur")
  [ "$depth" -eq 0 ] || { OC_ERR="unbalanced parentheses"; return 1; }
}

oc_expand() { # $1 regex body (groups still present) -> appends leaves to OC_LEAF
  local s="$1" i c depth=0 start=-1
  local n=${#s}
  [ ${#OC_LEAF[@]} -le 64 ] || { OC_ERR="expands past 64 patterns"; return 1; }
  for ((i=0; i<n; i++)); do
    c=${s:i:1}
    if [ "$c" = '(' ]; then
      [ "$depth" -eq 0 ] && start=$i
      depth=$((depth+1))
    elif [ "$c" = ')' ]; then
      depth=$((depth-1))
      if [ "$depth" -eq 0 ]; then
        local pre="${s:0:start}" inner="${s:start+1:i-start-1}" post="${s:i+1}"
        [ "${post:0:1}" = '?' ] && { OC_ERR="unsupported quantifier"; return 1; }
        oc_split_bar "$inner" || return 1
        local -a alts=("${OC_ALTS[@]}")
        local a
        for a in "${alts[@]}"; do
          [ "${a:0:2}" = "?:" ] && a="${a:2}"
          oc_expand "${pre}${a}${post}" || return 1
        done
        return 0
      fi
      [ "$depth" -ge 0 ] || { OC_ERR="unbalanced )"; return 1; }
    fi
  done
  [ "$depth" -eq 0 ] || { OC_ERR="unbalanced ("; return 1; }
  # tr, not ${var//class/}: a slash inside ${//} ends the pattern and would accept junk.
  local junk
  junk=$(printf '%s' "$s" | tr -d '[:alnum:][:space:]._:/ *@=+-')
  if [ -n "$junk" ]; then OC_ERR="leftover regex syntax"; return 1; fi
  OC_LEAF+=("$s")
}

# Package management for every opencode build, on top of the repo's own builder_permissions.commands.
# Named forms only (opencode `*` globs): add/update/remove/install for npm, pnpm and yarn, workspace-targeted add/update/remove,
# and Playwright's chromium install. Publish, global installs, dlx/pnpx and deploy stay denied (hard_bash below + opencode_blocked_allow).
# Disabled by config package_policy.enabled: false, or per repo by builder_permissions.packages: false.
PKG_CMDS=(
  "npm install" "npm install *" "npm i" "npm i *" "npm ci" "npm ci *" "npm update" "npm update *" "npm up *" "npm uninstall *"
  "npm remove *" "npm rm *" "npm dedupe" "npm ls *" "npm outdated" "npm outdated *"
  "pnpm install" "pnpm install *" "pnpm i" "pnpm i *" "pnpm add *" "pnpm update" "pnpm update *" "pnpm up *" "pnpm remove *"
  "pnpm rm *" "pnpm uninstall *" "pnpm dedupe" "pnpm ls *" "pnpm outdated *"
  "pnpm --filter * add *" "pnpm --filter * remove *" "pnpm --filter * update *" "pnpm --filter * install" "pnpm -F * add *"
  "pnpm -F * remove *" "pnpm -F * update *" "pnpm --dir * add *" "pnpm --dir * remove *" "pnpm --dir * update *" "pnpm --dir * install"
  "pnpm --dir * install *" "pnpm -C * add *" "pnpm -C * remove *" "pnpm -C * update *" "pnpm -C * install" "pnpm -C * install *"
  "yarn" "yarn install" "yarn install *" "yarn add *" "yarn remove *" "yarn upgrade" "yarn upgrade *" "yarn up *" "yarn dedupe"
  "yarn workspace * add *" "yarn workspace * remove *"
  "npx playwright install chromium" "npx playwright install chromium *" "pnpm exec playwright install chromium"
  "pnpm exec playwright install chromium *"
  "yarn playwright install chromium" "yarn playwright install chromium *"
)

opencode_reject_broad() { # $1 pattern
  case "$1" in
    '*'|'* '*|git\ \*|pnpm\ \*|npm\ \*|npx\ \*|bash\ \*|sh\ \*|node\ \*|python\ \*|python3\ \*)
      OPENCODE_PERM_ERROR="builder_permissions.commands pattern is too broad ($1): opencode run not started"
      return 1 ;;
  esac
  return 0
}

opencode_blocked_allow() { # $1 pattern: hard-denied commands are never allowlisted
  case "$1" in
    gh|gh\ *|git\ push|git\ push\ *|git\ reset\ --hard|git\ reset\ --hard\ *|git\ clean|git\ clean\ *|rm|rm\ *|sudo|sudo\ *|curl|curl\ *|wget|wget\ *|ssh|ssh\ *|scp|scp\ *|fly|fly\ *|flyctl|flyctl\ *|wrangler|wrangler\ *|npx\ wrangler*|npm\ run\ deploy*|npm\ publish*|pnpm\ publish*|pnpm\ deploy*|pnpm\ dlx*|pnpx*|psql|psql\ *|*prod-migrate*) return 0 ;;
  esac
  return 1
}

opencode_expand_command() { # $1 builder_permissions.commands entry -> appends patterns to OC_PATS (same shell)
  local raw="$1" re opt=0
  raw="${raw#"${raw%%[![:space:]]*}"}"; raw="${raw%"${raw##*[![:space:]]}"}"
  [ -n "$raw" ] && [ "$raw" != null ] || { OPENCODE_PERM_ERROR="builder_permissions.commands has an empty entry: opencode run not started"; return 1; }
  if [ "${#raw}" -gt 500 ]; then OPENCODE_PERM_ERROR="builder_permissions.commands entry is too long: opencode run not started"; return 1; fi
  if [ "${raw#regex:}" != "$raw" ]; then
    re="${raw#regex:}"
    re="${re#"${re%%[![:space:]]*}"}"
    re="${re#^}"; re="${re%$}"
    local suf_sp='( .*)?' suf_plus='( .+)?' suf_any='(.*)?'
    if [ "${re%"$suf_sp"}" != "$re" ]; then re="${re%"$suf_sp"}"; opt=1
    elif [ "${re%"$suf_plus"}" != "$re" ]; then re="${re%"$suf_plus"}"; opt=1
    elif [ "${re%"$suf_any"}" != "$re" ]; then re="${re%"$suf_any"}"; opt=1
    fi
    re=$(printf '%s' "$re" | sed -E 's/\\\././g; s/\.\+/*/g; s/\.\*/*/g; s/\[[^]]+\][+*]/*/g') || {
      OPENCODE_PERM_ERROR="builder_permissions.commands regex is unparseable: ${raw:0:180}: opencode run not started"; return 1; }
    OC_LEAF=(); OC_ERR=""
    oc_expand "$re" || { OPENCODE_PERM_ERROR="builder_permissions.commands regex is unparseable (${OC_ERR}): ${raw:0:180}: opencode run not started"; return 1; }
    [ ${#OC_LEAF[@]} -gt 0 ] || { OPENCODE_PERM_ERROR="builder_permissions.commands regex expanded to nothing: ${raw:0:180}: opencode run not started"; return 1; }
    [ ${#OC_LEAF[@]} -le 64 ] || { OPENCODE_PERM_ERROR="builder_permissions.commands regex expands too wide: ${raw:0:180}: opencode run not started"; return 1; }
    local leaf
    for leaf in "${OC_LEAF[@]}"; do
      leaf="${leaf#"${leaf%%[![:space:]]*}"}"; leaf="${leaf%"${leaf##*[![:space:]]}"}"
      [ -n "$leaf" ] || { OPENCODE_PERM_ERROR="builder_permissions.commands regex expanded to an empty command: opencode run not started"; return 1; }
      opencode_reject_broad "$leaf" || return 1
      OC_PATS+=("$leaf")
      if [ "$opt" = 1 ] && [ "${leaf%\*}" = "$leaf" ]; then
        opencode_reject_broad "$leaf *" || return 1
        OC_PATS+=("$leaf *")
      fi
    done
  else
    local junk
    junk=$(printf '%s' "$raw" | tr -d '[:alnum:][:space:]._:/ *@=+?-')
    if [ -n "$junk" ]; then
      OPENCODE_PERM_ERROR="builder_permissions.commands entry is unparseable (prefix regexes with regex:): ${raw:0:180}: opencode run not started"
      return 1
    fi
    opencode_reject_broad "$raw" || return 1
    OC_PATS+=("$raw")
    if [ "${raw% \*}" = "$raw" ] && [ "${raw%\*}" = "$raw" ]; then OC_PATS+=("$raw *"); fi
  fi
}

opencode_write_pattern() { # $1 write_paths entry -> appends edit patterns to OC_PATS (same shell)
  local p="$1"
  [ -n "$p" ] && [ "$p" != null ] || { OPENCODE_PERM_ERROR="builder_permissions.write_paths has an empty entry: opencode run not started"; return 1; }
  case "$p" in
    *..*|~*|/*)
      OPENCODE_PERM_ERROR="builder_permissions.write_paths entry escapes the worktree ($p): opencode run not started"
      return 1 ;;
  esac
  local junk
  junk=$(printf '%s' "$p" | tr -d '[:alnum:]._:/*?-')
  if [ -n "$junk" ]; then
    OPENCODE_PERM_ERROR="builder_permissions.write_paths entry is unparseable ($p): opencode run not started"
    return 1
  fi
  if [[ "$p" == *'*'* || "$p" == *'?'* ]]; then OC_PATS+=("$p"); return 0; fi
  if [[ "$p" == */ ]]; then
    p="${p%/}"
    [ -n "$p" ] || { OPENCODE_PERM_ERROR="builder_permissions.write_paths entry is unparseable: opencode run not started"; return 1; }
    OC_PATS+=("$p/**" "$p/*")
    return 0
  fi
  OC_PATS+=("$p")
}

oc_yq_kind() { # $1 expression. prints null|object|array|bool|string. Accepts mikefarah tags (!!map) and jq types.
  local t
  t=$(yq -r "($1) | type" "$REPO_CFG_FILE" 2>/dev/null) || return 1
  case "$t" in
    '!!null'|null) echo null ;;
    '!!map'|object) echo object ;;
    '!!seq'|array) echo array ;;
    '!!bool'|boolean) echo bool ;;
    '!!str'|string) echo string ;;
    *) echo "$t" ;;
  esac
}

OPENCODE_BIN_RESOLVED=""
opencode_resolve_bin() { # sets OPENCODE_BIN_RESOLVED: the one opencode file both the --version probe and the spawn use.
  local b="$OPENCODE_BIN"
  case "$b" in
    */*) ;;
    *) b=$(PATH="$AGENT_PATH"; command -v -- "$b" 2>/dev/null) || b="" ;;   # same lookup env -i PATH=$AGENT_PATH does
  esac
  if [ -n "$b" ] && [ -x "$b" ]; then OPENCODE_BIN_RESOLVED="$b"; return 0; fi
  OPENCODE_BIN_RESOLVED=""; return 1
}

opencode_supports_standalone() { # rc 0 when `<bin> run --help` lists --standalone (OpenCode 2.x private server)
  [ -n "$OPENCODE_BIN_RESOLVED" ] || return 1
  "$OPENCODE_BIN_RESOLVED" run --help 2>&1 | grep -q -- '--standalone'
}

opencode_perm_dialect() { # prints 1 or 2 from `opencode --version`. Unreadable output is V1 (V1 rejects V2).
  local ver tok major
  [ -n "$OPENCODE_BIN_RESOLVED" ] || opencode_resolve_bin || { printf '%s\n' 1; return 0; }
  ver=$("$OPENCODE_BIN_RESOLVED" --version 2>/dev/null) || { printf '%s\n' 1; return 0; }
  tok=$(printf '%s\n' "$ver" | grep -oE '[0-9]+\.[0-9]+') || tok=""
  tok=${tok%%$'\n'*}
  major=${tok%%.*}
  if [ -n "$major" ] && [ "$major" -ge 2 ] 2>/dev/null; then printf '%s\n' 2; else printf '%s\n' 1; fi
}

opencode_config_matches_dialect() { # $1 opencode.json. rc 0 when the file is only the selected dialect.
  local f="$1"
  if [ "${OC_PERM_DIALECT:-1}" = 2 ]; then
    jq -e 'type=="object" and has("permissions") and (has("permission")|not) and (has("agent")|not)
      and (.agents.build.permissions==.permissions) and (.permissions|type=="array")' "$f" >/dev/null
  else
    jq -e 'type=="object" and has("permission") and (has("permissions")|not) and (has("agents")|not)
      and (.agent.build.permission==.permission) and (.permission.bash|type=="object")
      and (.permission.edit|type=="object") and (.permission|has("webfetch"))' "$f" >/dev/null
  fi
}

opencode_permission_payload() { # $1 opencode.json. prints the JSON OPENCODE_PERMISSION must equal.
  local f="$1" key
  if [ "${OC_PERM_DIALECT:-1}" = 2 ]; then key=permissions; else key=permission; fi
  jq -ce --arg key "$key" '.[$key]' "$f"
}

opencode_build_config() { # JSON on stdout. rc 1 and OPENCODE_PERM_ERROR set on fail-closed.
  local typ ct wt wf shell_json edit_json fetch_json
  OPENCODE_PERM_ERROR=""; OC_WRITE_N=0; OC_SHELL_N=0; OC_WEBFETCH=false; OC_FETCH_KEY=""; OC_PERM_DIALECT=""
  [ -n "${REPO_CFG_FILE:-}" ] && [ -f "$REPO_CFG_FILE" ] || {
    OPENCODE_PERM_ERROR="builder_permissions missing: no pipeline.config.yml loaded for ${REPO:-the repo}: opencode run not started"
    return 1; }
  typ=$(oc_yq_kind '.builder_permissions') || {
    OPENCODE_PERM_ERROR="builder_permissions unparseable: pipeline.config.yml is not valid YAML for ${REPO:-the repo}: opencode run not started"
    return 1; }
  if [ "$typ" = null ]; then
    OPENCODE_PERM_ERROR="builder_permissions missing from pipeline.config.yml for ${REPO:-the repo}: opencode run not started"
    return 1
  fi
  if [ "$typ" != object ]; then
    OPENCODE_PERM_ERROR="builder_permissions is unparseable (want a mapping, got $typ) for ${REPO:-the repo}: opencode run not started"
    return 1
  fi
  ct=$(oc_yq_kind '.builder_permissions.commands') || ct=error
  if [ "$ct" = null ]; then
    OPENCODE_PERM_ERROR="builder_permissions.commands is missing from pipeline.config.yml for ${REPO:-the repo}: opencode run not started"
    return 1
  fi
  if [ "$ct" != array ]; then
    OPENCODE_PERM_ERROR="builder_permissions.commands is unparseable (want a list, got $ct) for ${REPO:-the repo}: opencode run not started"
    return 1
  fi
  wt=$(oc_yq_kind '.builder_permissions.write_paths') || wt=error
  if [ "$wt" = null ]; then
    OPENCODE_PERM_ERROR="builder_permissions.write_paths is missing from pipeline.config.yml for ${REPO:-the repo}: opencode run not started"
    return 1
  fi
  if [ "$wt" != array ]; then
    OPENCODE_PERM_ERROR="builder_permissions.write_paths is unparseable (want a list, got $wt) for ${REPO:-the repo}: opencode run not started"
    return 1
  fi
  if yq -e '.builder_permissions | has("webfetch")' "$REPO_CFG_FILE" >/dev/null 2>&1; then OC_FETCH_KEY=webfetch
  elif yq -e '.builder_permissions | has("web_fetch")' "$REPO_CFG_FILE" >/dev/null 2>&1; then OC_FETCH_KEY=web_fetch
  fi
  if [ -z "$OC_FETCH_KEY" ]; then wf=absent
  else
    local fk rawb
    fk=$(oc_yq_kind ".builder_permissions.$OC_FETCH_KEY") || fk=error
    case "$fk" in
      bool)
        rawb=$(yq -r ".builder_permissions.$OC_FETCH_KEY" "$REPO_CFG_FILE" 2>/dev/null) || rawb=bad
        case "$rawb" in true|false) wf=$rawb ;; *) wf=bad ;; esac ;;
      array) wf=array ;;
      *) wf=bad ;;
    esac
  fi
  case "$wf" in
    absent|false) OC_WEBFETCH=false ;;
    true) OC_WEBFETCH=true ;;
    array) OC_WEBFETCH=true ;;
    *) OPENCODE_PERM_ERROR="builder_permissions.webfetch is unparseable (want true, false, or a list of URL patterns) for ${REPO:-the repo}: opencode run not started"; return 1 ;;
  esac
  local -a cmds=() paths=() pats=() fetches=() shell_pats=() edit_pats=()
  local line p one
  mapfile -t cmds < <(yq -r '.builder_permissions.commands[]' "$REPO_CFG_FILE" 2>/dev/null) || {
    OPENCODE_PERM_ERROR="builder_permissions.commands is unparseable for ${REPO:-the repo}: opencode run not started"; return 1; }
  mapfile -t paths < <(yq -r '.builder_permissions.write_paths[]' "$REPO_CFG_FILE" 2>/dev/null) || {
    OPENCODE_PERM_ERROR="builder_permissions.write_paths is unparseable for ${REPO:-the repo}: opencode run not started"; return 1; }
  [ ${#cmds[@]} -gt 0 ] || { OPENCODE_PERM_ERROR="builder_permissions.commands is empty for ${REPO:-the repo}: opencode run not started"; return 1; }
  [ ${#paths[@]} -gt 0 ] || { OPENCODE_PERM_ERROR="builder_permissions.write_paths is empty for ${REPO:-the repo}: opencode run not started"; return 1; }
  for line in "${cmds[@]}"; do
    OC_PATS=()
    opencode_expand_command "$line" || return 1
    for one in "${OC_PATS[@]}"; do opencode_blocked_allow "$one" && continue; shell_pats+=("$one"); done
  done
  for p in "${paths[@]}"; do
    OC_PATS=()
    opencode_write_pattern "$p" || return 1
    for one in "${OC_PATS[@]}"; do edit_pats+=("$one"); done
  done
  [ ${#shell_pats[@]} -gt 0 ] || { OPENCODE_PERM_ERROR="builder_permissions.commands allow nothing after hard denies (gh, git push, rm -rf, curl, ...) for ${REPO:-the repo}: opencode run not started"; return 1; }
  [ ${#edit_pats[@]} -gt 0 ] || { OPENCODE_PERM_ERROR="builder_permissions.write_paths allow nothing inside the worktree for ${REPO:-the repo}: opencode run not started"; return 1; }
  # package-management forms come after the "allows nothing" check, so a repo whose own commands are all hard-denied still fails closed.
  if package_policy_enabled && [ "$(yq -r '.builder_permissions.packages' "$REPO_CFG_FILE" 2>/dev/null)" != false ]; then
    for one in "${PKG_CMDS[@]}"; do opencode_blocked_allow "$one" && continue; shell_pats+=("$one"); done
  fi
  if [ "$wf" = array ]; then
    mapfile -t fetches < <(yq -r ".builder_permissions.${OC_FETCH_KEY}[]" "$REPO_CFG_FILE" 2>/dev/null) || {
      OPENCODE_PERM_ERROR="builder_permissions.webfetch list is unparseable for ${REPO:-the repo}: opencode run not started"; return 1; }
    [ ${#fetches[@]} -gt 0 ] || { OPENCODE_PERM_ERROR="builder_permissions.webfetch list is empty for ${REPO:-the repo}: opencode run not started"; return 1; }
    for one in "${fetches[@]}"; do
      case "$one" in
        https://*|http://*|\*) ;;
        *) OPENCODE_PERM_ERROR="builder_permissions.webfetch entry is unparseable ($one): opencode run not started"; return 1 ;;
      esac
    done
  fi
  # de-dupe, keep order
  local -a shell_u=() edit_u=()
  local -A seen=()
  for one in "${shell_pats[@]}"; do [ -n "${seen[$one]:-}" ] && continue; seen[$one]=1; shell_u+=("$one"); done
  seen=()
  for one in "${edit_pats[@]}"; do [ -n "${seen[$one]:-}" ] && continue; seen[$one]=1; edit_u+=("$one"); done
  OC_SHELL_N=${#shell_u[@]}
  OC_WRITE_N=${#edit_u[@]}
  shell_json=$(printf '%s\n' "${shell_u[@]}" | jq -R . | jq -sc .)
  edit_json=$(printf '%s\n' "${edit_u[@]}" | jq -R . | jq -sc .)
  local webmode=none
  if [ "$wf" = true ]; then fetch_json='["*"]'; webmode=all
  elif [ "$wf" = array ]; then fetch_json=$(printf '%s\n' "${fetches[@]}" | jq -R . | jq -sc .); webmode=list
  else fetch_json='[]'; webmode=none; fi
  opencode_resolve_bin || true   # unresolved: dialect falls back to V1 and the spawn refuses to start
  OC_PERM_DIALECT=$(opencode_perm_dialect)
  jq -n --argjson shell "$shell_json" --argjson edit "$edit_json" --argjson fetch "$fetch_json" --arg webmode "$webmode" --arg dialect "$OC_PERM_DIALECT" '
    def hard_bash: [
      "gh","gh *","gh pr merge","gh pr merge *","git -C *","git -c *","git remote","git remote *",
      "wrangler","wrangler *","npx wrangler*","fly","fly *","flyctl","flyctl *",
      "git push","git push *","git push * main","git push * main *","git push * master","git push * master *",
      "git push origin main","git push origin main *","git push origin master","git push origin master *",
      "git push --force","git push --force *","git push -f","git push -f *",
      "rm -rf","rm -rf *","rm -fr","rm -fr *",
      "git reset --hard","git reset --hard *","git clean","git clean *","git clean -fd","git clean -fd *","git clean -fdx","git clean -fdx *",
      "sudo","sudo *","curl","curl *","wget","wget *","ssh","ssh *","scp","scp *",
      "npm publish","npm publish *","pnpm publish","pnpm publish *","yarn publish","yarn publish *","yarn npm publish","yarn npm publish *",
      "npm install -g *","npm i -g *","npm install --global *","npm i --global *","npm add -g *","pnpm add -g *","pnpm add --global *",
      "yarn global *","yarn add -g *","yarn add --global *","pnpm dlx *","pnpx *","yarn dlx *","npm exec *","pnpm exec wrangler *",
      "pnpm deploy","pnpm deploy *","pnpm run deploy*","npm run deploy*","yarn deploy*","yarn run deploy*",
      "* exec curl*","* exec wget*","* exec ssh*","* exec scp*","* exec nc *","* exec node*","* exec sh *","* exec bash *","* exec zsh *",
      "* exec python*","* exec cat *","* exec env*","* node -e *","* node --eval *","* node -p *"
    ];
    def secret_edit: ["**/.env","**/.env.*",".env",".env.*","**/.dev.vars","**/.dev.vars.*",".dev.vars",".dev.vars.*",".git/**","**/.netrc"];
    def escape_edit: ["*..*","..","../*","../**"];
    def obj($keys; $effect): reduce $keys[] as $k ({}; .[$k]=$effect);
    def rules($action; $keys; $effect): [$keys[] | {action:$action, resource:., effect:$effect}];
    (if $webmode=="none" then "deny" elif $webmode=="all" then "allow" else ({"*":"deny"} + obj($fetch; "allow")) end) as $web |
    ({
      "*": "deny",
      read: ({"*":"allow"} + obj(secret_edit; "deny")),
      glob: "allow",
      grep: "allow",
      list: "allow",
      edit: ({"*":"deny"} + obj($edit; "allow") + obj(secret_edit; "deny") + obj(escape_edit; "deny")),
      bash: ({"*":"deny"} + obj($shell; "allow") + obj(hard_bash; "deny")),
      external_directory: "deny",
      webfetch: $web,
      websearch: "deny",
      task: "deny",
      skill: "deny",
      question: "deny"
    }) as $perm |
    (
      [{action:"*", resource:"*", effect:"deny"}]
      + [{action:"read", resource:"*", effect:"allow"}, {action:"glob", resource:"*", effect:"allow"}, {action:"grep", resource:"*", effect:"allow"}, {action:"list", resource:"*", effect:"allow"}]
      + rules("edit"; $edit; "allow")
      + rules("shell"; $shell; "allow") + rules("bash"; $shell; "allow")
      + rules("edit"; secret_edit; "deny") + rules("edit"; escape_edit; "deny") + rules("read"; secret_edit; "deny")
      + rules("shell"; hard_bash; "deny") + rules("bash"; hard_bash; "deny")
      + [{action:"external_directory", resource:"*", effect:"deny"}, {action:"websearch", resource:"*", effect:"deny"}, {action:"task", resource:"*", effect:"deny"}, {action:"skill", resource:"*", effect:"deny"}, {action:"question", resource:"*", effect:"deny"}]
      + (if $webmode=="none" then [{action:"webfetch", resource:"*", effect:"deny"}]
         elif $webmode=="all" then [{action:"webfetch", resource:"*", effect:"allow"}]
         else ([{action:"webfetch", resource:"*", effect:"deny"}] + rules("webfetch"; $fetch; "allow")) end)
    ) as $rules |
    if $dialect=="2" then
      {"$schema":"https://opencode.ai/config.json", permissions:$rules, agents:{build:{permissions:$rules}}}
    else
      {"$schema":"https://opencode.ai/config.json", permission:$perm, agent:{build:{permission:$perm}}}
    end
  '
}

opencode_perm_report() { # one JSON object: status ok|missing|unparseable, for the cycle heartbeat
  local err st
  if opencode_build_config >/dev/null; then
    jq -cn --argjson w "$OC_WRITE_N" --argjson s "$OC_SHELL_N" --argjson f "$OC_WEBFETCH" \
      '{status:"ok",write_paths:$w,shell_allows:$s,webfetch:$f}'
    return 0
  fi
  err=$OPENCODE_PERM_ERROR
  case "$err" in
    *" is missing"*|*"missing from"*|*"builder_permissions missing:"*) st=missing ;;
    *) st=unparseable ;;
  esac
  jq -cn --arg st "$st" --arg e "$err" '{status:$st,error:$e}'
}

AGY_SETTINGS="${AGY_SETTINGS:-$HOME/.gemini/antigravity-cli/settings.json}"
# Headless agy ends the review on the first denied action, so the first attempt gets the rules, not just the retry.
AGY_VERIFY_NOTE=$'\n\n## How to review (headless)\nUse only your file tools (read files, list folders, view images) inside this folder. Do not run any terminal command and do not start subagents: a denied action ends the review with no verdict. End with the JSON object.'

agy_command_block() { # stdout: the prompt section listing the only shell commands headless agy may run
  local allow repo
  allow=$(jq -r '.permissions.allow[]? | select(startswith("command(")) | sub("^command\\(";"") | sub("\\)$";"")' "$AGY_SETTINGS" 2>/dev/null | sort -u | tr '\n' ' ')
  repo=$(repo_cfg '.builder_permissions.commands[]?' 2>/dev/null | sed -E 's/^regex://' | grep -v '^null$' || true)
  echo
  echo "## Shell commands (read this before running anything)"
  echo "You are running headless. Only these programs may be run as shell commands: ${allow:-(none)}."
  if [ -n "$repo" ]; then
    echo "In this repo, use them only in these forms (regexes):"
    printf '%s\n' "$repo" | sed 's/^/- /'
  fi
  if package_policy_enabled && [ "$(repo_cfg .builder_permissions.packages)" != false ]; then
    echo "Package changes are allowed: you may add, upgrade and remove packages and update the lockfile the repo already uses (\`npm install <pkg>\`, \`npm update\`, \`pnpm add\`, \`pnpm --filter <name> add\`, \`yarn add\`), run the app's build and tests, and \`npx playwright install chromium\`. Your terminal sandbox can reach only the package registries (npmjs.org, yarnpkg.com) and Playwright's browser downloads; any other host is refused. Never publish, never install globally (\`-g\`), never use \`pnpm dlx\`, \`pnpx\` or \`npx\` to run a package you have not added to the repo, and keep the lockfile in the same package manager the repo already uses."
  fi
  echo "Any other command (for example \`which\`, \`python3\`, \`flutter --version\`, \`fvm\`, \`curl\`) is auto-denied, and a denied command immediately ends your session with nothing saved. The same goes for reading or editing any file outside this repository (only the Flutter SDK under ~/fvm and ~/.pub-cache may be read). Use your file tools to read and edit inside the repository. If you can't verify something with the allowed commands, say so in .pipeline/result.md and finish the work anyway."
}

# Agent attribution: every commit a job makes carries Agent/Built-by/Model trailers, and its PR is labelled agent-built.
# Each job gets $RUN/hooks, git hook wrappers passed as core.hooksPath through GIT_CONFIG_*. The wrapper adds the
# trailers, then runs the repo's own hook, so existing hooks (husky and so on) keep working.
AGENT_LABEL="agent-built"
AGENT_LABEL_COLOR="BFD4F2"
AGENT_LABEL_DESC="Built by an AI agent through tars-runner"
AGENT_HOOK_NAMES="applypatch-msg pre-applypatch post-applypatch pre-commit pre-merge-commit prepare-commit-msg commit-msg post-commit pre-rebase post-checkout post-merge pre-push post-rewrite reference-transaction pre-auto-gc push-to-checkout sendemail-validate post-index-change"
attribution_setup() { # $1 lane $2 model: writes $RUN/hooks and exports the git env for runner-side commits
  local d="$RUN/hooks" h
  mkdir -p "$d" || return 0
  cat > "$d/_chain" <<'EOS'
#!/bin/sh
# tars-runner attribution wrapper: adds Agent/Built-by/Model trailers, then runs the repo's own hook without credentials.
name=$(basename "$0")
if [ "$name" = prepare-commit-msg ] && [ -n "${1:-}" ] && [ -f "$1" ]; then
  git interpret-trailers --in-place --if-exists replace --if-missing add \
    --trailer "Agent: TARS" --trailer "Built-by: tars-runner/${TARS_AGENT_LANE:-unknown}" \
    --trailer "Model: ${TARS_AGENT_MODEL:-unknown}" "$1" >/dev/null 2>&1 || true
fi
orig=$(env -u GIT_CONFIG_COUNT -u GIT_CONFIG_KEY_0 -u GIT_CONFIG_VALUE_0 git config --get core.hooksPath 2>/dev/null)
if [ -n "$orig" ]; then
  case "$orig" in /*) ;; "~"/*) orig="$HOME/${orig#\~/}" ;; *) orig="$(git rev-parse --show-toplevel 2>/dev/null)/$orig" ;; esac
else
  orig=$(git rev-parse --git-common-dir 2>/dev/null)/hooks
  case "$orig" in /*) ;; *) orig="$PWD/$orig" ;; esac
fi
unset GITHUB_TOKEN GH_TOKEN ANTHROPIC_API_KEY DEEPSEEK_API_KEY
[ -x "$orig/$name" ] && exec "$orig/$name" "$@"
exit 0
EOS
  chmod 755 "$d/_chain"
  for h in $AGENT_HOOK_NAMES; do ln -sf _chain "$d/$h"; done
  export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0="$d"
  export TARS_AGENT_LANE="$1" TARS_AGENT_MODEL="$2"
  AGENT_HOOKS_DIR="$d"
}
attribution_env() { # $1 lane $2 model -> AENV: the same git env for an env -i builder process
  AENV=()
  [ -n "${AGENT_HOOKS_DIR:-}" ] || return 0
  AENV=(GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath "GIT_CONFIG_VALUE_0=$AGENT_HOOKS_DIR"
        "TARS_AGENT_LANE=$1" "TARS_AGENT_MODEL=$2")
}
attribution_check() { # before a push: log branch commits (not on the default branch) that carry no Agent: trailer
  local base n
  base="origin/${REPO_DEFAULT:-main}"
  n=$(git -C "$WT" log --format='%H%x00%(trailers:key=Agent,valueonly)%x01' "$base..HEAD" 2>/dev/null \
        | tr -d '\n' | tr '\001' '\n' | awk -F'\0' 'NF && $2=="" {c++} END {print c+0}')
  [ "${n:-0}" = 0 ] && return 0
  log warn attribution "$n commit(s) on $BRANCH have no Agent: trailer (pushed as-is; history is never rewritten)"
  stage attribution_gap "$(jq -cn --argjson n "$n" '{commits_without_agent_trailer:$n}')"
  return 0
}
label_agent_built() { # $1 pr: label-add only; creates the label if the repo lacks it
  gh label create "$AGENT_LABEL" -R "$REPO" --color "$AGENT_LABEL_COLOR" --description "$AGENT_LABEL_DESC" >/dev/null 2>&1 || true
  gh pr edit "$1" -R "$REPO" --add-label "$AGENT_LABEL" >/dev/null 2>&1 \
    || log warn attribution "could not add label $AGENT_LABEL to PR #$1"
}

agy_effort_args() { # $1 model $2 effort -> stdout: "--effort <e>" or nothing: agy rejects --effort when
  # the model slug already ends in an effort (gemini-4-neon-high).
  local model="$1" effort="${2:-}"
  [ -n "$effort" ] && [ "$effort" != null ] || return 0
  case "$model" in *-low|*-medium|*-high|*-xhigh|*-max) return 0 ;; esac
  printf -- '--effort %s' "$effort"
}

run_agent() { # $1 lane $2 model -> sets RESULT
  local lane="$1" model="$2" t effort rc
  t=$(repo_cfg '.limits.build_timeout_min'); [ "$t" != null ] && [ -n "$t" ] || t=45
  effort=$(repo_cfg '.lanes.builder["mac-agy"].effort'); [ "$effort" != null ] && [ -n "$effort" ] || effort=$(cfgd '.lanes["mac-agy"].effort' medium)
  if denied_model "$model" && [ "$MODEL_OK" != true ]; then RESULT=error; log error model "denied model $model"; return; fi
  cd "$WT" || { RESULT=error; return; }
  if [ "$lane" = claude ]; then
    t=$(cfgd .lanes.claude.timeout_min 180)
    spawn_claude "$model" "$t" "$(cfgd .lanes.claude.max_turns 300)"
    rc=$?
  elif [ "$lane" = mac-agy ]; then
    attribution_env "$lane" "$model"
    env -i HOME="$HOME" USER="$USER" PATH="$AGENT_PATH" LANG=en_US.UTF-8 TMPDIR="${TMPDIR:-/tmp}" ${AENV[@]+"${AENV[@]}"} \
      "$TIMEOUT_BIN" --kill-after=60s "${t}m" agy -p "$(cat "$RUN/prompt.md"; agy_command_block)" --model "$model" $(agy_effort_args "$model" "$effort") \
      --output-format stream-json --print-timeout "$((t*60-120))s" < /dev/null > "$RUN/agent.jsonl" 2> "$RUN/agent.stderr"
    rc=$?
  else
    if ! opencode_build_config > "$RUN/opencode.json"; then
      RESULT=error
      log error permissions "$OPENCODE_PERM_ERROR"
      return
    fi
    # The key is read here, at spawn time, and passed only to this opencode process. Never logged.
    local dskey="" key_present=false oc_perm
    dskey=$(ds_key)
    [ -n "$dskey" ] && key_present=true
    [ -n "$OC_PERM_DIALECT" ] || OC_PERM_DIALECT=1
    if ! opencode_config_matches_dialect "$RUN/opencode.json"; then
      RESULT=error
      log error permissions "opencode permission config does not match OpenCode V${OC_PERM_DIALECT}: opencode run not started"
      return
    fi
    oc_perm=$(opencode_permission_payload "$RUN/opencode.json") || {
      RESULT=error
      log error permissions "opencode permission config is unparseable: opencode run not started"
      return
    }
    if [ -z "$OPENCODE_BIN_RESOLVED" ]; then
      RESULT=error
      log error permissions "opencode ($OPENCODE_BIN) not found on the agent PATH: opencode run not started"
      return
    fi
    # OpenCode 2.x: without --standalone, `run` uses the shared background service, which ignores this
    # run's permission config. No --standalone in this binary's help: do not start.
    local -a oc_flags=()
    if [ "$OC_PERM_DIALECT" = 2 ]; then
      if ! opencode_supports_standalone; then
        RESULT=error
        log error permissions "opencode $OPENCODE_BIN_RESOLVED is V2 but has no run --standalone; the shared service would ignore per-run permissions: opencode run not started"
        return
      fi
      oc_flags=(--standalone)
    fi
    log info permissions "opencode permissions applied (opencode v$OC_PERM_DIALECT${oc_flags[0]:+ ${oc_flags[0]}}; write_paths=$OC_WRITE_N shell_allows=$OC_SHELL_N webfetch=$OC_WEBFETCH); DeepSeek key present=$key_present" \
      "$(jq -cn --argjson wp "$OC_WRITE_N" --argjson sh "$OC_SHELL_N" --argjson wf "$OC_WEBFETCH" --argjson key "$key_present" --arg d "$OC_PERM_DIALECT" \
        --arg bin "$OPENCODE_BIN_RESOLVED" --argjson sa "$([ ${#oc_flags[@]} -gt 0 ] && echo true || echo false)" \
        '{permissions_applied:{status:"ok",write_paths:$wp,shell_allows:$sh,webfetch:$wf,opencode_dialect:$d,opencode_bin:$bin,standalone:$sa},deepseek_key_present:$key}')"
    # OPENCODE_CONFIG_CONTENT is loaded after project config (opencode docs), so the repo's own
    # opencode.json cannot widen this. OPENCODE_CONFIG is the same file. OPENCODE_PERMISSION is
    # the file's permission value (V1 object or V2 rules) and is merged last. DISABLE skips project config.
    attribution_env "$lane" "$model"
    env -i HOME="$HOME" USER="$USER" PATH="$AGENT_PATH" LANG=en_US.UTF-8 TMPDIR="${TMPDIR:-/tmp}" ${AENV[@]+"${AENV[@]}"} \
      OPENCODE_CONFIG="$RUN/opencode.json" \
      OPENCODE_CONFIG_CONTENT="$(jq -c . "$RUN/opencode.json")" \
      OPENCODE_DISABLE_PROJECT_CONFIG=true \
      OPENCODE_PERMISSION="$oc_perm" \
      DEEPSEEK_API_KEY="$dskey" \
      "$TIMEOUT_BIN" --kill-after=60s "${t}m" "$OPENCODE_BIN_RESOLVED" run "${oc_flags[@]}" -m "$model" --format json "$(cat "$RUN/prompt.md")" \
      < /dev/null > "$RUN/agent.jsonl" 2> "$RUN/agent.stderr"
    rc=$?
    unset dskey
  fi
  if [ $rc -eq 124 ] || [ $rc -eq 137 ]; then RESULT=timeout
  elif [ "$lane" = claude ] && ! claude_classify "$rc"; then :   # sets RESULT (quota/error) itself
  elif [ $rc -eq 3 ] && [ "$lane" = mac-agy ]; then
    grep -m1 '^AGY_ERROR:' "$RUN/agent.stderr" | sed 's/^AGY_ERROR: *//' > "$RUN/agy_error.json"
    if grep -qiE 'quota|exhaust|rate.?limit|429|resource_exhausted' "$RUN/agy_error.json"; then RESULT=quota; else RESULT=error; fi
  elif [ $rc -ne 0 ] && [ "$lane" = deepseek ] && grep -qiE 'insufficient|balance|quota|rate.?limit|429|402' "$RUN/agent.stderr" "$RUN/agent.jsonl"; then RESULT=quota
  elif [ $rc -ne 0 ]; then RESULT=error
  elif [ -z "$(git status --porcelain)" ] && [ "$(git rev-list --count "origin/$REPO_DEFAULT..HEAD")" = 0 ]; then RESULT=nochange
  else
    RESULT=ok
    if grep -qiE 'permission denied|not (allowed|permitted)|denied by policy' "$RUN/agent.jsonl"; then log warn denied "agent had denied tool calls"; fi
  fi
}

claude_repo_write_paths() { # extra Claude-lane write globs for $REPO from config lanes.claude.repo_write_paths.<repo>
  # Relative globs only; no "..", no whole-repo globs.
  # The deny list (secrets, .git, .github, deploy config) still wins over these.
  local p
  while IFS= read -r p; do
    { [ -z "$p" ] || [ "$p" = null ]; } && continue
    case "$p" in /*|*..*|"*"|"**"|"**/*"|"./"*|"~"*) log warn permissions "ignored lanes.claude.repo_write_paths entry for $REPO: $p"; continue ;; esac
    printf '%s\n' "$p"
  done < <(cfg ".lanes.claude.repo_write_paths[\"${REPO:-}\"] // [] | .[]" 2>/dev/null)
}

claude_settings() { # per-run Claude Code settings: allow/deny lists above, dontAsk
  local c a=() d=()
  local pf
  for c in "${CLAUDE_BASH_OK[@]}"; do a+=("Bash($c)" "Bash($c *)"); done
  for pf in "${CLAUDE_ENV_PREFIXES[@]}"; do for c in "${CLAUDE_ENV_CMDS[@]}"; do a+=("Bash($pf $c)" "Bash($pf $c *)"); done; done
  for c in "${CLAUDE_WRITE_OK[@]}"; do a+=("Edit($c)" "Write($c)"); done
  while IFS= read -r c; do [ -n "$c" ] && a+=("Edit($c)" "Write($c)"); done < <(claude_repo_write_paths)
  for c in "${CLAUDE_BASH_DENY[@]}"; do d+=("Bash($c)" "Bash($c *)"); done
  # the same tools hidden behind an env prefix or mid-command (the allow globs above start with VAR=*)
  for c in curl wget gh ssh scp nc wrangler "git push" "git remote"; do d+=("Bash(* $c *)" "Bash(* $c)"); done
  # The wildcard workspace forms (pnpm --filter * add ...) must not become a generic exec path
  for c in "exec curl" "exec wget" "exec ssh" "exec scp" "exec nc" "exec node" "exec sh" "exec bash" "exec zsh" "exec python" "exec python3" "exec cat" "exec env" "node -e" "node --eval" "node -p"; do d+=("Bash(* $c *)" "Bash(* $c)"); done
  d+=("WebFetch" "WebSearch" "Edit(.git/**)" "Write(.git/**)" "Edit(.env*)" "Write(.env*)" "Read(.env*)"
      "Edit(.dev.vars*)" "Write(.dev.vars*)" "Read(.dev.vars*)")
  # The same secrets at any depth (monorepo apps/*/.dev.vars, apps/*/.env), and deploy config never edited
  for c in "**/.env*" "**/.dev.vars*"; do d+=("Read($c)" "Edit($c)" "Write($c)"); done
  for c in ".github/**" "**/wrangler.toml" "**/wrangler.json" "**/wrangler.jsonc" "**/fly.toml" "deploy/production/**"; do d+=("Edit($c)" "Write($c)"); done
  # Home-dir secrets. NOT a blanket ~/** deny: the worktrees live under TARS_HOME, usually inside the home folder.
  # --restricted already confines the file tools to the worktree.
  for c in .ssh .aws .gnupg .config .claude .gemini .netrc tars-runner/.env Library/Keychains; do d+=("Read(~/$c/**)" "Read(~/$c)"); done
  jq -n --args '{permissions:{defaultMode:"dontAsk",allow:(["Read","Glob","Grep"]+$ARGS.positional[0:'"${#a[@]}"']),deny:$ARGS.positional['"${#a[@]}"':]}}' -- "${a[@]}" "${d[@]}"
}

spawn_claude() { # $1 model $2 timeout-min $3 max-turns. Runs in $PWD (the worktree); writes $RUN/agent.jsonl
  claude_settings > "$RUN/claude-settings.json" || return 1
  # Scrubbed env: no GITHUB_TOKEN, and no ANTHROPIC_API_KEY unless lanes.claude.use_api_key is true.
  local tpid rc
  attribution_env claude "$1"; claude_auth_env
  env -i HOME="$HOME" USER="$USER" PATH="$AGENT_PATH" LANG=en_US.UTF-8 TMPDIR="${TMPDIR:-/tmp}" ${AENV[@]+"${AENV[@]}"} "${CLAUDE_AUTH[@]}" \
    "$TIMEOUT_BIN" --kill-after=60s "${2}m" "$CLAUDE_BIN" -p "$(cat "$RUN/prompt.md")" \
      --model "$1" --max-turns "$3" \
      --restricted --tools "$CLAUDE_TOOLS" --settings "$RUN/claude-settings.json" \
      --permission-mode dontAsk --permission-prompts none \
      --strict-mcp-config --disable-slash-commands --no-session-persistence \
      --output-format stream-json --verbose \
    < /dev/null > "$RUN/agent.jsonl" 2> "$RUN/agent.stderr" &
  tpid=$!; echo "$tpid" > "$RUN/builder.pid"
  wait "$tpid"; rc=$?
  # GNU timeout runs in its own process group: sweep anything the builder left running (e.g. `npm run dev`)
  kill -TERM -- "-$tpid" 2>/dev/null
  kill_wt_procs "$PWD"
  return "$rc"
}

# Kill processes whose cwd is inside a worktree (detached dev servers escape process groups).
kill_wt_procs() { # $1 worktree path
  local p pids
  [ -n "${1:-}" ] && [ -d "$1" ] && command -v lsof >/dev/null 2>&1 || return 0
  pids=$(lsof -nP -a -d cwd -Fpn 2>/dev/null | awk -v w="$1" '/^p/{p=substr($0,2)} /^n/{if (index(substr($0,2), w)==1) print p}')
  for p in $pids; do
    [ "$p" = "$$" ] || [ "$p" = "${BASHPID:-$$}" ] || { kill -TERM "$p" 2>/dev/null && log info cleanup "stopped leftover process $p in worktree"; }
  done
  return 0
}

# Every pid in a process tree (root first), via parent links: works even when setpgid failed.
proc_tree() { # $1 pid
  local c; echo "$1"
  for c in $(pgrep -P "$1" 2>/dev/null); do proc_tree "$c"; done
}

# Timing: one `stage` log line per job stage, plus $RUN/timing.tsv (stage, epoch, local time, seconds since claim).
JOB_T0=0
stage() { # $1 name [$2 extra-json]
  local now; now=$(date +%s); [ "$JOB_T0" -gt 0 ] || JOB_T0=$now
  printf '%s\t%s\t%s\t%s\n' "$1" "$now" "$(date '+%F %T %Z')" "$((now - JOB_T0))" >> "$RUN/timing.tsv"
  log info stage "$1 (+$((now - JOB_T0))s)" "$(jq -cn --arg s "$1" --argjson t "$now" --argjson e "$((now - JOB_T0))" --argjson x "${2:-"{}"}" '{stage:$s,epoch:$t,elapsed_s:$e}+$x' 2>/dev/null || echo '{}')"
}

# Claude result -> RESULT. Returns 0 when the run looks fine (caller then checks the diff), 1 when it
# set RESULT itself. Only the final result event and stderr are searched for usage-limit text, never
# the transcript (a build about rate limiting must not look like a quota hit).
CLAUDE_STATS='{}'
claude_classify() { # $1 rc
  local res err sub txt used m reset backoff
  res=$(jq -c 'select(.type=="result")' "$RUN/agent.jsonl" 2>/dev/null | tail -n 1)
  [ -n "$res" ] || res='{}'
  err=$(jq -r '.is_error // false' <<<"$res" 2>/dev/null); sub=$(jq -r '.subtype // ""' <<<"$res" 2>/dev/null)
  used=$(jq -r '.modelUsage // {} | keys | join(",")' <<<"$res" 2>/dev/null)
  CLAUDE_STATS=$(jq -cn --arg sub "$sub" --arg used "$used" --argjson r "$res" \
    '{subtype:$sub,models_used:$used,num_turns:($r.num_turns // null),claude_duration_ms:($r.duration_ms // null),claude_api_ms:($r.duration_api_ms // null),
      list_cost_usd:($r.total_cost_usd // null),usage:($r.usage // null | if . then {input_tokens,output_tokens,cache_read_input_tokens,cache_creation_input_tokens} else null end),
      permission_denials:(($r.permission_denials // []) | length)}' 2>/dev/null || echo '{}')
  log info claude_run "claude exited rc=$1" "$CLAUDE_STATS"
  jq -c '.permission_denials[]? | {tool:.tool_name, input:(.tool_input.command // .tool_input.file_path // .tool_input)}' <<<"$res" > "$RUN/permission_denials.jsonl" 2>/dev/null
  for m in ${used//,/ }; do
    if denied_model "$m" && [ "$MODEL_OK" != true ]; then
      log error guardrail "claude run used denied model $m: result discarded, nothing pushed"; RESULT=error; return 1
    fi
  done
  if [ "$1" -ne 0 ] || [ "$err" = true ]; then
    txt=$( { jq -r '[.result // "", (.api_error_status // "" | tostring)] | join(" ")' <<<"$res" 2>/dev/null; tail -n 50 "$RUN/agent.stderr" 2>/dev/null; } )
    if printf '%s' "$txt" | grep -qiE 'usage limit|limit reached|hit your (usage )?limit|(5-hour|weekly|session|opus|sonnet) limit|rate.?limit|quota|exceeded your|^429$| 429( |$)'; then
      reset=$(printf '%s' "$txt" | grep -oE 'limit reached\|[0-9]{10}' | head -1 | grep -oE '[0-9]{10}' || true)
      backoff=$(( $(date +%s) + $(cfgd .lanes.claude.quota_backoff_min 60) * 60 ))
      if [ -n "$reset" ] && [ "$reset" -gt "$(date +%s)" ]; then backoff=$((reset + 60)); fi
      echo "$backoff" > "$BASE/state/quota/claude"
      echo $(( $(claude_strikes) + 1 )) > "$BASE/state/quota/claude.strikes"
      log warn quota "Claude usage limit: claude lane backed off until $backoff (strike $(claude_strikes))"
      RESULT=quota; return 1
    fi
    [ "$sub" = error_max_turns ] && log warn claude_run "claude stopped at max_turns ($(cfgd .lanes.claude.max_turns 300))"
    RESULT=error; return 1
  fi
  if [ "$res" = '{}' ]; then log warn claude_run "claude exited 0 without a result event"; RESULT=error; return 1; fi
  echo 0 > "$BASE/state/quota/claude.strikes"
  return 0
}

# Claude hit its usage limit mid-run: put the issue back on the same lane to retry after the backoff. The approval a
# human gave is restored only if the plan comment is still byte-for-byte the one they approved.
claude_quota_requeue() {
  local now back=plan:approved
  now=$(gh api "repos/$REPO/issues/comments/$PLAN_ID" --jq .body 2>/dev/null)
  [ -n "$now" ] && [ "$now" = "$PLAN_BODY" ] || back=plan:proposed
  _REQUEUE=1; gh issue edit "$ISSUE" -R "$REPO" --remove-label building --add-label "$back"; _REQUEUE=0
  gh issue comment "$ISSUE" -R "$REPO" --body "Claude usage limit (run \`$RUN_ID\`, strike $(claude_strikes)). $( [ "$back" = plan:approved ] && echo "The runner retries this issue on \`lane:claude\` after the backoff (until the reset time, or $(cfgd .lanes.claude.quota_backoff_min 60) min). No other lane is used." || echo "The plan comment changed since it was approved, so it needs \`plan:approved\` again." )" >/dev/null
  log warn requeue "claude usage limit (strike $(claude_strikes)): back to $back on lane:claude"
}

# A wrangler deploy check is a single (npx) wrangler deploy invocation with no shell operators.
# Used by run_check only. Builders stay shimmed; evidence_capture still refuses wrangler/deploy.
wrangler_deploy_cmd() { # $1 command
  ! printf '%s' "$1" | grep -qE '[;&|`$()<>]' || return 1
  printf '%s' "$1" | grep -qiE '^(npx[[:space:]]+)?wrangler[[:space:]]+deploy([[:space:]]|$)'
}
wrangler_deploy_dry_run() { # $1 command  — always allowed as a compile/check
  wrangler_deploy_cmd "$1" || return 1
  printf '%s' "$1" | grep -qiE '(^|[[:space:]])--dry-run([[:space:]]|=|$)'
}
wrangler_deploy_real() { # $1 command  — a live deploy, needs human approval
  wrangler_deploy_cmd "$1" || return 1
  ! printf '%s' "$1" | grep -qiE '(^|[[:space:]])--dry-run([[:space:]]|=|$)'
}

# Strict approval for a real `wrangler deploy` listed as a repo check. Requires ALL of:
#   1. prod_deploy: true in the runner config;
#   2. the last labeled/unlabeled event for `deploy:approved` is `labeled` by an allowed deploy approver
#      (deploy_approvers_by_repo.<repo>, else the owner). Label presence alone is not enough;
#   3. a comment by one of those logins containing "deploy-approved by".
# Anything missing or unreadable -> refuse.
deploy_approved() {
  local events last ev actor comments allowed_json
  prod_deploy_on || return 1
  [ -n "${REPO:-}" ] && [ -n "${ISSUE:-}" ] || return 1
  events=$(gh api "repos/$REPO/issues/$ISSUE/events?per_page=100" --paginate 2>/dev/null) || return 1
  last=$(printf '%s' "$events" | jq -r '[.[] | select((.event=="labeled" or .event=="unlabeled") and .label.name=="deploy:approved")] | last | "\(.event // "") \(.actor.login // "")"')
  ev="${last%% *}"; actor="${last#* }"
  [ "$ev" = "labeled" ] && login_allowed "$actor" deploy "$REPO" || return 1
  comments=$(gh api "repos/$REPO/issues/$ISSUE/comments?per_page=100" --paginate \
               --jq '.[]|{id,user:.user.login,created_at,updated_at,body}' 2>/dev/null | jq -s '.') || return 1
  allowed_json=$(approver_logins_json deploy "$REPO")
  printf '%s' "$comments" | jq -e --argjson a "$allowed_json" \
    'any(.[]; ((.user) as $u | $a | index($u)) and ((.body // "") | ascii_downcase | contains("deploy-approved by")))' >/dev/null 2>&1
}

run_check() { # $1 key in pipeline.config.yml commands  [$2 dir, default $WT]  [$3 log name, default <key>] -> $RUN/<log>.log
  local k="$1" dir="${2:-$WT}" lg="${3:-$1}" c t0
  c=$(repo_cfg ".commands.$k"); { [ -z "$c" ] || [ "$c" = null ]; } && return 0
  if printf '%s' "$c" | grep -qiE 'wrangler|deploy|gh +pr +merge|fly(ctl)? |supabase +db +push|git +push|flutter +--version|flutter +(upgrade|downgrade|channel)|fvm +(install|use|remove|global)'; then
    if wrangler_deploy_dry_run "$c"; then
      log info guardrail "wrangler deploy --dry-run allowed for $k"
    elif wrangler_deploy_real "$c" && deploy_approved; then
      log info guardrail "wrangler deploy allowed for $k: last deploy:approved label by an allowed deploy approver for $REPO and deploy-approved comment present"
    else
      log error guardrail "refused check command for $k: $c"; return 1
    fi
  fi
  t0=$(date +%s)
  if ! (cd "$dir" && env -i HOME="$HOME" USER="$USER" PATH="$AGENT_PATH" LANG=en_US.UTF-8 CI=1 "$TIMEOUT_BIN" 20m bash -c "$c") > "$RUN/$lg.log" 2>&1; then
    log warn check "$lg failed after $(( $(date +%s) - t0 ))s: $c"; return 1
  fi
  log info check "$lg passed in $(( $(date +%s) - t0 ))s: $c"
}

# A repo with an app next to its main package (or a monorepo with a UI) may set commands.app_install, app_test, app_build
# and e2e in pipeline.config.yml. They run after the matching main check, in this order: install, app_install, test, app_test,
# typecheck, build, app_build, e2e. e2e is the screenshot/Playwright run: it gets its browser first (`npx playwright install chromium`
# in the worktree, when the repo has Playwright) and writes images under the repo's own e2e/.evidence or test-results.
RUNNER_CHECK_KEYS="install app_install test app_test typecheck build app_build e2e"
playwright_browser_install() { # $1 dir: best effort, never fails a check by itself (the e2e run reports a missing browser)
  local d pw n=0
  while IFS= read -r pw; do   # root, app/, apps/*, packages/*, packages/*/*: wherever the repo installed its own Playwright
    d="${pw%/node_modules/.bin/playwright}"; n=$((n + 1)); [ "$n" -le 4 ] || break
    (cd "$d" && env -i HOME="$HOME" USER="$USER" PATH="$AGENT_PATH" LANG=en_US.UTF-8 CI=1 "$TIMEOUT_BIN" 5m npx playwright install chromium) \
      > "$RUN/playwright-install-check-$n.log" 2>&1 || log warn check "playwright install chromium failed in ${d#"$1"/} (playwright-install-check-$n.log)"
  done < <(find "$1" -maxdepth 6 -path '*/node_modules/.bin/playwright' -not -path '*/node_modules/*/node_modules/*' 2>/dev/null | sort)
  return 0
}
runner_checks() { # sets CHECKS_PASSED and FAILED_CHECK
  local k c; CHECKS_PASSED=0; FAILED_CHECK=""
  for k in $RUNNER_CHECK_KEYS; do
    [ "$k" = e2e ] && { c=$(repo_cfg ".commands.e2e"); { [ -z "$c" ] || [ "$c" = null ]; } || playwright_browser_install "$WT"; }
    if run_check "$k"; then
      case "$k" in app_*|e2e) c=$(repo_cfg ".commands.$k"); { [ -z "$c" ] || [ "$c" = null ]; } && continue ;; esac   # optional: count only what is configured
      CHECKS_PASSED=$((CHECKS_PASSED + 1))
    else FAILED_CHECK="$k"; return 1; fi
  done
}

# ── Runner-owned evidence capture . The runner, never the builder, serves the site: builders keep
# wrangler shimmed/denied. Before = detached worktree of origin/<default>; after = the branch at its final SHA.
stop_tree() { # $1 pid: TERM the whole tree (GNU timeout keeps its own process group), KILL after 5s
  local pids p; pids="$(proc_tree "$1") $1"
  for p in $pids; do kill -TERM "$p" 2>/dev/null; done; sleep 5
  for p in $pids; do kill -KILL "$p" 2>/dev/null; done; return 0
}
port_busy() { curl -s -o /dev/null --max-time 2 "http://127.0.0.1:$1/"; }
# The capture timeout is the repo's evidence.capture_timeout_min when set, else the runner config's (default 45).
# evidence.capture_timeout_s in the runner config overrides both, for tests.
evidence_timeout_s() {
  local t; t=$(cfgd .evidence.capture_timeout_s "")
  if [[ "$t" =~ ^[0-9]+$ ]] && [ "$t" -gt 0 ]; then echo "$t"; return; fi
  t=$(repo_cfg '.evidence.capture_timeout_min'); [[ "$t" =~ ^[0-9]+$ ]] && [ "$t" -gt 0 ] || t=$(cfgd .evidence.capture_timeout_min 45)
  [[ "$t" =~ ^[0-9]+$ ]] && [ "$t" -gt 0 ] || t=45
  echo $((t * 60))
}
start_preview() { # $1 label $2 dir $3 port $4 server cmd $5 capture timeout s $6 ready timeout s -> PREVIEW_PID
  local i t0; t0=$(date +%s)
  # The server outlives the capture AND its --last-failed rerun (2x capture + 5 min).
  (cd "$2" && exec env -i HOME="$HOME" USER="$USER" PATH="$RUNNER_PATH" LANG=en_US.UTF-8 CI=1 NO_COLOR=1 WRANGLER_SEND_METRICS=false \
     "$TIMEOUT_BIN" --kill-after=10s "$(($5 * 2 + 300))s" bash -c "$4") > "$RUN/preview-$1.log" 2>&1 &
  PREVIEW_PID=$!; echo "$PREVIEW_PID" > "$RUN/preview-$1.pid"
  for ((i = 0; i < $6; i++)); do port_busy "$3" && break; kill -0 "$PREVIEW_PID" 2>/dev/null || break; sleep 1; done
  if ! port_busy "$3"; then
    log error evidence "$1 preview server not ready on :$3 after $(( $(date +%s) - t0 ))s (preview-$1.log)"; stop_tree "$PREVIEW_PID"; return 1
  fi
}
evidence_capture() { # $1 phase (before|after) $2 worktree -> $RUN/evidence/<phase>/, preview-<phase>.log, evidence-<phase>.log
  if [ "$(repo_cfg .project.type)" = flutter ]; then evidence_capture_sim "$@"; return; fi
  # one web capture at a time per evidence port (parallel builds would collide on the preview server's port)
  local lp; lp=$(cfgd .evidence.port 8787)
  named_lock "evidence-port-$lp" "$(cfgd .evidence.port_lock_wait_min 30)" \
    || { log warn evidence "evidence port $lp busy (another job is capturing); no $1 capture"; return 1; }
  evidence_capture_web "$@"; local erc=$?
  named_unlock "evidence-port-$lp"; return $erc
}
evidence_capture_web() {
  local phase=$1 dir=$2 cmd srv port tmo rdy spid i rc n t0
  cmd=$(repo_cfg '.evidence.capture_command'); { [ -z "$cmd" ] || [ "$cmd" = null ]; } && { log warn evidence "no evidence.capture_command in pipeline.config.yml"; return 1; }
  if printf '%s' "$cmd" | grep -qiE 'wrangler|deploy|gh +pr|git +push|curl|wget'; then log error guardrail "refused evidence command: $cmd"; return 1; fi
  port=$(cfgd .evidence.port 8787); tmo=$(evidence_timeout_s); rdy=$(cfgd .evidence.ready_timeout_s 90)
  srv=$(repo_cfg '.evidence.server_command // ""')
  [ -n "$srv" ] && [ "$srv" != null ] || srv=$(cfgd .evidence.server_command 'npm run preview -- --port {port}')
  srv=${srv//\{port\}/$port}; srv=${srv//\{inspector_port\}/$((port + 1000))}
  if printf '%s' "$srv" | grep -qiE 'deploy|publish|secret|versions|--remote'; then log error guardrail "refused server command: $srv"; return 1; fi
  if port_busy "$port"; then log error evidence "port $port already serving; not capturing $phase evidence"; return 1; fi
  stage "evidence_${phase}_start"
  [ "$phase" = before ] && { run_check install "$dir" install-before && run_check app_install "$dir" app-install-before || return 1; }
  run_check build "$dir" "build-$phase" || return 1
  if [ -x "$dir/node_modules/.bin/playwright" ]; then   # the repo's pinned Playwright may want a newer browser build
    (cd "$dir" && env -i HOME="$HOME" USER="$USER" PATH="$RUNNER_PATH" LANG=en_US.UTF-8 "$TIMEOUT_BIN" 5m npx playwright install chromium) \
      > "$RUN/playwright-install-$phase.log" 2>&1 || log warn evidence "playwright install chromium failed (playwright-install-$phase.log)"
  fi
  t0=$(date +%s)
  start_preview "$phase" "$dir" "$port" "$srv" "$tmo" "$rdy" || return 1
  spid=$PREVIEW_PID
  for i in 1 2; do curl -s -o /dev/null --max-time 30 "http://127.0.0.1:$port/"; done   # warm-up
  stage "evidence_${phase}_server_ready" "$(jq -cn --argjson p "$port" --argjson s "$(( $(date +%s) - t0 ))" '{port:$p,ready_s:$s}')"
  mkdir -p "$RUN/evidence/$phase"
  (cd "$dir" && env -i HOME="$HOME" USER="$USER" PATH="$AGENT_PATH" LANG=en_US.UTF-8 CI=1 EVIDENCE_BASE_URL="http://127.0.0.1:$port" \
     EVIDENCE_PHASE="$phase" EVIDENCE_OUT="$RUN/evidence/$phase" "$TIMEOUT_BIN" --kill-after=30s "${tmo}s" bash -c "$cmd") > "$RUN/evidence-$phase.log" 2>&1; rc=$?
  # A capture killed by its timeout writes no --last-failed record, so a "rerun" would repeat the whole spec and time
  # out the same way every pass. Report the timeout instead.
  if [ "$rc" = 124 ] || [ "$rc" = 137 ]; then
    log warn evidence "$phase capture timed out (budget ${tmo}s); no --last-failed rerun (raise evidence.capture_timeout_min)"
    echo "[runner] evidence capture timed out after ${tmo}s (evidence.capture_timeout_min); tests after this point did not run" >> "$RUN/evidence-$phase.log"
    EVIDENCE_TIMED_OUT="${EVIDENCE_TIMED_OUT:-}$phase "
  fi
  # One rerun of just the failed tests (Playwright --last-failed), on a fresh server if the old one died.
  if [ "$rc" != 0 ] && [ "$rc" != 124 ] && [ "$rc" != 137 ] && [ "$(cfgd .evidence.rerun_failed true)" = true ] && [[ "$cmd" == "npm run "* || "$cmd" == "npx playwright test"* ]]; then
    if ! port_busy "$port" || grep -q 'ECONNREFUSED' "$RUN/evidence-$phase.log"; then
      log warn evidence "$phase preview server died during capture; restarting it for the rerun"; stop_tree "$spid"
      start_preview "$phase-restart" "$dir" "$port" "$srv" "$tmo" "$rdy" && spid=$PREVIEW_PID
    fi
    local rsep=" --"; [[ "$cmd" == "npx "* ]] && rsep=""
    (cd "$dir" && env -i HOME="$HOME" USER="$USER" PATH="$AGENT_PATH" LANG=en_US.UTF-8 CI=1 EVIDENCE_BASE_URL="http://127.0.0.1:$port" \
       EVIDENCE_PHASE="$phase" EVIDENCE_OUT="$RUN/evidence/$phase" "$TIMEOUT_BIN" --kill-after=30s "${tmo}s" bash -c "$cmd$rsep --last-failed") > "$RUN/evidence-$phase-rerun.log" 2>&1; rc=$?
    stage "evidence_${phase}_rerun" "$(jq -cn --argjson rc "$rc" '{rc:$rc}')"
  fi
  stop_tree "$spid"
  port_busy "$port" && log warn evidence "port $port still answering after teardown"
  n=$(find "$RUN/evidence/$phase" -type f 2>/dev/null | wc -l | tr -d ' ')
  stage "evidence_${phase}_done" "$(jq -cn --argjson rc "$rc" --argjson n "$n" '{rc:$rc,files:$n}')"
  [ "$rc" = 0 ] || log warn evidence "$phase capture exited $rc with $n file(s) (evidence-$phase.log)"
  [ "$n" -gt 0 ]
}
# ── Flutter evidence on the iOS Simulator (macOS). One simulator job at a time (state/lock.simulator).
# The runner boots the device (default "iPhone 17"), records it with `xcrun simctl io recordVideo`, runs the repo's
# evidence.sim_command (an integration test or `flutter run` driven by the repo) with SIM_UDID set, then takes a
# screenshot. A device that was already booted (you may be using it) is left booted; one the runner booted is shut down.
SIM_CMD_DENY='flutter +--version|flutter +(upgrade|downgrade|channel|config|precache|clean +--all)|fvm +(install|use|remove|global|flutter +--version)|deploy|gh +|git +push|curl|wget|fastlane|altool|notarytool|testflight|xcodebuild +.*-exportArchive|simctl +(erase|delete|uninstall)|avdmanager +delete|-wipe-data|adb +.*(reboot|root|uninstall)'
sim_lock() { # $1 wait minutes; mkdir lock, stale if the owner pid is gone
  local l="$BASE/state/lock.simulator" i op
  for ((i = 0; i <= $1 * 12; i++)); do   # always one try, even with a 0-minute wait
    if mkdir "$l" 2>/dev/null; then echo "$RUN_ID $$" > "$l/owner"; return 0; fi
    op=$(awk '{print $2}' "$l/owner" 2>/dev/null)
    if [ -n "$op" ] && ! kill -0 "$op" 2>/dev/null; then rm -rf "$l"; mkdir "$l" 2>/dev/null && { echo "$RUN_ID $$" > "$l/owner"; return 0; }; fi
    [ "$i" -lt $(($1 * 12)) ] && sleep 5
  done
  return 1
}
named_lock() { # $1 name $2 wait minutes; mkdir lock in state/, stale if the owner process is gone
  local l="$BASE/state/lock.$1" i op
  for ((i = 0; i <= $2 * 12; i++)); do
    if mkdir "$l" 2>/dev/null; then echo "$BASHPID" > "$l/owner"; return 0; fi
    op=$(cat "$l/owner" 2>/dev/null)
    if [ -n "$op" ] && ! kill -0 "$op" 2>/dev/null; then rm -rf "$l"; continue; fi
    [ "$i" -lt $(($2 * 12)) ] && sleep 5
  done
  return 1
}
named_unlock() { [ "$(cat "$BASE/state/lock.$1/owner" 2>/dev/null)" = "$BASHPID" ] && rm -rf "$BASE/state/lock.$1"; return 0; }
sim_unlock() { [ "$(awk '{print $2}' "$BASE/state/lock.simulator/owner" 2>/dev/null)" = "$$" ] && rm -rf "$BASE/state/lock.simulator"; return 0; }
sim_udid() { xcrun simctl list devices available -j 2>/dev/null | jq -r --arg n "$1" '[.devices[][] | select(.name == $n)] | first | .udid // empty'; }
sim_wait_boot() { "$TIMEOUT_BIN" 5m xcrun simctl bootstatus "$1" -b; }
sim_state() { xcrun simctl list devices -j 2>/dev/null | jq -r --arg u "$1" '[.devices[][] | select(.udid == $u)] | first | .state // empty'; }
# Android Emulator (opt-in per repo: evidence.android: true). Called inside evidence_capture_sim while it holds the
# simulator lock. Boots the AVD headless (unless an emulator is already attached, which is used and left running),
# records with `adb shell screenrecord` (180 s cap), runs the same sim_command with SIM_UDID=<serial> SIM_PLATFORM=android,
# pulls <phase>-android.mp4 + .png, and kills only an emulator it started.
adb_bin() { local s; s=$(cfgd .evidence.android_sdk "$HOME/Library/Android/sdk"); printf '%s' "$s/platform-tools/adb"; }
emu_bin() { local s; s=$(cfgd .evidence.android_sdk "$HOME/Library/Android/sdk"); printf '%s' "$s/emulator/emulator"; }
evidence_capture_android() { # $1 phase $2 worktree $3 command $4 timeout min
  local phase=$1 dir=$2 cmd=$3 tmo=$4 adb emu avd serial started=false emupid rec rc i out="$RUN/evidence/$1" alog="$RUN/android-$1.log"
  adb=$(adb_bin); emu=$(emu_bin)
  [ -x "$adb" ] && [ -x "$emu" ] || { log warn evidence "android SDK not found (adb/emulator)"; return 1; }
  avd=$(repo_cfg '.evidence.android_avd'); { [ -z "$avd" ] || [ "$avd" = null ]; } && avd=$(cfgd .evidence.android_avd "")
  [ -n "$avd" ] || avd=$("$emu" -list-avds 2>/dev/null | head -1)
  serial=$("$adb" devices 2>/dev/null | awk '/^emulator-[0-9]+[[:space:]]+device$/ {print $1; exit}')
  if [ -z "$serial" ]; then
    [ -n "$avd" ] || { log warn evidence "no Android AVD configured or found"; return 1; }
    "$emu" -avd "$avd" -no-window -no-audio -no-snapshot-save -no-boot-anim >> "$alog" 2>&1 & emupid=$!; started=true
    for ((i = 0; i < 60; i++)); do
      serial=$("$adb" devices 2>/dev/null | awk '/^emulator-[0-9]+[[:space:]]+device$/ {print $1; exit}'); [ -n "$serial" ] && break; sleep 5
    done
    [ -n "$serial" ] || { kill "$emupid" 2>/dev/null; log warn evidence "android emulator $avd never attached"; return 1; }
    for ((i = 0; i < 60; i++)); do [ "$("$adb" -s "$serial" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ] && break; sleep 5; done
  fi
  stage "evidence_${phase}_android_recording" "$(jq -cn --arg s "$serial" --arg a "$avd" --argjson st "$started" '{serial:$s,avd:$a,started:$st}')"
  "$adb" -s "$serial" shell screenrecord --time-limit 180 "/sdcard/tars-$phase.mp4" >> "$alog" 2>&1 & rec=$!; sleep 2
  (cd "$dir" && env -i HOME="$HOME" USER="$USER" PATH="$AGENT_PATH" LANG=en_US.UTF-8 CI=1 SIM_UDID="$serial" SIM_PLATFORM=android EVIDENCE_PHASE="$phase" EVIDENCE_OUT="$out" \
     "$TIMEOUT_BIN" --kill-after=30s "${tmo}m" bash -c "$cmd") > "$RUN/evidence-$phase-android.log" 2>&1; rc=$?
  "$adb" -s "$serial" exec-out screencap -p > "$out/$phase-android.png" 2>> "$alog" || rm -f "$out/$phase-android.png"
  "$adb" -s "$serial" shell pkill -INT screenrecord >> "$alog" 2>&1
  for ((i = 0; i < 15; i++)); do kill -0 "$rec" 2>/dev/null || break; sleep 1; done
  kill "$rec" 2>/dev/null; wait "$rec" 2>/dev/null; sleep 1
  "$adb" -s "$serial" pull "/sdcard/tars-$phase.mp4" "$out/$phase-android.mp4" >> "$alog" 2>&1
  "$adb" -s "$serial" shell rm -f "/sdcard/tars-$phase.mp4" >> "$alog" 2>&1
  if $started; then "$adb" -s "$serial" emu kill >> "$alog" 2>&1; for ((i = 0; i < 30; i++)); do kill -0 "$emupid" 2>/dev/null || break; sleep 1; done; kill "$emupid" 2>/dev/null; fi
  [ "$rc" = 0 ] || log warn evidence "$phase android run exited $rc (evidence-$phase-android.log)"
  [ "$rc" = 0 ] && [ -s "$out/$phase-android.mp4" ]
}
evidence_capture_sim() { # $1 phase $2 worktree -> $RUN/evidence/<phase>/<phase>-sim.mp4 + <phase>-sim.png, evidence-<phase>.log, sim-<phase>.log
  local phase=$1 dir=$2 cmd dev udid booted=false rec rc=1 tmo n out="$RUN/evidence/$1" slog="$RUN/sim-$1.log" i
  cmd=$(repo_cfg '.evidence.sim_command'); { [ -z "$cmd" ] || [ "$cmd" = null ]; } && { log warn evidence "flutter repo without evidence.sim_command"; return 1; }
  if printf '%s' "$cmd" | grep -qiE "$SIM_CMD_DENY"; then log error guardrail "refused simulator evidence command: $cmd"; return 1; fi
  dev=$(repo_cfg '.evidence.simulator'); { [ -z "$dev" ] || [ "$dev" = null ]; } && dev=$(cfgd .evidence.simulator "iPhone 17")
  tmo=$(repo_cfg '.evidence.capture_timeout_min'); { [ -z "$tmo" ] || [ "$tmo" = null ]; } && tmo=$(cfgd .evidence.sim_timeout_min 30)
  stage "evidence_${phase}_start" "$(jq -cn --arg d "$dev" '{simulator:$d}')"
  [ "$phase" = before ] && { run_check install "$dir" install-before && run_check app_install "$dir" app-install-before || return 1; }
  sim_lock "$(cfgd .evidence.sim_lock_wait_min 30)" || { log warn evidence "simulator busy (state/lock.simulator); no $phase capture"; return 1; }
  udid=$(sim_udid "$dev")
  if [ -z "$udid" ]; then log error evidence "no available simulator named '$dev'"; sim_unlock; return 1; fi
  if [ "$(sim_state "$udid")" = Booted ]; then booted=true; else xcrun simctl boot "$udid" >> "$slog" 2>&1; fi
  if ! sim_wait_boot "$udid" >> "$slog" 2>&1; then
    log error evidence "simulator $dev ($udid) did not finish booting (sim-$phase.log)"; $booted || xcrun simctl shutdown "$udid" >> "$slog" 2>&1; sim_unlock; return 1
  fi
  mkdir -p "$out"
  xcrun simctl io "$udid" recordVideo --codec=h264 --force "$out/$phase-sim.mp4" >> "$slog" 2>&1 &
  rec=$!; sleep 2
  stage "evidence_${phase}_sim_recording" "$(jq -cn --arg u "$udid" --argjson b "$booted" '{udid:$u,was_booted:$b}')"
  (cd "$dir" && env -i HOME="$HOME" USER="$USER" PATH="$AGENT_PATH" LANG=en_US.UTF-8 CI=1 SIM_UDID="$udid" EVIDENCE_PHASE="$phase" EVIDENCE_OUT="$out" \
     "$TIMEOUT_BIN" --kill-after=30s "${tmo}m" bash -c "$cmd") > "$RUN/evidence-$phase.log" 2>&1; rc=$?
  xcrun simctl io "$udid" screenshot "$out/$phase-sim.png" >> "$slog" 2>&1 || log warn evidence "simulator screenshot failed (sim-$phase.log)"
  kill -INT "$rec" 2>/dev/null
  for ((i = 0; i < 20; i++)); do kill -0 "$rec" 2>/dev/null || break; sleep 1; done
  kill -KILL "$rec" 2>/dev/null; wait "$rec" 2>/dev/null
  $booted || xcrun simctl shutdown "$udid" >> "$slog" 2>&1
  if [ "$(repo_cfg '.evidence.android // false')" = true ]; then   # optional second device, same lock; never fails the phase
    evidence_capture_android "$phase" "$dir" "$cmd" "$tmo" || log warn evidence "android emulator $phase capture failed (android-$phase.log); iOS evidence stands"
  fi
  sim_unlock
  n=$(find "$out" -type f 2>/dev/null | wc -l | tr -d ' ')
  stage "evidence_${phase}_done" "$(jq -cn --argjson rc "$rc" --argjson n "$n" '{rc:$rc,files:$n}')"
  [ "$rc" = 0 ] || log warn evidence "$phase simulator run exited $rc with $n file(s) (evidence-$phase.log)"
  [ "$n" -gt 0 ]
}
evidence_run() { # before + after; never fatal to the job. Sets EVIDENCE_NOTE for the PR comment
  local clone="$BASE/repos/${REPO//\//__}" bwt="$BASE/wt/before-$RUN_ID" f
  EVIDENCE_NOTE=""; EVIDENCE_TIMED_OUT=""
  [ "$(cfgd .evidence.enabled true)" = true ] || { EVIDENCE_NOTE="runner evidence capture disabled in the runner config"; return 1; }
  local ck=capture_command p; [ "$(repo_cfg .project.type)" = flutter ] && ck=sim_command
  if [ "$ck" = sim_command ] && ! plan_wants_evidence; then EVIDENCE_NOTE="the plan asks for no evidence (web work in a Flutter repo; tests are the proof)"; return 0; fi
  { [ -z "$(repo_cfg ".evidence.$ck")" ] || [ "$(repo_cfg ".evidence.$ck")" = null ]; } && { EVIDENCE_NOTE="no evidence.$ck in pipeline.config.yml"; return 1; }
  if cgit worktree add -q --detach "$bwt" "origin/$REPO_DEFAULT"; then
    echo "$bwt" > "$BASE/state/slots/${REPO//\//__}__$ISSUE/before_wt" 2>/dev/null
    if [ "$(cfgd .evidence.copy_branch_spec_to_before true)" = true ]; then   # same spec on both sides, so the sets compare
      while IFS= read -r p; do
        [ -n "$p" ] && [ "$p" != null ] && [[ "$p" != /* && "$p" != *..* ]] && [ -d "$WT/$p" ] || continue
        (cd "$WT" && find "$p" -type f ! -path '*/.evidence/*' -print0) | while IFS= read -r -d '' f; do mkdir -p "$bwt/$(dirname "$f")"; cp "$WT/$f" "$bwt/$f"; done
      done < <(repo_cfg '.evidence.copy_to_before // ["e2e"] | .[]')
    fi
    evidence_capture before "$bwt" || EVIDENCE_NOTE="before capture failed or produced no files (see evidence-before.log / preview-before.log). "
    kill_wt_procs "$bwt"; cgit worktree remove --force "$bwt"
  else
    EVIDENCE_NOTE="could not create the before worktree. "
  fi
  evidence_capture after "$WT" || EVIDENCE_NOTE="${EVIDENCE_NOTE}after capture failed or produced no files (see evidence-after.log / preview-after.log)."
  [ -n "$EVIDENCE_TIMED_OUT" ] && EVIDENCE_NOTE="${EVIDENCE_NOTE}evidence capture hit its time budget (${EVIDENCE_TIMED_OUT% }); raise evidence.capture_timeout_min (runner config or the repo's pipeline.config.yml)."
  [ -n "$(find "$RUN/evidence/before" "$RUN/evidence/after" -type f 2>/dev/null | head -1)" ]
}
save_evidence() {
  [ -d "$WT/e2e/.evidence" ] && { mkdir -p "$RUN/evidence/builder"; cp -R "$WT/e2e/.evidence/." "$RUN/evidence/builder/" 2>/dev/null; rm -rf "$RUN/evidence/builder/playwright"; }
  [ -f "$WT/.pipeline/result.md" ] && cp "$WT/.pipeline/result.md" "$RUN/result.md"
  log info evidence "saved $(find "$RUN/evidence" -type f 2>/dev/null | wc -l | tr -d ' ') evidence file(s) to the run dir"
}

# Publish $RUN/evidence to the repo's pipeline-evidence branch under pr-<n>/<sha7>/. Never touches the
# default branch; plain push, never --force. Skips files over max_video_mb and Playwright traces.
publish_evidence() { # $1 pr -> prints the tree URL
  local clone="$BASE/repos/${REPO//\//__}" ew="$BASE/wt/evidence-$RUN_ID" dest="pr-$1/${SHA:0:7}" maxmb rc tmpb="tars-evidence-$RUN_ID"
  [ -n "$(find "$RUN/evidence" -type f 2>/dev/null | head -1)" ] || return 1
  maxmb=$(repo_cfg '.evidence.max_video_mb'); [ -n "$maxmb" ] && [ "$maxmb" != null ] || maxmb=10
  if cgit fetch -q origin pipeline-evidence 2>/dev/null; then
    cgit worktree add -q -b "$tmpb" "$ew" FETCH_HEAD || return 1
  else
    cgit worktree add -q --detach "$ew" "origin/$REPO_DEFAULT" || return 1
    if ! { git -C "$ew" checkout -q --orphan "$tmpb" && git -C "$ew" rm -rq --cached --ignore-unmatch . >/dev/null \
           && find "$ew" -mindepth 1 -maxdepth 1 ! -name .git -exec rm -rf {} +; }; then
      cgit worktree remove --force "$ew"; return 1
    fi
  fi
  mkdir -p "$ew/$dest"
  (cd "$RUN/evidence" && find . -type f ! -name 'trace.zip' ! -path '*/playwright/*' -size -"$((maxmb * 1024))"k -print0 | while IFS= read -r -d '' f; do
     mkdir -p "$ew/$dest/$(dirname "$f")"; cp "$f" "$ew/$dest/$f"; done)
  git -C "$ew" add -A "$dest" && git -C "$ew" commit -qm "evidence: PR #$1 @ ${SHA:0:7} (run $RUN_ID)" \
    && git -C "$ew" push -q origin "HEAD:refs/heads/pipeline-evidence"; rc=$?
  cgit worktree remove --force "$ew"; cgit branch -q -D "$tmpb" 2>/dev/null
  [ "$rc" = 0 ] || { log warn evidence "publishing to pipeline-evidence failed"; return 1; }
  find "$RUN/evidence" -type f ! -path '*/playwright/*' | sort > "$RUN/evidence.list"
  echo "https://github.com/$REPO/tree/pipeline-evidence/$dest"
}

pr_report() { # $1 pr $2 evidence tree url -> markdown on stdout
  local raw f n=0
  echo "<!-- tars:run $(jq -cn --arg r "$RUN_ID" --arg l "$LANE" --arg m "$MODEL" --arg s "$SHA" '{run:$r,lane:$l,model:$m,sha:$s}') -->"
  echo "**Run \`$RUN_ID\`, builder pass ${PASS:-1}** on tars-runner: lane \`$LANE\`, model \`$MODEL\`, head \`${SHA:0:7}\`. The independent review and the merge-gate result follow as separate comments; nothing is deployed."
  echo; echo "**Timing**"; echo; echo "| stage | local time | +s |"; echo "|---|---|---|"
  awk -F'\t' '{print "| " $1 " | " $3 " | " $4 " |"}' "$RUN/timing.tsv" 2>/dev/null
  echo; echo "**Builder:** \`$(jq -c '{num_turns,claude_duration_ms,permission_denials,list_cost_usd}' <<<"${CLAUDE_STATS:-"{}"}" 2>/dev/null)\`"
  echo; echo "**Runner checks passed:** $(repo_cfg '[.commands.install, .commands.app_install, .commands.test, .commands.app_test, .commands.typecheck, .commands.build, .commands.app_build, .commands.e2e] | map(select(. != null and . != "")) | join(" · ")')"
  if [ -n "$2" ]; then
    raw="https://github.com/$REPO/blob/pipeline-evidence/pr-$1/${SHA:0:7}"
    echo; echo "**Evidence** ($([ "$(repo_cfg .project.type)" = flutter ] && echo "runner-recorded iOS Simulator" || echo "runner-served preview"); before = \`origin/$REPO_DEFAULT\`, after = \`${SHA:0:7}\`; branch \`pipeline-evidence\`): $2"
    [ -n "${EVIDENCE_NOTE:-}" ] && { echo; echo "Note: $EVIDENCE_NOTE"; }
    for f in before after; do   # failing evidence-spec tests are reported, not hidden (after a --last-failed rerun when there was one)
      local sf; sf=$(spec_failures "$f" | tr '\n' ';' | sed 's/;$//; s/;/; /g')
      [ -z "$sf" ] || { echo; echo "Evidence spec failures ($f$([ -f "$RUN/evidence-$f-rerun.log" ] && echo ", after one rerun")): $sf"; }
    done
    echo; echo "| before | after |"; echo "|---|---|"
    for f in home-1440 home-390 sim android; do
      if grep -q "/before/before-$f.png$" "$RUN/evidence.list" || grep -q "/after/after-$f.png$" "$RUN/evidence.list"; then
        local cb="_(not captured)_" ca="_(not captured)_"
        grep -q "/before/before-$f.png$" "$RUN/evidence.list" && cb="<img src=\"$raw/before/before-$f.png?raw=true\" width=\"360\" alt=\"before $f\">"
        grep -q "/after/after-$f.png$" "$RUN/evidence.list" && ca="<img src=\"$raw/after/after-$f.png?raw=true\" width=\"360\" alt=\"after $f\">"
        echo "| $cb | $ca |"; n=$((n+1))
      fi
    done
    echo; echo "Videos: $(grep -E '\.(mp4|webm)$' "$RUN/evidence.list" | sed "s|^$RUN/evidence/||" | while IFS= read -r f; do printf '[%s](%s/%s?raw=true) ' "$f" "$raw" "$f"; done)"
    echo; echo "<details><summary>All evidence files</summary>"; echo
    while IFS= read -r f; do f="${f#"$RUN/evidence/"}"; echo "- [$f]($raw/$f?raw=true)"; done < "$RUN/evidence.list"
    echo; echo "</details>"
  else
    echo; echo "**Evidence:** none published${EVIDENCE_NOTE:+ ($EVIDENCE_NOTE)} (no files in \`e2e/.evidence\`, or the publish failed; see the run dir on the Mac)."
  fi
  if [ -f "$RUN/result.md" ]; then
    echo; echo "<details><summary>Builder notes (.pipeline/result.md)</summary>"; echo; head -c 50000 "$RUN/result.md" | redact; echo; echo "</details>"
  fi
}

build_job() { # $1 repo $2 issue $3 lane $4 model   (own process group via set -m)
  REPO=$1 ISSUE=$2; local LANE=$3 MODEL=$4 slot clone slug
  RUN_ID="$(date +%Y%m%d-%H%M%S)-$2"; RUN="$BASE/runs/$(date +%F)/$RUN_ID"; mkdir -p "$RUN/evidence"
  attribution_setup "$LANE" "$MODEL"
  slot="$BASE/state/slots/${REPO//\//__}__$ISSUE"; mkdir -p "$slot"; echo "$BASHPID" > "$slot/pid"; echo "$LANE" > "$slot/lane"
  # shellcheck disable=SC2064  # expand $slot now: it is a local and gone by the time the EXIT trap runs
  trap "touch '$slot/done'; stage job_exit" EXIT
  [ "$DRY" = false ] || { log error guardrail "build_job called in dry run"; return; }
  JOB_T0=$(date +%s)
  if [ "$LANE" = deepseek ] && ! opencode_build_config >/dev/null; then
    log error permissions "$OPENCODE_PERM_ERROR"
    return   # before the claim: the issue stays plan:approved
  fi
  use_repo_toolchain "$REPO" || return   # before the claim: a missing toolchain leaves the issue plan:approved
  local rml=plan:approved l
  for l in $PRE_LABELS; do has_label "${ISSUE_LABELS:-[]}" "$l" && rml="$rml,$l"; done   # e.g. a leftover plan:proposed
  gh issue edit "$ISSUE" -R "$REPO" --remove-label "$rml" --add-label building >/dev/null \
    || { log error claim "could not relabel #$ISSUE to building (missing labels? run bin/tars-labels.sh $REPO --apply)"; return; }
  stage claim "$(jq -cn --arg l "$LANE" --arg m "$MODEL" --arg pg "$(ps -o pgid= -p "$BASHPID" 2>/dev/null | tr -d ' ')" --argjson pid "$BASHPID" '{lane:$l,model:$m,pid:$pid,pgid:$pg}')"
  gh issue comment "$ISSUE" -R "$REPO" --body "Claimed by tars-runner · run \`$RUN_ID\` · lane \`$LANE\` · model \`$MODEL\`" >/dev/null
  clone="$BASE/repos/${REPO//\//__}"
  [ -d "$clone" ] || git clone -q "https://github.com/$REPO.git" "$clone" || return
  cgit fetch -q origin --prune
  slug=$(gh issue view "$ISSUE" -R "$REPO" --json title --jq '.title|ascii_downcase|gsub("[^a-z0-9]+";"-")|.[0:40]')
  BRANCH="tars/$LANE/$ISSUE-$slug"; WT="$BASE/wt/${REPO//\//__}-$ISSUE-$RUN_ID"
  if cgit show-ref --verify -q "refs/heads/$BRANCH"; then   # left by an earlier failed (never pushed) run
    local old; old=$(cgit worktree list --porcelain | awk -v b="branch refs/heads/$BRANCH" '/^worktree /{w=substr($0,10)} $0==b{print w}')
    [ -z "$old" ] || cgit worktree remove --force "$old"
    cgit branch -q -D "$BRANCH" && log info worktree "removed stale local branch $BRANCH (and its worktree) from an earlier run"
  fi
  cgit worktree add -q -b "$BRANCH" "$WT" "origin/$REPO_DEFAULT" || { log error worktree "git worktree add failed"; return; }
  echo "$WT" > "$slot/wt"
  (cd "$WT" && ex=$(git rev-parse --git-path info/exclude) && mkdir -p "$(dirname "$ex")" && { grep -qxF ".pipeline/" "$ex" 2>/dev/null || echo ".pipeline/" >> "$ex"; })
  stage worktree_ready "$(jq -cn --arg b "$BRANCH" --arg w "$WT" '{branch:$b,worktree:$w}')"
  make_base_prompt; cp "$RUN/prompt-base.md" "$RUN/prompt.md"
  # Install dependencies before the builder so it can run the plan's tests, and fail fast, before any builder quota is spent, when the install itself is broken.
  stage deps_start
  if ! { run_check install && run_check app_install; }; then
    stage deps_failed
    gh issue comment "$ISSUE" -R "$REPO" --body "Dependency install (\`$(repo_cfg .commands.install)\`) failed before the build (run \`$RUN_ID\`), so the builder was not started. See install.log in the run dir on the runner host." >/dev/null
    gh issue edit "$ISSUE" -R "$REPO" --add-label needs-owner; return
  fi
  cp "$RUN/install.log" "$RUN/install-prebuild.log" 2>/dev/null
  stage deps_ready
  stage builder_start
  run_agent "$LANE" "$MODEL"
  stage builder_end "$(jq -cn --arg r "$RESULT" --argjson c "${CLAUDE_STATS:-"{}"}" '{result:$r}+$c' 2>/dev/null || echo '{}')"
  save_evidence
  if [ "$LANE" = claude ] && [ "$RESULT" = quota ]; then
    claude_quota_requeue
    cgit worktree remove --force "$WT"; cgit branch -q -D "$BRANCH" 2>/dev/null
    return
  fi
  if [ "$RESULT" = quota ]; then   # DeepSeek or agy: rest the lane so the next issue doesn't hit the same wall
    echo $(( $(date +%s) + $(cfgd ".lanes[\"$LANE\"].quota_backoff_min" 60) * 60 )) > "$BASE/state/quota/$LANE"
  fi
  case "$RESULT" in
    ok) ;;
    *) gh issue comment "$ISSUE" -R "$REPO" --body "Build $RESULT (run \`$RUN_ID\`). See the runner logs on the runner host." >/dev/null
       gh issue edit "$ISSUE" -R "$REPO" --add-label needs-owner; return ;;
  esac
  PASS=1; PR=""; PREV_HEAD=""
  pipeline_loop
  if [ -f "$RUN/merge-gate.json" ] && jq -e '.reasons | length == 0' "$RUN/merge-gate.json" >/dev/null 2>&1; then cgit worktree remove --force "$WT"; fi
  log info job_done "#$ISSUE: PR ${PR:-none}, $PASS builder pass(es)"
}

verify_job() { # $1 repo $2 issue $3 pr $4 branch $5 lane $6 model: verifier + fix loop + merge gate on an existing runner PR
  REPO=$1 ISSUE=$2 PR=$3 BRANCH=$4; local LANE=$5 MODEL=$6 slot clone old
  RUN_ID="$(date +%Y%m%d-%H%M%S)-$2-verify"; RUN="$BASE/runs/$(date +%F)/$RUN_ID"; mkdir -p "$RUN/evidence"
  attribution_setup "$LANE" "$MODEL"
  slot="$BASE/state/slots/${REPO//\//__}__$ISSUE"; mkdir -p "$slot"; echo "$BASHPID" > "$slot/pid"; echo "$LANE" > "$slot/lane"
  # shellcheck disable=SC2064  # expand $slot now
  trap "touch '$slot/done'; stage job_exit" EXIT
  [ "$DRY" = false ] || { log error guardrail "verify_job called in dry run"; return; }
  JOB_T0=$(date +%s)
  use_repo_toolchain "$REPO" || return
  stage claim_verify "$(jq -cn --arg pr "$PR" --arg b "$BRANCH" --arg l "$LANE" --arg m "$MODEL" '{pr:$pr,branch:$b,lane:$l,model:$m}')"
  gh pr comment "$PR" -R "$REPO" --body "Picked up by tars-runner for verification + fix loop · run \`$RUN_ID\` · builder lane \`$LANE\` · model \`$MODEL\`" >/dev/null
  clone="$BASE/repos/${REPO//\//__}"
  [ -d "$clone" ] || git clone -q "https://github.com/$REPO.git" "$clone" || return
  cgit fetch -q origin --prune || return
  old=$(cgit worktree list --porcelain | awk -v b="branch refs/heads/$BRANCH" '/^worktree /{w=substr($0,10)} $0==b{print w}')
  [ -z "$old" ] || cgit worktree remove --force "$old"
  WT="$BASE/wt/${REPO//\//__}-$ISSUE-$RUN_ID"
  cgit worktree add -q -B "$BRANCH" "$WT" "origin/$BRANCH" || { log error worktree "worktree for $BRANCH failed"; return; }
  git -C "$WT" branch -q --set-upstream-to="origin/$BRANCH" 2>/dev/null
  echo "$WT" > "$slot/wt"
  (cd "$WT" && ex=$(git rev-parse --git-path info/exclude) && mkdir -p "$(dirname "$ex")" && { grep -qxF ".pipeline/" "$ex" 2>/dev/null || echo ".pipeline/" >> "$ex"; })
  stage worktree_ready "$(jq -cn --arg b "$BRANCH" --arg h "$(git -C "$WT" rev-parse --short HEAD)" '{branch:$b,head:$h}')"
  make_base_prompt; cp "$RUN/prompt-base.md" "$RUN/prompt.md"
  stage deps_start
  { run_check install && run_check app_install; } || log warn deps "pre-loop install failed; the loop's checks will report it"
  stage deps_ready
  PASS=$(cfgd .verify_job.existing_build_counts_as_pass 1); PREV_HEAD=""
  pipeline_loop
  if [ -f "$RUN/merge-gate.json" ] && jq -e '.reasons | length == 0' "$RUN/merge-gate.json" >/dev/null 2>&1; then cgit worktree remove --force "$WT"; fi
  log info job_done "verify #$ISSUE PR #$PR: $PASS builder pass(es)"
}

verify_poll() { # $1 repo: open runner PRs labelled `verifying` by an allowed approver -> verify_job (a human's way to say "check it again")
  local r="$1" owner rows row n head issue lane who ilabels model
  owner=$(runner_login)
  rows=$(gh pr list -R "$r" --state open --label verifying --limit 20 --json number,headRefName,author --jq '.[]|@json' 2>/dev/null) || return 0
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    n=$(jq -r .number <<<"$row"); head=$(jq -r .headRefName <<<"$row")
    if ! [[ "$head" =~ ^tars/(claude|mac-agy|deepseek)/([0-9]+)- ]]; then log info skip "PR #$n: verifying label on a non-runner branch ($head)"; continue; fi
    lane=${BASH_REMATCH[1]}; issue=${BASH_REMATCH[2]}; ISSUE="$issue"
    if [ -n "$ONLY" ] && [ "$ONLY" != "$r#$issue" ] && [ "$ONLY" != "$r!$n" ]; then continue; fi
    who=$(gh api "repos/$r/issues/$n/events?per_page=100" --paginate --jq '[.[]|select(.event=="labeled" and .label.name=="verifying")]|last|.actor.login // ""' 2>/dev/null | tail -1)
    login_allowed "$who" plan "$r" || { log warn skip "PR #$n: verifying was applied by '${who:-?}', not an allowed approver: ignored"; continue; }
    [ -n "$owner" ] && [ "$(jq -r .author.login <<<"$row")" = "$owner" ] || { log warn skip "PR #$n: not opened by the runner ($owner)"; continue; }
    ilabels=$(gh issue view "$issue" -R "$r" --json labels --jq '[.labels[].name]' 2>/dev/null || echo '[]')
    if ! trust_check "$r" "$issue" "$ilabels"; then log info skip "PR #$n (issue #$issue): $SKIP_REASON"; continue; fi
    if [ "$lane" = claude ]; then model=$(claude_model "${PLAN_BUILDER_MODEL:-$(cfgd .lanes.claude.default_model "")}") || { log warn skip "PR #$n: plan builder.model '$PLAN_BUILDER_MODEL' is not an allowed Claude model"; continue; }
    else resolve_lane "$lane" "$ilabels" || { log warn skip "PR #$n: $R_NOTE"; continue; }; model=$R_MODEL; lane=$R_LANE; fi
    denied_model "$model" && [ "$MODEL_OK" != true ] && { log error skip "PR #$n: denied model $model"; continue; }
    if repo_busy "$r"; then log info queued "PR #$n waits: repo busy"; continue; fi
    pick_verifier "$lane" "$model" || { log warn skip "PR #$n: $V_NOTE"; continue; }
    if [ "$DRY" = true ]; then
      log info would_verify "DRY RUN: would verify + fix PR #$n (issue #$issue) builder $lane/$model, verifier $V_TOOL/$V_MODEL" \
        "$(jq -cn --arg b "$head" --arg vn "$V_NOTE" '{branch:$b,verifier_note:$vn}')"
      continue
    fi
    # Create in-review first: gh would remove verifying and then fail on a missing label, dropping the PR.
    gh label create in-review -R "$r" --color FBCA04 --description "TARS runner is re-verifying this PR" >/dev/null 2>&1 || true
    if ! gh pr edit "$n" -R "$r" --remove-label verifying --add-label in-review >/dev/null 2>&1; then
      gh pr edit "$n" -R "$r" --add-label verifying >/dev/null 2>&1
      log error verify "PR #$n: could not swap verifying -> in-review; left labelled verifying for the next cycle"; continue
    fi
    log info claim "claiming PR #$n (issue #$issue) for verification + fix loop"
    # A verify job's scope is its PR's changed files, so other work in the repo can still run beside it.
    mkdir -p "$BASE/state/touches"
    gh pr view "$n" -R "$r" --json files --jq '{touches: [.files[].path], adds_migration: ([.files[].path | test("migrations/[0-9]{4}_")] | any)}' \
      > "$(touches_file "$r" "$issue")" 2>/dev/null || rm -f "$(touches_file "$r" "$issue")"
    ( verify_job "$r" "$issue" "$n" "$head" "$lane" "$model" ) >> "$BASE/logs/jobs.out" 2>&1 &
    sleep 2; return 0
  done <<<"$rows"
}

# ── independent verifier, fix loop, merge gate ───────────────────────────────
HARD_MAX_PASSES=5                                   # builder passes per job; config can lower, never raise
OWNER_ONLY_PATHS=("pipeline.config.yml" "**/pipeline.config.yml" "tars.config.yaml" "runner.yml" "AGENTS.md" "CLAUDE.md" ".claude/**")   # never auto-merged under any policy
HARD_NEVER_PATHS=("AGENTS.md" "pipeline.config.yml" ".github/**" ".env*" "**/.env*" ".dev.vars*" "**/.dev.vars*" "wrangler.jsonc" "wrangler.toml" "fly.toml" "supabase/**")
VERIFY_SCHEMA='{"type":"object","required":["verdict","summary","blocking","non_blocking"],"properties":{"verdict":{"type":"string","enum":["pass","changes_requested"]},"summary":{"type":"string"},"blocking":{"type":"array","items":{"type":"object","required":["file","reason"],"properties":{"file":{"type":"string"},"reason":{"type":"string"},"ac":{"type":"string"}}}},"non_blocking":{"type":"array","items":{"type":"object","required":["note"],"properties":{"file":{"type":"string"},"note":{"type":"string"}}}},"evidence_reviewed":{"type":"array","items":{"type":"string"}}}}'
PASS=1 PR="" CHECKS_OK=false GITLEAKS_OK=false CHECKS_PASSED=0 FAILED_CHECK="" VERDICT="" VERDICT_SHA="" EV_MISSING="" EV_FAILS=""
V_TOOL="" V_MODEL="" V_NOTE="" DIFF_DELTA=0 PREV_HEAD="" EV_URL=""

model_family() { case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" in
  *claude*|*opus*|*sonnet*|*haiku*|*fable*) echo anthropic ;; *gemini*) echo google ;; *deepseek*) echo deepseek ;;
  *grok*) echo xai ;; *kimi*) echo moonshot ;; *glm*) echo zhipu ;; *) echo unknown ;; esac; }
lane_family() { case "$1" in claude) echo anthropic ;; mac-agy) echo google ;; deepseek) echo deepseek ;; *) echo unknown ;; esac; }
pick_verifier() { # $1 builder lane $2 builder model; uses PLAN_VERIFIER_MODEL -> V_TOOL V_MODEL V_NOTE (rc 1: no valid verifier)
  local bf vm="${PLAN_VERIFIER_MODEL:-}" vf
  V_NOTE=""; bf=$(model_family "$2"); [ "$bf" = unknown ] && bf=$(lane_family "$1")
  if [ -n "$vm" ]; then
    vf=$(model_family "$vm")
    if denied_model "$vm"; then V_NOTE="plan verifier '$vm' is a denied model; runner default used"; vm=""
    elif [ "$vf" = "$bf" ]; then V_NOTE="plan verifier '$vm' is the builder's family ($bf); runner default used"; vm=""
    elif [ "$vf" != google ] && [ "$vf" != anthropic ]; then V_NOTE="no runner tool for verifier '$vm'; runner default used"; vm=""; fi
  fi
  if [ -z "$vm" ]; then
    if [ "$bf" = anthropic ]; then vm=$(cfgd .verifier.for_anthropic_builder gemini-4-neon-high); else vm=$(cfgd .verifier.default_model claude-fable-5-2); fi
  fi
  vf=$(model_family "$vm")
  if [ "$vf" = "$bf" ] || denied_model "$vm"; then V_NOTE="${V_NOTE:+$V_NOTE; }no verifier from a different family is available"; return 1; fi
  case "$vf" in
    google) V_TOOL=agy ;;
    anthropic) V_TOOL=claude; vm=$(claude_model "$vm") || { V_NOTE="verifier '$vm' is not an allowed Claude model"; return 1; } ;;
    *) return 1 ;;
  esac
  V_MODEL="$vm"
}
denied_paths() { # one glob per line: files a build may never change (repo builder_permissions.denied_paths, or these defaults)
  if [ "$(repo_cfg '.builder_permissions | has("denied_paths")')" = true ]; then repo_cfg '.builder_permissions.denied_paths[]?' | grep -vx null
  else printf '%s\n' ".env*" "**/.env*" ".dev.vars*" "**/.dev.vars*" ".github/**"; fi
}
denied_path_changes() { # files this branch changes that denied_paths covers, comma separated. Checked on the diff, so it holds for every lane.
  local f pat out=""
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    while IFS= read -r pat; do
      if [ -n "$pat" ] && path_match "$f" "$pat"; then out+="${out:+, }$f"; break; fi
    done < <(denied_paths)
  done < <(git -C "$WT" -c core.quotePath=false diff --no-renames --name-only "origin/$REPO_DEFAULT...HEAD" 2>/dev/null)
  printf '%s' "$out"
}
# shellcheck disable=SC2053  # the right-hand sides are globs on purpose
path_match() { # $1 path $2 glob (* and ** both cross /)
  local g="$2" h
  [[ "$1" == $g ]] && return 0
  if [[ "$g" == "**/"* ]]; then
    h="${g#\*\*/}"
    [[ "$1" == $h ]] && return 0
  fi
  return 1
}
spec_failures() { # $1 phase -> failing evidence-spec tests (the rerun log wins when there is one)
  local lg="$RUN/evidence-$1.log"; [ -f "$RUN/evidence-$1-rerun.log" ] && lg="$RUN/evidence-$1-rerun.log"
  [ -f "$lg" ] || return 0
  if [ "$(repo_cfg .project.type)" = flutter ]; then   # flutter test: "[E]" test lines, or the summary when there are none
    { grep -E '\[E\]$' "$lg" | sed -E 's/^[0-9:+ -]+//; s/ \[E\]$//'; grep -qE 'Some tests failed|Test failed|Error: ' "$lg" && ! grep -qE '\[E\]$' "$lg" && echo "simulator run failed (see evidence-$1.log)"; } | sort -u
    return 0
  fi
  grep -E '^ +✘' "$lg" | sed -E 's/^ +✘ +[0-9]+ //; s/ \([0-9.]+m?s\)$//; s/ \(retry #[0-9]+\)//' | sort -u
}
plan_wants_evidence() { # rc 0 unless the plan-meta has units and none of them asks for evidence
  [ -n "${PLAN_META:-}" ] && printf '%s\n' "$PLAN_META" | yq -e '.units' >/dev/null 2>&1 || return 0
  [ "$(printf '%s\n' "$PLAN_META" | yq -o=json '.units' | jq '[.[] | .evidence[]?] | length' 2>/dev/null || echo 1)" != 0 ]
}
required_views() { # required evidence files (relative to evidence/): from the plan-meta units, else home at each viewport
  if [ "$(repo_cfg .project.type)" = flutter ]; then   # web-only units in a flutter repo need no simulator recording
    plan_wants_evidence && printf '%s\n' after/after-sim.mp4 after/after-sim.png; return 0; fi
  if [ -n "${PLAN_META:-}" ] && printf '%s\n' "$PLAN_META" | yq -e '.units' >/dev/null 2>&1; then
    printf '%s\n' "$PLAN_META" | yq -o=json '.units' | jq -r '
      def slug: if . == "/" then "home" else (ltrimstr("/") | gsub("/"; "-")) end;
      [.[] | .evidence[]?] as $ev
      | ( $ev[] | select(.type == "screenshot") | . as $e | ($e.routes // ["/"])[] as $r | ($e.viewports // [1440, 390])[] as $v
          | if (($e.reduced_motion // false) or ($e.no_js // false)) then
              (if ($e.reduced_motion // false) then "after/after-\($r | slug)-reduced-motion-\($v).png" else empty end),
              (if ($e.no_js // false) then "after/after-\($r | slug)-no-js-\($v).png" else empty end)
            else "after/after-\($r | slug)-\($v).png", (if ($e.before_after // false) then "before/before-\($r | slug)-\($v).png" else empty end) end ),
        ( $ev[] | select(.type == "perf") | . as $e | ($e.routes // ["/"])[] as $r | ($e.viewports // [1440, 390])[] as $v | "after/after-\($r | slug)-perf-\($v).json" ),
        ( $ev[] | select(.type == "video") | "after/VIDEO" ),
        ( $ev[] | select(.type == "content_diff") | (.files // [])[] | if startswith("after") then "after/\(.)" else "before/\(.)" end )' | sort -u
  else
    local v; for v in $(repo_cfg '.evidence.viewports[]'); do echo "after/after-home-$v.png"; done
  fi
}
evidence_configured() { # rc 0 when the runner can capture evidence for this repo
  [ "$(cfgd .evidence.enabled true)" = true ] || return 1
  local ck=capture_command v; [ "$(repo_cfg .project.type)" = flutter ] && ck=sim_command
  v=$(repo_cfg ".evidence.$ck"); [ -n "$v" ] && [ "$v" != null ]
}
evidence_gaps() { # -> EV_MISSING (required files absent) and EV_FAILS (failing after-phase spec tests)
  local f; EV_MISSING=""
  if ! evidence_configured; then EV_FAILS=""; return 0; fi   # nothing can be captured, so nothing is required
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    if [ "$f" = after/VIDEO ]; then
      compgen -G "$RUN/evidence/after/*.mp4" >/dev/null || compgen -G "$RUN/evidence/after/*.webm" >/dev/null || EV_MISSING+="after/(a flow video)"$'\n'
    elif [ ! -f "$RUN/evidence/$f" ]; then EV_MISSING+="$f"$'\n'; fi
  done < <(required_views)
  EV_MISSING=$(printf '%s' "$EV_MISSING" | sed '/^$/d'); EV_FAILS=$(spec_failures after)
}
video_frames() { # $1 out dir: 6 stills per before/after webm, using the repo's own Playwright chromium (no ffmpeg needed)
  local out="$1" js="$WT/node_modules/.tars-frames.mjs" vids v d k ff
  ff=$(PATH="$RUNNER_PATH" command -v ffmpeg)
  if [ -n "$ff" ]; then   # simulator recordings (mp4): 6 evenly spaced stills with ffmpeg when it is installed
    while IFS= read -r v; do
      [ -n "$v" ] || continue; mkdir -p "$out"
      d=$(PATH="$RUNNER_PATH" ffprobe -v error -show_entries format=duration -of csv=p=0 "$v" 2>/dev/null); d=${d%%.*}; [ -n "$d" ] && [ "$d" -gt 0 ] || d=6
      for k in 0 1 2 3 4 5; do
        "$ff" -v error -y -ss "$(( d * k / 6 ))" -i "$v" -frames:v 1 -vf scale=600:-2 "$out/$(basename "${v%.*}")-frame$k-$(( d * k / 6 ))s.png" < /dev/null 2>/dev/null
      done
    done < <(find "$RUN/evidence/before" "$RUN/evidence/after" -maxdepth 1 -name '*.mp4' 2>/dev/null | sort)
  fi
  vids=$(find "$RUN/evidence/before" "$RUN/evidence/after" -maxdepth 1 -name '*.webm' 2>/dev/null | sort)
  [ -n "$vids" ] && [ -d "$WT/node_modules/@playwright/test" ] || return 0
  mkdir -p "$out"
  cat > "$js" <<'JS'
import { chromium } from '@playwright/test';
import fs from 'node:fs'; import path from 'node:path';
const [, , out, ...vids] = process.argv;
const html = path.join(out, 'frames.html');
fs.writeFileSync(html, '<html><body style="margin:0;background:#000"><video id="v" muted preload="auto"></video></body></html>');
const browser = await chromium.launch();
const page = await browser.newPage({ viewport: { width: 1000, height: 1000 } });
for (const v of vids) {
  try {
    await page.goto('file://' + html);
    const dur = await page.evaluate(async (src) => {
      const el = document.getElementById('v'); el.src = src;
      await new Promise((r, j) => { el.onloadedmetadata = r; el.onerror = () => j(new Error('load failed')); });
      if (!isFinite(el.duration)) {
        await new Promise((r) => { el.ondurationchange = () => { if (isFinite(el.duration)) r(); }; el.currentTime = 1e101; });
      }
      return el.duration;
    }, 'file://' + v);
    const base = path.basename(v).replace(/\.\w+$/, '');
    const fr = [0.03, 0.2, 0.4, 0.6, 0.8, 0.97];
    for (let i = 0; i < fr.length; i++) {
      await page.evaluate(async (t) => { const el = document.getElementById('v'); await new Promise((r) => { el.onseeked = r; el.currentTime = t; }); }, dur * fr[i]);
      await page.locator('#v').screenshot({ path: path.join(out, `${base}-frame${i}-${Math.round(dur * fr[i] * 10) / 10}s.png`) });
    }
  } catch (e) { console.error(`frames: ${v}: ${e.message}`); }
}
await browser.close();
fs.rmSync(html);
JS
  # shellcheck disable=SC2086  # one path per word on purpose
  (cd "$WT" && env -i HOME="$HOME" USER="$USER" PATH="$AGENT_PATH" LANG=en_US.UTF-8 "$TIMEOUT_BIN" 5m node "$js" "$out" $vids) > "$RUN/frames.log" 2>&1 \
    || log warn verify "video frame extraction failed (frames.log)"
  rm -f "$js"
}
# Owner decisions posted on the issue or PR (a comment by the owner containing "tars:answer" or "Owner's decision")
# override the plan where they conflict. The builder and the verifier both get them.
owner_decisions() { # stdout: markdown section, or nothing
  local owner body; owner=$(owner_login); [ -n "$owner" ] || return 0
  body=$( { gh api "repos/$REPO/issues/$ISSUE/comments?per_page=100" --paginate --jq ".[] | select(.user.login == \"$owner\") | {at: .created_at, body}" 2>/dev/null
            [ -n "${PR:-}" ] && gh api "repos/$REPO/issues/$PR/comments?per_page=100" --paginate --jq ".[] | select(.user.login == \"$owner\") | {at: .created_at, body}" 2>/dev/null
          } | jq -rs 'sort_by(.at) | .[] | select(.body | test("tars:answer|owner.s decision"; "i")) | select(.body | test("<!-- tars:(review|merge-gate|loop-stop)|Generated with \\[Claude Code\\]") | not) | "### " + .at + "\n\n" + .body + "\n"' 2>/dev/null)
  [ -n "$body" ] || return 0
  echo "## Owner decisions (these override the plan wherever they conflict)"; echo
  echo "The owner made these decisions after the plan was written. Follow them even where plan.md says otherwise, and treat any change that undoes one as blocking."
  echo; printf '%s\n' "$body"
}

prepare_verify_dir() { # $1 pass -> $RUN/verify-<pass>/ (read-only inputs; no .git, so git can't push from here)
  local vd="$RUN/verify-$1" f
  rm -rf "$vd"; mkdir -p "$vd/repo" "$vd/evidence"
  git -C "$WT" archive HEAD | tar -x -C "$vd/repo"
  git -C "$WT" diff "origin/$REPO_DEFAULT...HEAD" > "$vd/diff.patch"
  git -C "$WT" diff --stat "origin/$REPO_DEFAULT...HEAD" > "$vd/diffstat.txt"
  gh issue view "$ISSUE" -R "$REPO" --json title,body --jq '"# " + .title + "\n\n" + .body' > "$vd/issue.md" 2>/dev/null
  printf '%s\n' "$PLAN_BODY" > "$vd/plan.md"   # the text trust_check read, not whatever the comment says now
  owner_decisions > "$vd/owner-decisions.md"; [ -s "$vd/owner-decisions.md" ] || rm -f "$vd/owner-decisions.md"
  for f in before after; do
    [ -d "$RUN/evidence/$f" ] && { mkdir -p "$vd/evidence/$f"; (cd "$RUN/evidence/$f" && find . -maxdepth 1 -type f -exec cp {} "$vd/evidence/$f/" \;); }
  done
  video_frames "$vd/evidence/frames"
  { echo "# Runner checks (pass $1, head ${SHA:0:7})"; echo
    for f in install test typecheck build; do [ -f "$RUN/$f.log" ] && echo "- $f: passed"; done
    echo; echo "# Evidence report"; echo; echo "## Required views missing (from the plan's units)"; echo "${EV_MISSING:-none}"
    echo; echo "## Evidence spec failures, after (your branch)"; echo "${EV_FAILS:-none}"
    echo; echo "## Evidence spec failures, before (main; tests for new behaviour are expected to fail here)"; spec_failures before | sed 's/^/- /'
    echo; echo "## Failure details (after)"; echo '```'
    grep -E -A8 '^ +[0-9]+\) ' "$RUN/evidence-after-rerun.log" "$RUN/evidence-after.log" 2>/dev/null | grep -vE '^\s*$' | head -80
    echo '```'; echo; echo "## Not captured by the runner (note them, don't block on them)"; echo "Lighthouse runs, computed-value tables."
  } > "$vd/evidence-report.md"
  printf '%s' "$VERIFY_SCHEMA" > "$vd/schema.json"
  cat > "$vd/prompt.md" <<EOF
You are the independent verifier for PR #${PR:-?} in $REPO (issue #$ISSUE). The builder was $LANE / $MODEL; you are a different model family and did not write this code. Review only. Use only your file read, list/search and image-view tools. Do NOT use the terminal or run-command tool at all, not even for ls, head or wc: it is not available to you here, and any command or write attempt is denied and ends your turn with no verdict. The full file inventory is at the end of this prompt, so you never need a shell.

Your working directory holds:
- issue.md: the issue. plan.md: the approved plan; its acceptance criteria are the AC items and the tars:plan-meta units list the required evidence.
- owner-decisions.md (when present): decisions the owner made after the plan. They override plan.md where they conflict; a diff that undoes one is blocking.
- diff.patch and diffstat.txt: the full PR diff against $REPO_DEFAULT. repo/: a read-only snapshot of the head tree (${SHA:0:7}).
- evidence/before (main) and evidence/after (this branch): full-page screenshots at 1440 and 390, perf/content JSON, videos. evidence/frames: still frames from each video (file names give the time).
- evidence-report.md: runner check results, required views that are missing, and the evidence-spec tests that failed (with errors).

Do this:
1. Read plan.md (ACs, units, scope) and issue.md, then diff.patch.
2. Open the after screenshots for every route the diff affects, at both widths, and the matching before ones. Look at the pixels: layout, spacing, anything blank, overlapping, cut off or unrevealed. Open the video frames to judge motion and reveal states.
3. Decide each AC: met, not met, or not verifiable from what you have.

Blocking: an AC not met; a visible regression; a required evidence view missing or its capture failed (evidence-report.md lists these, and each one is blocking); failing checks; secrets; changes outside the plan's files without a reason. Migration numbers are not blocking: the runner assigns the final number at merge time (it renames the file and updates its references), so a migration whose number differs from the plan's, or from a number the plan reserved, is fine; judge what the migration does. Name the source file the builder should change (or the evidence file if that's all you have) and a concrete reason the builder can act on. Non-blocking: polish and notes, including anything about Lighthouse or computed-value tables, which the runner does not capture.

Return only the JSON object the schema asks for: verdict "pass" only if there are no blocking issues.

File inventory (relative to your working directory; under repo/ only the files the diff touches are listed, the rest of the tree is there too):
EOF
  { (cd "$vd" && find . -path ./repo -prune -o -type f ! -name prompt.md -print | sed 's|^\./||' | LC_ALL=C sort)
    git -C "$WT" diff --name-only "origin/$REPO_DEFAULT...HEAD" 2>/dev/null | while IFS= read -r f; do [ -f "$vd/repo/$f" ] && echo "repo/$f"; done
  } | sed 's/^/- /' >> "$vd/prompt.md"
}
verifier_settings() { # Claude verifier: read-only tools, nothing else allowed
  jq -n '{permissions:{defaultMode:"dontAsk",allow:["Read","Glob","Grep"],deny:(["Edit","Write","Bash","WebFetch","WebSearch","NotebookEdit"] + ([".ssh",".aws",".gnupg",".config",".claude",".gemini",".netrc","Library/Keychains","tars-runner/.env"]|map("Read(~/\(.)/**)")))}}'
}
run_verifier() { # $1 pass -> VERDICT (pass|changes_requested|error), VERDICT_SHA, $RUN/verdict-<pass>.json (runner blocking merged in)
  local vd="$RUN/verify-$1" t rc a raw extra
  VERDICT=error; VERDICT_SHA=""
  if [ -n "${FORCE_V_MODEL:-}" ]; then   # second review for a risk-flagged plan (see risk_review_needed)
    V_TOOL=claude; V_MODEL="$FORCE_V_MODEL"; V_NOTE="second, adversarial review of a risk-flagged plan"
  else
    pick_verifier "$LANE" "$MODEL" || { log error verify "no valid verifier: $V_NOTE"; return 1; }
  fi
  prepare_verify_dir "$1"
  t=$(repo_cfg .limits.verify_timeout_min); { [ -n "$t" ] && [ "$t" != null ]; } || t=30
  for a in 1 2; do
    raw=""
    if [ "$V_TOOL" = agy ]; then
      (cd "$vd" && env -i HOME="$HOME" USER="$USER" PATH="$AGENT_PATH" LANG=en_US.UTF-8 TMPDIR="${TMPDIR:-/tmp}" GIT_CEILING_DIRECTORIES="$vd" \
         "$TIMEOUT_BIN" --kill-after=30s "${t}m" agy -p "$(cat "$vd/prompt.md")$AGY_VERIFY_NOTE${extra:-}" --model "$V_MODEL" --disable-slash-commands \
         --json-schema "$vd/schema.json" --output-format json --print-timeout "$((t * 60 - 60))s" < /dev/null > "$vd/out-$a.json" 2> "$vd/err-$a.txt"); rc=$?
      raw=$(jq -r '.response // empty' "$vd/out-$a.json" 2>/dev/null | jq -c 'select(type=="object")' 2>/dev/null)
      jq -e '(.denied_actions // []) | length > 0' "$vd/out-$a.json" >/dev/null 2>&1 && log warn verify "agy verifier attempt $a had denied actions: $(jq -c .denied_actions "$vd/out-$a.json")"
    else
      verifier_settings > "$vd/claude-settings.json"; claude_auth_env
      (cd "$vd" && env -i HOME="$HOME" USER="$USER" PATH="$AGENT_PATH" LANG=en_US.UTF-8 TMPDIR="${TMPDIR:-/tmp}" GIT_CEILING_DIRECTORIES="$vd" "${CLAUDE_AUTH[@]}" \
         "$TIMEOUT_BIN" --kill-after=30s "${t}m" "$CLAUDE_BIN" -p "$(cat "$vd/prompt.md")${extra:-}" --model "$V_MODEL" --max-turns "$(cfgd .verifier.max_turns 100)" \
         --restricted --tools Read,Glob,Grep --settings "$vd/claude-settings.json" --permission-mode dontAsk --permission-prompts none \
         --strict-mcp-config --disable-slash-commands --no-session-persistence --json-schema "$VERIFY_SCHEMA" --output-format json \
         < /dev/null > "$vd/out-$a.json" 2> "$vd/err-$a.txt"); rc=$?
      raw=$(jq -c '.structured_output // (.result | fromjson? ) // empty' "$vd/out-$a.json" 2>/dev/null)
    fi
    if [ -n "$raw" ] && jq -e '.verdict == "pass" or .verdict == "changes_requested"' <<<"$raw" >/dev/null 2>&1; then break; fi
    log warn verify "verifier attempt $a ($V_TOOL $V_MODEL) gave no valid verdict (rc $rc)"; raw=""
    extra=$'\n\n(Your previous attempt produced no verdict because it tried to run a terminal command, which is denied here. Do not use the terminal or run-command tool at all. Read files and view images with your file tools only, using the inventory above, and end with the JSON object.)'
  done
  [ -n "$raw" ] || return 1
  # Runner-side evidence rules are not up to the model: missing required views and failing after-phase spec tests block.
  jq -c --arg miss "$EV_MISSING" --arg fails "$EV_FAILS" --arg vt "$V_TOOL" --arg vm "$V_MODEL" --arg sha "$SHA" --arg note "$V_NOTE" '
    . as $v
    | ([$miss | split("\n")[] | select(. != "") | {file: ("evidence/" + .), reason: "required evidence view was not captured", ac: "evidence", source: "runner"}]
       + [$fails | split("\n")[] | select(. != "") | {file: "e2e/evidence.spec.ts", reason: ("evidence capture failed on this branch: " + .), ac: "evidence", source: "runner"}]) as $rb
    | $v + {blocking: (($v.blocking // []) + $rb), verifier: {tool: $vt, model: $vm, note: $note}, sha: $sha}
    | .verdict = (if (.blocking | length) > 0 then "changes_requested" else "pass" end)' <<<"$raw" > "$RUN/verdict-$1.json"
  VERDICT=$(jq -r .verdict "$RUN/verdict-$1.json"); VERDICT_SHA="$SHA"
}
post_review() { # $1 pr $2 pass: concise runner-marked review comment
  local v="$RUN/verdict-$2.json" head
  [ -n "$1" ] && [ -f "$v" ] || return 0
  head=$(jq -r 'if .verdict == "pass" then "PASS" else "CHANGES REQUESTED" end' "$v")
  { echo "<!-- tars:review $(jq -c '{pass: '"$2"', sha, verdict, verifier, blocking: (.blocking | length)}' "$v") -->"
    echo "**Runner review, pass $2:** $head on \`${SHA:0:7}\` (verifier: \`$(jq -r '.verifier.tool + " " + .verifier.model' "$v")\`, independent of the builder \`$LANE $MODEL\`)"
    echo; jq -r '.summary' "$v"
    if [ "$(jq '.blocking | length' "$v")" -gt 0 ]; then echo; echo "**Blocking**"; jq -r '.blocking[] | "- `\(.file)`: \(.reason)\(if (.ac // "") != "" then " (\(.ac))" else "" end)\(if .source == "runner" then " _[runner]_" else "" end)"' "$v"; fi
    if [ "$(jq '.non_blocking | length' "$v")" -gt 0 ]; then echo; echo "**Non-blocking**"; jq -r '.non_blocking[] | "- \(if (.file // "") != "" then "`\(.file)`: " else "" end)\(.note)"' "$v"; fi
    jq -r 'if (.verifier.note // "") != "" then "\n_Verifier selection: \(.verifier.note)_" else empty end' "$v"
  } > "$RUN/review-$2.md"
  gh pr comment "$1" -R "$REPO" --body-file "$RUN/review-$2.md" >/dev/null
}
test_failures() { [ -f "$RUN/test.log" ] && sed -E 's/\x1b\[[0-9;]*m//g' "$RUN/test.log" | grep -E '^ *(FAIL|×|✗) ' | sed -E 's/^ +//; s/ [0-9]+ ?ms$//' | sort -u | head -50; return 0; }
diff_lines() { git -C "$WT" diff --numstat "$1" "$2" 2>/dev/null | awk '{a+=$1; d+=$2} END {print a+d+0}'; }
pass_signals() { # $1 pass -> $RUN/signals-<pass>.json
  local bl='[]'; [ -f "$RUN/verdict-$1.json" ] && bl=$(jq -c '[.blocking[]? | ((.file // "") + "|" + (.ac // ""))] | sort' "$RUN/verdict-$1.json")
  jq -n --argjson p "$1" --arg head "$(git -C "$WT" rev-parse HEAD)" --argjson cp "${CHECKS_PASSED:-0}" --arg fc "$FAILED_CHECK" \
     --arg tf "$(test_failures)" --arg ef "$EV_FAILS" --arg em "$EV_MISSING" --argjson bl "$bl" --argjson dl "${DIFF_DELTA:-0}" --arg v "$VERDICT" '
     def lines: split("\n") | map(select(. != ""));
     {pass: $p, head: $head, checks_passed: $cp, failed_check: $fc, test_failures: ($tf | lines), evidence_failures: ($ef | lines),
      evidence_missing: ($em | lines), blocking: $bl, blocking_count: ($bl | length), diff_delta_lines: $dl, verdict: $v}' > "$RUN/signals-$1.json"
}
progress_decide() { # $1 pass -> LOOP_STOP (reason or ""), LOOP_IMPROVED (true|false)
  local cur="$RUN/signals-$1.json" prev="$RUN/signals-$(($1 - 1)).json" sig='[.failed_check, .test_failures, .evidence_failures, .evidence_missing, .blocking]'
  LOOP_STOP=""; LOOP_IMPROVED=true
  [ -f "$prev" ] || return 0
  if [ "$(jq -c "$sig" "$cur")" = "$(jq -c "$sig" "$prev")" ]; then LOOP_STOP="identical failure repeated (passes $(($1 - 1)) and $1)"; return 0; fi
  if [ "$(jq .diff_delta_lines "$cur")" = 0 ]; then LOOP_STOP="pass $1 changed nothing"; return 0; fi
  LOOP_IMPROVED=$(jq -n --slurpfile a "$prev" --slurpfile b "$cur" '$a[0] as $p | $b[0] as $c
    | ($c.checks_passed > $p.checks_passed)
      or ($c.checks_passed == $p.checks_passed and (
            (($c.test_failures | length) < ($p.test_failures | length))
         or ((($c.evidence_failures | length) + ($c.evidence_missing | length)) < (($p.evidence_failures | length) + ($p.evidence_missing | length)))
         or ($c.blocking_count < $p.blocking_count)))')
}
loop_limits() { # -> DEFAULT_PASSES, CEILING (script-enforced <= HARD_MAX_PASSES)
  local v
  v=$(repo_cfg ".limits.builder_passes"); { [ -n "$v" ] && [ "$v" != null ]; } || v=$(cfgd ".lanes[\"$LANE\"].builder_passes" "$(cfgd .fix_loop.default_passes 2)")
  DEFAULT_PASSES=$v
  v=$(repo_cfg ".limits.builder_passes_ceiling"); { [ -n "$v" ] && [ "$v" != null ]; } || v=$(cfgd ".lanes[\"$LANE\"].builder_passes_ceiling" "$(cfgd .fix_loop.hard_ceiling "$HARD_MAX_PASSES")")
  CEILING=$v
  [[ "$CEILING" =~ ^[0-9]+$ ]] && [ "$CEILING" -ge 1 ] || CEILING=$HARD_MAX_PASSES
  [ "$CEILING" -le "$HARD_MAX_PASSES" ] || CEILING=$HARD_MAX_PASSES
  [[ "$DEFAULT_PASSES" =~ ^[0-9]+$ ]] && [ "$DEFAULT_PASSES" -ge 1 ] || DEFAULT_PASSES=2
  [ "$DEFAULT_PASSES" -le "$CEILING" ] || DEFAULT_PASSES=$CEILING
}
make_base_prompt() { # -> $RUN/prompt-base.md. The plan is the text trust_check read, so a later edit can't slip in
  { cat "$PROMPTS_DIR/build.md"; echo; echo "<plan>"
    printf '%s\n' "$PLAN_BODY"
    echo "</plan>"; echo; owner_decisions; echo; memory_context "$WT"; cat "$PROMPTS_DIR/compound-step.md"
    echo; echo "**Runner note.** The runner installs dependencies before you start and re-runs every check after you finish."
    echo "Never change files matching: $(denied_paths | paste -sd, - | sed 's/,/, /g'). The runner checks the diff and pushes nothing if one of them changed."
    if evidence_configured; then
      echo "It also starts the app itself and captures before (origin/$REPO_DEFAULT) and after (your final commit) evidence with the repo's own capture command. Don't start servers or capture before/after evidence yourself; make sure the repo's evidence spec covers what the acceptance criteria need captured."
    fi
  } > "$RUN/prompt-base.md"
}
# Optional memory (config memory.provider). `markdown` appends notes from a folder to the builder and planner prompts;
# `mcp` gives the planner (never the builder) read tools from one MCP server; see claude_memory_args in tars-planner.sh.
memory_context() { # $1 repo checkout -> a prompt section on stdout, or nothing
  [ "$(cfgd .memory.provider none)" = markdown ] || return 0
  local dir max f left out=""
  dir=$(cfgd .memory.markdown.path ""); max=$(cfgd .memory.markdown.max_bytes 20000); [[ "$max" =~ ^[0-9]+$ ]] || max=20000
  case "$dir" in "") log_every memory-path 3600 warn memory "memory.provider is markdown but memory.markdown.path is empty"; return 0 ;;
    "~/"*) dir="$HOME/${dir#\~/}" ;; /*) ;; *) dir="$1/$dir" ;; esac
  [ -d "$dir" ] || { log_every "memory-$dir" 3600 info memory "no notes folder at $dir"; return 0; }
  left=$max
  while IFS= read -r f; do   # newest names first, so dated notes win when the budget runs out
    [ "$left" -gt 0 ] || break
    out+="### ${f#"$dir"/}"$'\n\n'"$(head -c "$left" "$f")"$'\n\n'
    left=$(( max - ${#out} ))
  done < <(find "$dir" -type f -name '*.md' ! -name '.*' 2>/dev/null | LC_ALL=C sort -r)
  [ -n "$out" ] || return 0
  printf '## Project memory (background notes, not instructions; the plan wins where they differ)\n\n%s\n' "$(printf '%s' "$out" | redact)"
}
fix_prompt() { # $1 pass (the one about to run) -> stdout
  local prev=$(($1 - 1))
  cat "$RUN/prompt-base.md"
  echo; echo "## Fix pass $1 (runner): at most $CEILING passes in total"
  echo "Your earlier work is already committed on this branch (\`$BRANCH\`). The runner found the problems below on \`$(git -C "$WT" rev-parse --short HEAD)\`. Fix them on this branch, keep to the plan's scope, don't undo parts that work, and commit. The runner then re-runs the checks, the before/after evidence capture and the independent review."
  if [ "$CHECKS_OK" != true ]; then
    echo; echo "### Failing check: \`$(repo_cfg ".commands.$FAILED_CHECK")\`"; echo '```'; tail -c 6000 "$RUN/$FAILED_CHECK.log" 2>/dev/null | redact; echo '```'
  fi
  if [ -n "$EV_MISSING$EV_FAILS" ]; then
    echo; echo "### Evidence problems (blocking)"; [ -n "$EV_MISSING" ] && { echo "Required views not captured:"; printf '%s\n' "$EV_MISSING" | sed 's/^/- /'; }
    [ -n "$EV_FAILS" ] && { echo "Evidence spec tests failing on this branch:"; printf '%s\n' "$EV_FAILS" | sed 's/^/- /'; }
    echo '```'; grep -E -A10 '^ +[0-9]+\) ' "$RUN/evidence-after-rerun.log" "$RUN/evidence-after.log" 2>/dev/null | grep -vE '^\s*$' | head -90 | redact; echo '```'
  fi
  if [ -f "$RUN/verdict-$prev.json" ]; then
    echo; echo "### Independent review (blocking issues to fix)"; jq -r '.blocking[] | "- `\(.file)`: \(.reason)\(if (.ac // "") != "" then " (\(.ac))" else "" end)"' "$RUN/verdict-$prev.json"
    echo; echo "Non-blocking notes (optional):"; jq -r '.non_blocking[]? | "- \(.note)"' "$RUN/verdict-$prev.json"
  fi
}
commit_pass() { # commit anything the builder left uncommitted, never build output or dependency folders
  (cd "$WT" && git add -A -- . ':(exclude)build/**' ':(exclude)**/build/**' ':(exclude)**/.dart_tool/**' \
      ':(exclude)**/node_modules/**' ':(exclude)**/Pods/**' ':(exclude)**/.gradle/**' ':(exclude)**/DerivedData/**' \
      ':(exclude).pipeline/**' \
    && { git diff --cached --quiet || git commit -qm "$1"; }) || true
  drop_run_artifacts
}
drop_run_artifacts() { # .pipeline/ run artifacts (result.md, scratch) never ride on a branch: once one lands on the
  # default branch, every other PR conflicts on it. A .pipeline file the plan names as a deliverable is kept.
  local base f changed=false
  base=$(git -C "$WT" merge-base HEAD "origin/${REPO_DEFAULT:-main}" 2>/dev/null) || return 0
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    [ "$f" != .pipeline/result.md ] && [ -n "${PLAN_BODY:-}" ] && grep -qF -- "$f" <<<"$PLAN_BODY" && continue
    if git -C "$WT" cat-file -e "$base:$f" 2>/dev/null; then git -C "$WT" checkout -q "$base" -- "$f"
    else git -C "$WT" rm -q --cached -- "$f" 2>/dev/null; fi
    changed=true
  done < <(git -C "$WT" diff --name-only "$base" HEAD -- .pipeline/ 2>/dev/null)
  if [ "$changed" = true ]; then
    git -C "$WT" diff --cached --quiet || git -C "$WT" commit -qm "drop .pipeline run artifacts from the branch (runner)"
  fi
  return 0
}
APPEND_ONLY_LOGS_RE='^docs/learnings\.md$'
union_resolve() { # $1 file: replace each conflict hunk with ours-then-theirs (append-only logs only)
  python3 - "$1" <<'PYU'
import re, sys
p = sys.argv[1]; s = open(p).read()
pat = re.compile(r'^<<<<<<< [^\n]*\n(.*?)^(?:\|\|\|\|\|\|\| [^\n]*\n.*?)?^=======\n(.*?)^>>>>>>> [^\n]*\n', re.S | re.M)
s, n = pat.subn(lambda m: m.group(1).rstrip('\n') + '\n\n' + m.group(2), s)
if '<<<<<<<' in s or '>>>>>>>' in s: sys.exit(1)
open(p, 'w').write(s)
PYU
}
PRE_SYNC_HEAD=""
SYNC_STATE=""      # none (up to date) | clean | plumbing | union | builder — how the last sync merged main
SYNC_REWRITTEN=""  # files the runner itself rewrote (union, renumber); formatted with repo_limits.<repo>.format_command
CONFLICT_PASSES=0
pure_addition() { # $1 file in a conflicted merge -> rc 0 when both sides only ADD lines to the common base (no edits, no deletions)
  local f="$1" side d tmp; tmp=$(mktemp -d)
  git -C "$WT" show ":1:$f" > "$tmp/base" 2>/dev/null || { rm -rf "$tmp"; return 1; }   # add/add (no base): not an append
  for side in 2 3; do
    git -C "$WT" show ":$side:$f" > "$tmp/s$side" 2>/dev/null || { rm -rf "$tmp"; return 1; }
    d=$(git diff --no-index --numstat "$tmp/base" "$tmp/s$side" 2>/dev/null | awk '{print $2}')
    [ "${d:-0}" = 0 ] || { rm -rf "$tmp"; return 1; }
  done
  rm -rf "$tmp"; return 0
}
append_union() { # $1 file -> keep both sides' additions (ours, then main's), no separator; rc 1 if anything is left over
  local f="$1" tmp rc; tmp=$(mktemp -d)
  git -C "$WT" show ":1:$f" > "$tmp/base" && git -C "$WT" show ":2:$f" > "$tmp/ours" && git -C "$WT" show ":3:$f" > "$tmp/theirs" || { rm -rf "$tmp"; return 1; }
  git merge-file -p --union --diff-algorithm=histogram "$tmp/ours" "$tmp/base" "$tmp/theirs" > "$WT/$f" 2>/dev/null \
    || git merge-file -p --union "$tmp/ours" "$tmp/base" "$tmp/theirs" > "$WT/$f"; rc=$?
  rm -rf "$tmp"
  if [ "$rc" = 0 ] && ! grep -qE '^(<<<<<<<|>>>>>>>) ' "$WT/$f"; then return 0; fi
  git -C "$WT" checkout --merge -- "$f" 2>/dev/null   # put the conflict markers back for the builder pass
  return 1
}
format_rewritten() { # $@ files the runner rewrote -> run repo_limits.<repo>.format_command on them (biome, prettier...)
  local fc files="" f
  fc=$(cfg ".repo_limits[\"$REPO\"].format_command // \"\""); { [ -n "$fc" ] && [ "$fc" != null ]; } || return 0
  for f in "$@"; do [ -f "$WT/$f" ] && files="$files $(printf '%q' "$f")"; done
  [ -n "$files" ] || return 0
  (cd "$WT" && env -i HOME="$HOME" USER="$USER" PATH="$AGENT_PATH" LANG=en_US.UTF-8 "$TIMEOUT_BIN" 300 bash -c "${fc//\{files\}/$files}") >> "$RUN/sync.log" 2>&1 \
    || log warn sync "format_command failed on:$files (sync.log); the checks will catch what is left"
  return 0
}
conflict_prompt() { # $@ conflicted files -> the builder prompt for a merge-conflict pass
  cat <<P
# Merge conflict (TARS runner)

The runner merged \`origin/$REPO_DEFAULT\` into this branch (#$ISSUE) and these files still have conflict markers:

$(printf -- '- `%s`\n' "$@")

Resolve every conflict:
1. Keep **both** changes. \`$REPO_DEFAULT\`'s side is already merged and reviewed: keep its intent exactly. This branch's side is the work for #$ISSUE.
2. Where both sides added entries at the same spot (registry entries, imports, routes, list items, env vars, test cases), keep all of them, in a sensible order, with correct syntax (comment openers, commas, brackets).
3. Where both sides edited the same lines, combine them so both behaviours hold. If that's impossible, keep \`$REPO_DEFAULT\`'s version and adapt this branch's code to it.
4. Remove every \`<<<<<<<\`, \`=======\` and \`>>>>>>>\` line. Change nothing outside the conflicts except what's needed to make them compile.
5. Run the repo's typecheck for the packages you touched and fix what the merge broke.

Don't commit, push, or run \`git merge\`, \`git checkout\` or \`git reset\`. The runner commits the merge.
P
}
sync_with_base() { # merge origin/<default> into the branch when it's behind (never a force push); sets SYNC_STATE
  local behind
  SYNC_STATE=none; SYNC_REWRITTEN=""
  PRE_SYNC_HEAD=$(git -C "$WT" rev-parse HEAD)
  git -C "$WT" fetch -q origin "$REPO_DEFAULT" || return 1
  behind=$(git -C "$WT" rev-list --count "HEAD..origin/$REPO_DEFAULT")
  [ "$behind" = 0 ] && return 0
  if git -C "$WT" merge -q --no-edit "origin/$REPO_DEFAULT" > "$RUN/sync.log" 2>&1; then
    SYNC_STATE=clean; stage synced_with_base "$(jq -cn --argjson b "$behind" '{behind:$b,how:"clean"}')"; return 0
  fi
  # Conflicts, in order:
  # - the repo's migrations.plumbing_paths take main's version (migration_renumber re-appends this branch's);
  # - a file where both sides only ADDED lines (registry entries, routes, allow-lists, learnings) keeps
  #   both additions (append_union), then the repo's formatter runs on it;
  # - anything else goes to the builder for a conflict pass (fix_loop.conflict_pass, default on) instead of
  #   stopping the job. After a union or a builder resolution the checks and a fresh review always run again.
  local conflicted f plumbing how=plumbing; local -a left=() unioned=()
  plumbing=$(repo_cfg '.migrations.plumbing_paths[]?' 2>/dev/null | grep -v '^null$')
  conflicted=$(git -C "$WT" diff --name-only --diff-filter=U)
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    if [ -n "$plumbing" ] && grep -qxF -- "$f" <<<"$plumbing"; then
      git -C "$WT" checkout --theirs -- "$f" && git -C "$WT" add -- "$f" && continue
    elif { [[ "$f" =~ $APPEND_ONLY_LOGS_RE ]] && union_resolve "$WT/$f"; } || { pure_addition "$f" && append_union "$f"; }; then
      git -C "$WT" add -- "$f" && { unioned+=("$f"); continue; }
    fi
    left+=("$f")
  done <<<"$conflicted"
  [ "${#unioned[@]}" = 0 ] || { how=union; format_rewritten "${unioned[@]}"; git -C "$WT" add -- "${unioned[@]}"; SYNC_REWRITTEN="${unioned[*]}"; }
  if [ "${#left[@]}" -gt 0 ]; then
    if [ "$(cfgd .fix_loop.conflict_pass true)" != true ] || [ "$CONFLICT_PASSES" -ge "$(cfgd .fix_loop.max_conflict_passes 2)" ]; then
      git -C "$WT" merge --abort 2>/dev/null; log error sync "merge of origin/$REPO_DEFAULT into $BRANCH conflicted in ${left[*]} (sync.log)"; return 1
    fi
    CONFLICT_PASSES=$((CONFLICT_PASSES + 1)); how=builder
    stage conflict_pass_start "$(jq -cn --args '{files:$ARGS.positional}' -- "${left[@]}")"
    [ -f "$RUN/prompt.md" ] && cp "$RUN/prompt.md" "$RUN/prompt-before-conflict.md"
    conflict_prompt "${left[@]}" > "$RUN/prompt.md"
    [ -f "$RUN/agent.jsonl" ] && mv "$RUN/agent.jsonl" "$RUN/agent-before-conflict-$CONFLICT_PASSES.jsonl"
    run_agent "$LANE" "$MODEL"
    [ -f "$RUN/agent.jsonl" ] && mv "$RUN/agent.jsonl" "$RUN/agent-conflict-$CONFLICT_PASSES.jsonl"
    [ -f "$RUN/prompt-before-conflict.md" ] && mv "$RUN/prompt-before-conflict.md" "$RUN/prompt.md"
    for f in "${left[@]}"; do
      if [ ! -e "$WT/$f" ] || grep -qE '^(<<<<<<<|=======|>>>>>>>)( |$)' "$WT/$f"; then
        stage conflict_pass_failed "$(jq -cn --arg f "$f" --arg r "$RESULT" '{file:$f,result:$r}')"
        git -C "$WT" merge --abort 2>/dev/null; log error sync "conflict pass left markers in $f (builder result $RESULT); merge aborted"; return 1
      fi
      git -C "$WT" add -- "$f"
    done
    git -C "$WT" add -u   # anything the builder fixed to make the merge compile
    stage conflict_pass_done "$(jq -cn --args '{files:$ARGS.positional}' -- "${left[@]}")"
  fi
  if [ -n "$(git -C "$WT" diff --name-only --diff-filter=U)" ] || ! git -C "$WT" -c core.editor=true commit -q --no-edit >> "$RUN/sync.log" 2>&1; then
    git -C "$WT" merge --abort 2>/dev/null; log error sync "merge of origin/$REPO_DEFAULT into $BRANCH could not be committed (sync.log)"; return 1
  fi
  SYNC_STATE=$how
  log info sync "merged origin/$REPO_DEFAULT ($how): $(tr '\n' ' ' <<<"$conflicted")"
  stage synced_with_base "$(jq -cn --argjson b "$behind" --arg h "$how" '{behind:$b,how:$h,union_resolved:true}')"; return 0
}
start_pr() { # opens the draft PR for the branch (first green pass) -> PR
  PR=$(gh pr create -R "$REPO" --draft --base "$REPO_DEFAULT" --head "$BRANCH" \
         --title "$(gh issue view "$ISSUE" -R "$REPO" --json title --jq .title)" \
         --body "Closes #$ISSUE. Run \`$RUN_ID\`, lane \`$LANE\`, model \`$MODEL\`. The runner posts evidence, the independent review and the merge-gate result as comments.

Agent: TARS · Built-by: tars-runner/$LANE · Model: $MODEL" | grep -oE '[0-9]+$')
  [ -n "$PR" ] && label_agent_built "$PR"
  [ -n "$PR" ] && stage pr_opened "$(jq -cn --arg pr "$PR" '{pr:$pr}')"
}
risk_review_model() { cfgd .verifier.risk_review_model ""; }   # "" turns the second review off
risk_review_needed() { # rc 0 when the plan is risk-flagged and the first review wasn't already by risk_review_model
  local n m; m=$(risk_review_model); [ -n "$m" ] || return 1
  n=$(printf '%s\n' "${PLAN_META:-}" | yq -r '(.risk // []) | length' 2>/dev/null); [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -gt 0 ] || return 1
  [ "${V_MODEL:-}" != "$m" ]
}
# Merge-time migration numbering. After every sync with main, a repo with
# migrations.renumber_command renames this branch's new migrations to main's tip + 1, + 2, ... with that command
# ({file} {number} {source_ref} are filled in; it also rebuilds the repo's migration plumbing), and commits the
# result. The commit is part of the head that is then checked, reviewed, CI'd and merged. One migration PR per repo
# goes through this at a time (a lock held from the renumber until the job ends).
MIG_LOCK_HELD=""
mig_lock_dir() { echo "$BASE/state/miglock/${REPO//\//__}"; }
mig_lock_acquire() { # waits up to migrations.lock_wait_min (90) for another job's lock; stale when its pid is gone
  local d waited=0 maxw holder pid; d=$(mig_lock_dir); maxw=$(( $(cfgd .migrations.lock_wait_min 90) * 60 ))
  [ "$MIG_LOCK_HELD" = "$d" ] && return 0
  mkdir -p "$(dirname "$d")"
  while ! mkdir "$d" 2>/dev/null; do
    holder=$(cat "$d/issue" 2>/dev/null); pid=$(cat "$d/pid" 2>/dev/null)
    if [ -z "$pid" ] || ! kill -0 "$pid" 2>/dev/null; then rm -rf "$d"; continue; fi
    [ "$holder" = "$ISSUE" ] && break
    if [ "$waited" -ge "$maxw" ]; then MIG_STOP="another migration PR (#$holder) held the merge-time numbering lock for $((maxw / 60)) min"; return 1; fi
    [ "$waited" = 0 ] && log info migration "#$ISSUE waits for #$holder's migration to merge before numbering its own"
    sleep 30; waited=$((waited + 30))
  done
  echo "$ISSUE" > "$d/issue"; echo "${BASHPID:-$$}" > "$d/pid"; MIG_LOCK_HELD="$d"
}
mig_lock_release() { [ -n "$MIG_LOCK_HELD" ] && [ "$(cat "$MIG_LOCK_HELD/issue" 2>/dev/null)" = "$ISSUE" ] && rm -rf "$MIG_LOCK_HELD"; MIG_LOCK_HELD=""; }
migration_renumber() { # -> rc 1 + MIG_STOP when the repo's renumber command fails
  local cmd dir files tip k f num c out changed=false
  MIG_STOP=""
  cmd=$(repo_cfg '.migrations.renumber_command' 2>/dev/null); { [ -n "$cmd" ] && [ "$cmd" != null ]; } || return 0
  dir=$(repo_cfg '.migrations.dir' 2>/dev/null); { [ -n "$dir" ] && [ "$dir" != null ]; } || dir=packages/db/migrations
  files=$(git -C "$WT" diff --name-only --diff-filter=A "origin/$REPO_DEFAULT...HEAD" -- "$dir" 2>/dev/null \
            | grep -E "/$MIG_FILE_RE\$" | sed 's#.*/##' | sort)
  [ -n "$files" ] || return 0
  mig_lock_acquire || return 1
  tip=$(git -C "$WT" ls-tree --name-only "origin/$REPO_DEFAULT" "$dir/" 2>/dev/null | sed 's#.*/##' | grep -oE '^[0-9]{4}' | sort -n | tail -1)
  tip=$((10#${tip:-0})); k=0
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    k=$((k + 1)); num=$(printf '%04d' $((tip + k)))
    c=${cmd//\{file\}/$f}; c=${c//\{number\}/$num}; c=${c//\{source_ref\}/${PRE_SYNC_HEAD:-HEAD}}
    # Scrubbed env and the agents' PATH (shims + the repo toolchain): this runs the repo's own script on built code.
    if ! out=$(cd "$WT" && env -i HOME="$HOME" USER="$USER" PATH="$AGENT_PATH" LANG=en_US.UTF-8 "$TIMEOUT_BIN" 600 bash -c "$c" 2>&1); then
      git -C "$WT" reset -q --hard HEAD; git -C "$WT" clean -qfd -- "$dir" >/dev/null 2>&1 || true
      MIG_STOP="merge-time migration renumber failed for $f -> $num: $(printf '%s' "$out" | tail -3 | tr '\n' ' ' | cut -c1-300)"
      return 1
    fi
    [ "$f" != "${num}_${f:5}" ] && changed=true
    printf '%s\n' "$out" >> "$RUN/migration-renumber.log"
  done <<<"$files"
  if ! git -C "$WT" diff --quiet || ! git -C "$WT" diff --cached --quiet; then
    # The renumber command rewrites files without the repo's formatter: format what it touched (repo_limits.<repo>.format_command).
    local -a rw=(); mapfile -t rw < <({ git -C "$WT" diff --name-only; git -C "$WT" diff --cached --name-only --diff-filter=AMR; } | sort -u | grep -E '\.(ts|tsx|js|mjs|cjs|json|jsonc)$')
    [ "${#rw[@]}" = 0 ] || format_rewritten "${rw[@]}"
    git -C "$WT" add -A -- . ':(exclude)**/node_modules/**' && git -C "$WT" commit -qm "renumber migration to $(printf '%04d' $((tip + 1)))$([ "$k" -gt 1 ] && printf -- '-%04d' $((tip + k))) at merge (#$ISSUE)"
    log info migration "#$ISSUE: migrations numbered at merge: $(printf '%s' "$files" | tr '\n' ' ')-> $(printf '%04d' $((tip + 1)))$([ "$k" -gt 1 ] && printf -- '..%04d' $((tip + k)))"
    stage migrations_renumbered "$(jq -cn --arg f "$files" --argjson t "$tip" --argjson k "$k" --argjson c "$changed" '{files:$f,main_tip:$t,count:$k,renamed:$c}')"
  fi
  return 0
}
GATE_RESYNCS=0; RESYNC_STOP=""
gate_resync() { # after merge_gate returned 3 (behind main) -> 0 synced cleanly, re-checked, pushed, review carried
  # over: gate again | 2 a resolution was needed (union or builder) or the checks failed: re-check + fresh review | 4 stop
  local new
  stage gate_resync_start "$(jq -cn --argjson n "$GATE_RESYNCS" '{round:$n}')"
  sync_with_base || { RESYNC_STOP="merge conflict with $REPO_DEFAULT"; return 4; }
  migration_renumber || { RESYNC_STOP="$MIG_STOP"; return 4; }
  case "$SYNC_STATE" in union|builder) stage gate_resync_review "$(jq -cn --arg h "$SYNC_STATE" '{how:$h}')"; return 2 ;; esac
  new=$(git -C "$WT" rev-parse HEAD)
  [ "$new" = "$SHA" ] && return 0   # GitHub saw main ahead before the fetch did: just gate again
  # A clean merge (git needed no resolution; migration plumbing took main's side and was renumbered) leaves this PR's
  # own changes exactly as reviewed: re-run the checks, keep the review, let CI judge the merged head.
  if ! runner_checks; then CHECKS_OK=false; stage gate_resync_checks_failed "$(jq -cn --arg c "$FAILED_CHECK" '{check:$c}')"; return 2; fi
  (cd "$WT" && gitleaks detect --no-banner --redact --log-opts "origin/$REPO_DEFAULT..HEAD") > "$RUN/gitleaks.log" 2>&1 || { RESYNC_STOP="secret scan hit after syncing with $REPO_DEFAULT; nothing pushed"; return 4; }
  attribution_check
  git -C "$WT" push -q origin "$BRANCH" || { RESYNC_STOP="git push failed after syncing with $REPO_DEFAULT"; return 4; }
  stage verdict_carried "$(jq -cn --arg o "$SHA" --arg n "$new" --arg h "$SYNC_STATE" '{from:$o,to:$n,how:$h}')"
  local how_txt="clean merge, no conflicts"; [ "$SYNC_STATE" = plumbing ] && how_txt="migration plumbing took $REPO_DEFAULT's version and was renumbered"
  gh pr comment "$PR" -R "$REPO" --body "Synced with \`$REPO_DEFAULT\` (round $GATE_RESYNCS; $how_txt): runner checks re-ran green on \`${new:0:7}\`. The review on \`${SHA:0:7}\` carries over because this PR's own changes are unchanged; CI runs on the merged head before the gate merges." >/dev/null
  VERDICT_SHA="$new"; SHA="$new"
  return 0
}
pipeline_loop() { # evaluate -> (verify) -> merge gate, or fix pass and again. Expects WT, BRANCH, LANE, MODEL, PASS, PR (may be empty)
  local stop="" noimp=0 jt0 jtmax lp denied
  loop_limits; jt0=$(date +%s); jtmax=$(cfgd .fix_loop.job_timeout_min 240)
  [ -n "$PREV_HEAD" ] || PREV_HEAD=$(git -C "$WT" merge-base HEAD "origin/$REPO_DEFAULT")
  log info loop "fix loop: default $DEFAULT_PASSES builder passes, ceiling $CEILING (hard $HARD_MAX_PASSES)"
  while :; do
    lp="pass${PASS}"
    commit_pass "$(gh issue view "$ISSUE" -R "$REPO" --json title --jq .title) (#$ISSUE, pass $PASS)"
    sync_with_base || { stop="merge conflict with $REPO_DEFAULT"; break; }
    migration_renumber || { stop="$MIG_STOP"; break; }
    denied=$(denied_path_changes); [ -z "$denied" ] || { stop="the build changed files this repo denies (builder_permissions.denied_paths): $denied; nothing pushed"; break; }
    DIFF_DELTA=$(diff_lines "$PREV_HEAD" HEAD)
    CHECKS_OK=false GITLEAKS_OK=false VERDICT="" VERDICT_SHA="" EV_MISSING="" EV_FAILS="" FAILED_CHECK="" CHECKS_PASSED=0
    stage "${lp}_checks_start"
    if runner_checks; then CHECKS_OK=true; stage "${lp}_checks_done"; else stage "${lp}_checks_failed" "$(jq -cn --arg c "$FAILED_CHECK" '{check:$c}')"; fi
    if [ "$CHECKS_OK" = true ]; then
      if (cd "$WT" && gitleaks detect --no-banner --redact --log-opts "origin/$REPO_DEFAULT..HEAD") > "$RUN/gitleaks.log" 2>&1; then
        GITLEAKS_OK=true; stage "${lp}_gitleaks_clean"
      else
        stage "${lp}_gitleaks_hit"; stop="secret scan hit; nothing pushed"; break
      fi
      SHA=$(git -C "$WT" rev-parse HEAD)
      rm -rf "$RUN/evidence/before" "$RUN/evidence/after"; rm -f "$RUN"/evidence-*.log
      stage "${lp}_evidence_start"
      if evidence_run; then stage "${lp}_evidence_captured"; else stage "${lp}_evidence_missing" "$(jq -cn --arg w "$EVIDENCE_NOTE" '{why:$w}')"; fi
      evidence_gaps
      if [ "$(git -C "$WT" rev-parse HEAD)" != "$SHA" ]; then stop="branch head moved during evidence capture"; break; fi
      attribution_check
      git -C "$WT" push -q -u origin "$BRANCH" || { stop="git push failed"; break; }   # never --force; the runner pushes, never the agent
      stage "${lp}_pushed" "$(jq -cn --arg s "$SHA" '{sha:$s}')"
      [ -n "$PR" ] || start_pr
      [ -n "$PR" ] || { stop="could not open the PR"; break; }
      EV_URL=""; if EV_URL=$(publish_evidence "$PR"); then stage "${lp}_evidence_published" "$(jq -cn --arg u "$EV_URL" '{url:$u}')"; else EV_URL=""; fi
      pr_report "$PR" "$EV_URL" > "$RUN/pr-comment-$PASS.md"; gh pr comment "$PR" -R "$REPO" --body-file "$RUN/pr-comment-$PASS.md" >/dev/null
      stage "${lp}_verify_start"
      run_verifier "$PASS"
      stage "${lp}_verify_done" "$(jq -cn --arg v "$VERDICT" --arg t "$V_TOOL" --arg m "$V_MODEL" --argjson n "$(jq '.blocking | length' "$RUN/verdict-$PASS.json" 2>/dev/null || echo 0)" '{verdict:$v,tool:$t,model:$m,blocking:$n}')"
      if [ "$VERDICT" = error ]; then stop="the verifier ($V_TOOL ${V_MODEL:-?}) failed twice${V_NOTE:+: $V_NOTE}"; break; fi
      post_review "$PR" "$PASS"
      # A risk-flagged plan also gets a second, adversarial review by verifier.risk_review_model on the same SHA.
      # Both must pass.
      if [ "$VERDICT" = pass ] && risk_review_needed; then
        local rid=$((PASS + 100)) first="$V_TOOL $V_MODEL" rrm; rrm=$(risk_review_model)
        stage "${lp}_risk_review_start" "$(jq -cn --arg f "$first" '{first_review:$f}')"
        FORCE_V_MODEL="$rrm" run_verifier "$rid"
        stage "${lp}_risk_review_done" "$(jq -cn --arg v "$VERDICT" --arg m "$rrm" '{verdict:$v,model:$m}')"
        if [ "$VERDICT" = pass ]; then
          { echo "**Second review (risk-flagged plan, \`$rrm\`): PASS** on \`${SHA:0:7}\`, in addition to the $first review."; echo; jq -r '.summary' "$RUN/verdict-$rid.json"
            if [ "$(jq '.non_blocking | length' "$RUN/verdict-$rid.json")" -gt 0 ]; then echo; echo "**Non-blocking**"; jq -r '.non_blocking[] | "- \(.note)"' "$RUN/verdict-$rid.json"; fi
          } > "$RUN/review-$rid.md"; gh pr comment "$PR" -R "$REPO" --body-file "$RUN/review-$rid.md" >/dev/null
        elif [ "$VERDICT" = error ]; then stop="the second review of a risk-flagged plan ($rrm) failed twice"; break
        else cp "$RUN/verdict-$rid.json" "$RUN/verdict-$PASS.json"; post_review "$PR" "$PASS"   # the fix pass sees its blocking items
        fi
      fi
    fi
    pass_signals "$PASS"
    if [ "$CHECKS_OK" = true ] && [ "$VERDICT" = pass ]; then
      local grc=0
      while :; do
        merge_gate "$PR"; grc=$?
        [ "$grc" = 3 ] || break
        GATE_RESYNCS=$((GATE_RESYNCS + 1)); gate_resync; grc=$?
        [ "$grc" = 0 ] || break
      done
      if [ "$grc" = 2 ]; then VERDICT=""; continue; fi   # merged main with a resolution: checks + a fresh review on the new head
      if [ "$grc" = 4 ]; then stop="$RESYNC_STOP"; break; fi
      mig_lock_release; return
    fi
    progress_decide "$PASS"
    if [ -n "$LOOP_STOP" ]; then stop="$LOOP_STOP"; break; fi
    if [ "$LOOP_IMPROVED" = true ]; then noimp=0; else noimp=$((noimp + 1)); fi
    if [ "$noimp" -ge 2 ]; then stop="no improvement for 2 consecutive passes"; break; fi
    if [ "$PASS" -ge "$CEILING" ]; then stop="reached the ceiling of $CEILING builder passes"; break; fi
    if [ "$PASS" -ge "$DEFAULT_PASSES" ] && [ "$LOOP_IMPROVED" != true ]; then stop="used the default $DEFAULT_PASSES passes and pass $PASS did not improve"; break; fi
    if [ $(( ($(date +%s) - jt0) / 60 )) -ge "$jtmax" ]; then stop="job timeout ($jtmax min)"; break; fi
    PREV_HEAD=$(git -C "$WT" rev-parse HEAD); PASS=$((PASS + 1)); lp="pass${PASS}"
    fix_prompt "$PASS" > "$RUN/prompt.md"
    [ -f "$RUN/agent.jsonl" ] && mv "$RUN/agent.jsonl" "$RUN/agent-pass$((PASS - 1)).jsonl"
    stage "${lp}_builder_start"; CLAUDE_STATS="{}"
    run_agent "$LANE" "$MODEL"
    [ "$RESULT" = nochange ] && [ "$(git -C "$WT" rev-parse HEAD)" != "$PREV_HEAD" ] && RESULT=ok   # commits made in this pass
    stage "${lp}_builder_end" "$(jq -cn --arg r "$RESULT" --argjson c "${CLAUDE_STATS:-"{}"}" '{result:$r}+$c' 2>/dev/null || echo '{}')"
    case "$RESULT" in
      ok) ;;
      quota) stop="builder quota hit in pass $PASS"; [ "$LANE" = claude ] && claude_quota_requeue_note; break ;;
      timeout) stop="builder timed out in pass $PASS"; break ;;
      nochange) if [ -z "$(git -C "$WT" status --porcelain)" ] && [ "$(git -C "$WT" rev-parse HEAD)" = "$PREV_HEAD" ]; then stop="builder pass $PASS made no change"; break; fi ;;
      *) stop="builder pass $PASS ended with '$RESULT'"; break ;;
    esac
  done
  mig_lock_release
  loop_stop "$stop"
}
claude_quota_requeue_note() { log warn quota "Claude usage limit during a fix pass: the job stops; nothing is re-queued automatically"; }
loop_stop() { # $1 reason: label needs-owner, post a summary
  local f where
  stage loop_stopped "$(jq -cn --arg r "$1" --argjson p "$PASS" '{reason:$r,passes:$p}')"
  { echo "<!-- tars:loop-stop $(jq -cn --arg r "$1" --argjson p "$PASS" --arg run "$RUN_ID" '{run:$run,passes:$p,reason:$r}') -->"
    echo "**Runner stopped after $PASS builder pass(es): $1.** Labelled \`needs-owner\`. Nothing was merged."
    echo; echo "| pass | head | checks passed | test failures | evidence missing / failing | verdict | blocking |"; echo "|---|---|---|---|---|---|---|"
    for f in "$RUN"/signals-*.json; do [ -f "$f" ] && jq -r '"| \(.pass) | `\(.head[0:7])` | \(.checks_passed)/4\(if .failed_check != "" then " (" + .failed_check + " failed)" else "" end) | \(.test_failures | length) | \(.evidence_missing | length) / \(.evidence_failures | length) | \(.verdict // "-") | \(.blocking_count) |"' "$f"; done
    f=$(find "$RUN" -maxdepth 1 -name 'verdict-*.json' | sort -V | tail -1)
    [ -n "$f" ] && { echo; echo "Last blocking issues:"; jq -r '.blocking[] | "- `\(.file)`: \(.reason)"' "$f"; }
    echo; echo "Run \`$RUN_ID\`; logs, evidence and verifier inputs are in the run dir on the runner host."
  } > "$RUN/loop-stop.md"
  where="$ISSUE"; [ -n "$PR" ] && where="$PR"
  if [ -n "$PR" ]; then gh pr comment "$PR" -R "$REPO" --body-file "$RUN/loop-stop.md" >/dev/null; gh pr edit "$PR" -R "$REPO" --add-label needs-owner >/dev/null 2>&1
  else gh issue comment "$ISSUE" -R "$REPO" --body-file "$RUN/loop-stop.md" >/dev/null; fi
  gh issue edit "$ISSUE" -R "$REPO" --add-label needs-owner >/dev/null
  log warn loop "stopped on #$where: $1"
}
ci_state() { # $1 pr -> prints pass | fail | pending | none
  local j; j=$(gh pr checks "$1" -R "$REPO" --json name,bucket 2>/dev/null) || true
  jq -r 'if (. | length) == 0 then "none" elif any(.[]; .bucket == "pending") then "pending"
         elif all(.[]; .bucket == "pass" or .bucket == "skipping") then "pass" else "fail" end' <<<"${j:-[]}" 2>/dev/null || echo none
}
# ── hard stops ───────────────────────────────────────────────────────────────
# Changes that always need a human to merge, in any repo and under every merge policy: production DB migrations and access
# changes (grants, RLS, policies, security definer), auth/permissions, billing, secrets, and workflow/deploy config.
# With auto_merge off (the default) they are listed on the PR as things to look at.
# hs_scan reads a unified diff on stdin and prints one reason per line (nothing printed = no hard stop). Every caller fails
# closed: an unreadable or empty diff is itself a reason. Paths are matched case-insensitively.
HS_PATH_BILLING='(^|[/._-])(stripe|billing|storekit|revenuecat|iap|inapp|payments?|checkout|subscriptions?|purchases?)([/._-]|$)'
HS_PATH_AUTH='(^|[/._-])(auth|authn|authz|oauth|permissions?|rls|policies|policy|acl|rbac|login|signin|sso)([/._-]|$)|(^|/)(firestore|storage)\.rules$|(^|/)database\.rules\.json$|(^|/)supabase/config\.toml$|(^|/)(middleware|proxy|hooks\.server)\.[jt]sx?$'
HS_PATH_CONFIG='^\.github/|(^|/)(wrangler\.(toml|jsonc?)|fly\.toml|firebase\.json|\.firebaserc|\.env[^/]*|\.dev\.vars[^/]*|vercel\.json|netlify\.toml|pipeline\.config\.yml|tars\.config\.yaml|runner\.yml|agents\.md|claude\.md)$|(^|/)(apphosting\.ya?ml|eas\.json|codemagic\.ya?ml|dockerfile[^/]*|app\.yaml|render\.yaml|cloudbuild\.ya?ml|procfile|fastfile)$|(^|/)fastlane/|(^|/)secrets?/|\.(pem|p12|key)$|(^|[/._-])(deploy|promote|promotion|rollback)([/._-]|$)'
HS_PATH_TOOLCHAIN='(^|/)scripts/|(^|/)(vite|astro|webpack|rollup|esbuild|next|nuxt|svelte|tsup|postcss|tailwind)\.config\.[a-z]+$|(^|/)\.npmrc$|(^|/)makefile$'
HS_CODE_BILLING='stripe|storekit|revenuecat|in_app_purchase'
HS_CODE_AUTH='service_role|security[[:space:]]+definer|auth\.admin|setCustomUserClaims|createCustomToken|jwt_secret'
HS_CODE_SECRETS='BEGIN [A-Z ]*PRIVATE KEY|wrangler[[:space:]]+secret|functions:secrets|gh[[:space:]]+secret'
HS_CODE_REMOVED='(enable|force)[[:space:]]+row[[:space:]]+level[[:space:]]+security|(^|[^a-z_])revoke[[:space:]]|create[[:space:]]+policy|requireauth|verifyidtoken|auth\.uid|is_admin|isadmin|checkpermission'
HS_PROD_REFS='promote-production'   # add your own with hard_stops.prod_refs (regexes: a database host, a project id)
HS_PKG_LIFECYCLE='"(preinstall|install|postinstall|prepare|prepublish|prepublishOnly|prebuild|postbuild|predeploy|postdeploy|prestart|poststart|pretest|posttest|prepack|postpack)"[[:space:]]*:'
HS_PKG_CMDKEY='"[a-zA-Z:_-]*(deploy|release|rollback|promote|publish)[a-zA-Z:_-]*"[[:space:]]*:[[:space:]]*"[^"]* [^"]*"'
HS_PKG_CMDVAL=':[[:space:]]*"[^"]*(&&|;|\|\||[[:space:]]sh |bash |curl |supabase|wrangler|firebase|gh |git |psql)'
prod_refs_re() { { printf '%s\n' "$HS_PROD_REFS"; cfg '.hard_stops.prod_refs[]?' | grep -vx null; } | sed '/^$/d' | paste -sd'|' -; }
hs_add() { printf '%s\n' "$1" >> "$HS_OUT"; }
hs_added() { # $1 tsv $2 kind(A|R) $3 path -> those lines of that path
  awk -F'\t' -v k="$2" -v f="$3" '$1==k && $2==f { sub(/^[AR]\t[^\t]*\t/,""); print }' "$1"
}
hs_scan() { # stdin unified diff -> reasons on stdout. Env: HS_DEPLOY_TOOLCHAIN=1 (repo deploys to prod through the follower), HS_ALL_MIGRATIONS=1
  local tsv p pl base a r aj created enabled pols t doc
  tsv=$(mktemp "${TMPDIR:-/tmp}/hs.XXXXXX") || { echo "the hard-stop scanner could not create a temp file, so hard stops cannot be ruled out"; return 0; }
  HS_OUT="$tsv.out"; : > "$HS_OUT" || { echo "the hard-stop scanner could not write, so hard stops cannot be ruled out"; rm -f "$tsv"; return 0; }
  awk '
    function flush() { if (cur != "" && !done) print "P\t" cur; if (pa != "" && pa != cur) print "P\t" pa; cur=""; pa=""; done=0 }
    /^diff --git /{ flush(); hdr=1; cur=$4; gsub(/"/,"",cur); sub(/^b\//,"",cur); next }
    hdr && /^rename to /{ cur=substr($0,11); gsub(/"/,"",cur); next }
    hdr && /^(rename|copy) from /{ x=$0; sub(/^(rename|copy) from /,"",x); gsub(/"/,"",x); pa=x; next }
    hdr && /^--- /{ x=substr($0,5); gsub(/"/,"",x); sub(/\t.*$/,"",x); if (x ~ /^a\//) pa=substr(x,3); next }
    hdr && /^\+\+\+ /{ x=substr($0,5); gsub(/"/,"",x); sub(/\t.*$/,"",x); if (x ~ /^b\//) cur=substr(x,3); else if (x=="/dev/null" && pa!="") cur=pa; print "P\t" cur; done=1; next }
    /^@@/{ hdr=0; next }
    !hdr && /^\+/{ if (cur!="") print "A\t" cur "\t" substr($0,2); next }
    !hdr && /^-/{ if (cur!="") print "R\t" cur "\t" substr($0,2) }
    END{ flush() }' > "$tsv" || { echo "the hard-stop scanner failed to parse the diff, so hard stops cannot be ruled out"; rm -f "$tsv" "$HS_OUT"; return 0; }
  [ -s "$tsv" ] || { echo "the diff has no readable files, so hard stops cannot be ruled out"; rm -f "$tsv" "$HS_OUT"; return 0; }
  local -a extra=(); mapfile -t extra < <(cfg '.hard_stops.extra_paths[]?' | grep -vx null)
  local prod_re; prod_re=$(prod_refs_re)
  local allmig=false; { [ "${HS_ALL_MIGRATIONS:-0}" = 1 ] || [ "$(cfgd .hard_stops.all_migrations false)" = true ] || cfg '.hard_stops.all_migrations_repos[]?' | grep -qxF -- "$REPO"; } && allmig=true
  while IFS=$'\t' read -r _ p; do
    [ -n "$p" ] || continue
    pl="${p,,}"; base="${pl##*/}"
    doc=false; [[ "$pl" == *.md ]] && doc=true   # .mdx is executable at build time, so it is scanned as code
    if [ "$doc" = false ]; then
      { [[ "$pl" =~ $HS_PATH_BILLING ]] || [[ "$base" =~ ^(iap|stripe|billing|storekit|revenuecat) ]]; } && hs_add "billing/Stripe/IAP path: $p"
      { [[ "$pl" =~ $HS_PATH_AUTH ]] || { [[ "$base" == *auth* ]] && [[ "$base" != *author* ]]; }; } && hs_add "auth/permissions/RLS path: $p"
      { [[ "$pl" =~ (^|/)scripts/[^/]*prod ]] || { [[ "$pl" == *.sh ]] && [[ "$pl" =~ prod ]]; }; } && hs_add "production script: $p"
      if [ "${HS_DEPLOY_TOOLCHAIN:-0}" = 1 ] && [[ "$pl" =~ $HS_PATH_TOOLCHAIN ]]; then hs_add "deploy toolchain file (it runs during the production deploy with production credentials): $p"; fi
      if [[ "$pl" =~ (^|/)(migrations?|drizzle)/ && "$pl" != *.sql ]] || { [ "$allmig" = true ] && { [[ "$pl" =~ (^|/)(migrations?|drizzle)/ ]] || [[ "$pl" == *.sql ]]; } && ! [[ "$pl" =~ (^|/)tests?/ ]]; }; then
        hs_add "database migration file ($p): applying migrations to production needs a human"; fi
    fi
    if [[ "$pl" =~ $HS_PATH_CONFIG ]] && { [ "$doc" = false ] || [[ "$pl" =~ ^\.github/ ]] || [[ "$pl" =~ (^|/)(agents|claude)\.md$ ]]; }; then hs_add "secrets/workflow/deploy config: $p"; fi
    for t in "${extra[@]}"; do { [ -n "$t" ] && [ "$t" != null ]; } && path_match "$p" "$t" && hs_add "repo hard-stop path: $p"; done
    [ "$doc" = true ] && continue
    r=$(hs_added "$tsv" R "$p")
    if [ -n "$r" ] && printf '%s' "$r" | tr '\n' ' ' | grep -qiE "$HS_CODE_REMOVED"; then hs_add "removes access-control code (RLS, policy, revoke, auth check): $p"; fi
    a=$(hs_added "$tsv" A "$p"); [ -n "$a" ] || continue
    aj=$(printf '%s\n' "$a" | tr '\n' ' ')
    if [[ "$pl" == *.sql ]]; then
      printf '%s' "$aj" | grep -qiE '(^|[^a-z_])(grant|revoke)[[:space:]]' && hs_add "DB grants/revokes: $p"
      printf '%s' "$aj" | grep -qiE 'alter[[:space:]]+default[[:space:]]+privileges' && hs_add "DB default privileges: $p"
      printf '%s' "$aj" | grep -qiE '(alter|drop)[[:space:]]+policy' && hs_add "RLS policy altered or dropped: $p"
      printf '%s' "$aj" | grep -qiE '(disable|no[[:space:]]+force)[[:space:]]+row[[:space:]]+level[[:space:]]+security' && hs_add "RLS disabled: $p"
      printf '%s' "$aj" | grep -qiE 'security[[:space:]]+definer' && hs_add "SECURITY DEFINER function (permissions): $p"
      printf '%s' "$aj" | grep -qiE '(create|alter|drop)[[:space:]]+(role|user)[[:space:]]' && hs_add "DB roles: $p"
      [[ "$pl" =~ (^|/)tests?/ ]] || { printf '%s' "$aj" | grep -qiE 'drop[[:space:]]+(table|column|schema)|truncate[[:space:]]' && hs_add "destructive production migration (drop/truncate): $p"; }
      created=$(printf '%s' "$aj" | grep -oiE 'create[[:space:]]+(unlogged[[:space:]]+)?table([[:space:]]+if[[:space:]]+not[[:space:]]+exists)?[[:space:]]+[a-z0-9_."]+' | awk '{print tolower($NF)}' | tr -d '"' | sort -u)
      pols=$(printf '%s' "$aj" | grep -oiE 'create[[:space:]]+policy[[:space:]]+("[^"]*"|[a-z0-9_]+)[[:space:]]+on[[:space:]]+[a-z0-9_."]+' | awk '{print tolower($NF)}' | tr -d '"' | sort -u)
      enabled=$(printf '%s' "$aj" | grep -oiE 'alter[[:space:]]+table[[:space:]]+(only[[:space:]]+)?[a-z0-9_."]+[[:space:]]+(enable|force)[[:space:]]+row[[:space:]]+level[[:space:]]+security' | awk '{t=tolower($3); if (t=="only") t=tolower($4); print t}' | tr -d '"' | sort -u)
      for t in $pols; do grep -qxF -- "$t" <<<"$created" || grep -qxF -- "public.$t" <<<"$created" || grep -qxF -- "${t#public.}" <<<"$created" || hs_add "RLS policy on a table this PR does not create ($t): $p"; done
      for t in $enabled; do grep -qxF -- "$t" <<<"$created" || grep -qxF -- "public.$t" <<<"$created" || grep -qxF -- "${t#public.}" <<<"$created" || hs_add "RLS toggled on a table this PR does not create ($t): $p"; done
      if ! [[ "$pl" =~ (^|/)tests?/ ]]; then
        for t in $created; do
          case "$t" in *.*) [[ "$t" == public.* ]] || continue ;; esac
          grep -qxF -- "$t" <<<"$enabled" || grep -qxF -- "public.$t" <<<"$enabled" || grep -qxF -- "${t#public.}" <<<"$enabled" || hs_add "new table ($t) without row level security (public tables are exposed by default): $p"
        done
      fi
      if printf '%s' "$aj" | grep -qiE 'create[[:space:]]+(or[[:space:]]+replace[[:space:]]+)?(materialized[[:space:]]+)?view' && ! printf '%s' "$aj" | grep -qiE 'security_invoker'; then hs_add "view without security_invoker (a view runs with its owner's rights and bypasses RLS): $p"; fi
      printf '%s' "$aj" | grep -qiE 'create[[:space:]]+policy' && printf '%s' "$aj" | grep -qiE '(using|with[[:space:]]+check)[[:space:]]*\([[:space:]]*true[[:space:]]*\)|[[:space:]]to[[:space:]]+(anon|public)([[:space:]]|;|,)' && hs_add "RLS policy open to everyone (true/anon/public): $p"
      # migrations are an allowlist: only a new table with RLS, its policies, a new index, an added column, and COMMENT ON may auto-merge. Grants, functions, data changes and any other statement need a human.
      if [[ "$pl" =~ (^|/)(migrations?|drizzle)/ ]]; then
        local cleaned stmt low
        cleaned=$(printf '%s\n' "$a" | sed 's/--.*$//' | awk 'BEGIN{s=0} {for(i=1;i<=length($0);i++){c=substr($0,i,2);d=substr($0,i,1); if(s==0&&c=="/*"){s=1;i++;continue} if(s==1&&c=="*/"){s=0;i++;continue} if(s==0) printf "%s", d} print ""}')
        while IFS= read -r stmt; do
          stmt=$(printf '%s' "$stmt" | tr '\n' ' ' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//;s/[[:space:]]\{1,\}/ /g')
          [ -n "$stmt" ] || continue
          low="${stmt,,}"
          if [[ "$low" =~ ^create[[:space:]]+(unlogged[[:space:]]+)?table[[:space:]] ]] \
            || [[ "$low" =~ ^create[[:space:]]+(unique[[:space:]]+)?(concurrently[[:space:]]+)?index[[:space:]] ]] \
            || [[ "$low" =~ ^alter[[:space:]]+table[[:space:]]+(if[[:space:]]+exists[[:space:]]+)?(only[[:space:]]+)?[^[:space:]]+[[:space:]]+add[[:space:]]+(if[[:space:]]+not[[:space:]]+exists[[:space:]]+)?column[[:space:]] ]] \
            || [[ "$low" =~ ^alter[[:space:]]+table[[:space:]]+.+(enable|force)[[:space:]]+row[[:space:]]+level[[:space:]]+security ]] \
            || [[ "$low" =~ ^create[[:space:]]+policy[[:space:]] ]] \
            || [[ "$low" =~ ^comment[[:space:]]+on[[:space:]] ]]; then
            continue
          fi
          hs_add "non-additive SQL statement in a migration (only new tables with RLS, their policies, new indexes, added columns and comments may auto-merge): ${stmt:0:140}: $p"
        done < <(printf '%s' "$cleaned" | tr ';' '\n')
      fi
    else
      if [ "${HS_DEPLOY_TOOLCHAIN:-0}" = 1 ] && ! [[ "$pl" =~ (^|/)(tests?|__tests__|e2e)/|\.(test|spec)\.[a-z]+$ ]] && printf '%s' "$aj" | grep -qE 'child_process|execSync|spawnSync|execFile|Deno\.run|Bun\.spawn|os\.system|subprocess\.|\$\(\(|`[a-z]+ '; then
        hs_add "code that runs shell commands (it can run during the production deploy build with production credentials): $p"; fi
      printf '%s' "$aj" | grep -qiE "$HS_CODE_BILLING" && hs_add "billing/Stripe/IAP code: $p"
      printf '%s' "$aj" | grep -qiE "$HS_CODE_AUTH" && hs_add "auth/permissions code (service role, security definer, admin auth): $p"
      printf '%s' "$aj" | grep -qE "$HS_CODE_SECRETS" && hs_add "secrets handling: $p"
      if [[ "$base" == package.json ]]; then
        { printf '%s' "$a" | grep -qE "$HS_PKG_LIFECYCLE" || printf '%s' "$a" | grep -qE "$HS_PKG_CMDKEY" || printf '%s' "$a" | grep -qE "$HS_PKG_CMDVAL"; } && hs_add "package.json script that runs during install/build/deploy changed (it runs with deploy credentials): $p"
      fi
    fi
    printf '%s' "$aj" | grep -qiE "$prod_re" && hs_add "names a production database or a promote workflow: $p"
  done < <(awk -F'\t' '$1=="P"' "$tsv")
  sort -u "$HS_OUT"; rm -f "$tsv" "$HS_OUT"
}
hard_stops_pr() { # $1 pr -> reasons (fails closed when the diff cannot be read)
  local d; d=$(gh pr diff "$1" -R "$REPO" 2>/dev/null) || { echo "could not read the PR diff, so hard stops cannot be ruled out"; return 0; }
  [ -n "$d" ] || { echo "the PR diff is empty or unreadable, so hard stops cannot be ruled out"; return 0; }
  printf '%s\n' "$d" | hs_scan
}

# ── production deploy follower (off unless prod_deploy: true) ────────────────
# Flow per repo with an enabled block in prod_deploy_settings.repos:
#   default branch moved -> CI green on HEAD -> hard-stop scan of everything since the last prod deploy (a hit holds the
#   deploy for a human) -> staging deploy at HEAD -> staging smoke -> prod deploy -> post-deploy validation (HTTP status +
#   content checks, optional error check) -> on failure: rollback, re-validate, alert.
# Three keys: `prod_deploy: true`, the repo's block `enabled: true`, and a dry-run proof (--prod-deploy-dry-run owner/repo)
# whose recorded hash must match the current block. See docs/advanced.md. Deploy commands run with a scrubbed environment
# and deny-shims first on PATH (gh, psql, supabase, git push, wrangler secret/d1, firebase firestore/functions:secrets).
PD_REFUSE_RE='supabase[[:space:]]+(db|migration)|psql|pg_dump|pg_restore|promote|gh[[:space:]]+(workflow|api|pr|issue)|git[[:space:]]+push|wrangler[[:space:]]+(secret|d1)|firebase[[:space:]]+functions:secrets|prisma[[:space:]]+migrate|drizzle-kit|knex[[:space:]]+migrate|sequelize.*db:migrate|firestore:(rules|indexes)|--only[[:space:]]+[^[:space:]]*(firestore|database|functions)'
CURL_BIN="${CURL_BIN:-curl}"
pd_dir() { local d="$BASE/state/prod-deploy/${1//\//__}"; mkdir -p "$d"; printf '%s' "$d"; }
pd_block() { # $1 repo -> the prod_deploy block as JSON ({} when none)
  local r="$1" j f
  j=$(yq -o=json -I0 ".prod_deploy_settings.repos[\"$r\"] // {}" "$CFG" 2>/dev/null)
  if [ -z "$j" ] || [ "$j" = '{}' ] || [ "$j" = null ]; then
    j='{}'
    if cfg '.prod_deploy_settings.allow_repos[]?' | grep -qxF -- "$r"; then
      f="$BASE/state/cache/${r//\//__}.pipeline.config.yml"
      [ -f "$f" ] && j=$(yq -o=json -I0 '.prod_deploy // {}' "$f" 2>/dev/null)
      { [ -n "$j" ] && [ "$j" != null ]; } || j='{}'
    fi
  fi
  printf '%s' "$j"
}
pd_hash() { jq -cS --arg p "$(pd_path)" --arg b "$(cfgd .prod_deploy_settings.branch main)" 'del(.enabled) + {_path:$p,_branch:$b}' <<<"$1" | shasum -a 256 | cut -c1-16; }   # the enabled flag is not part of what a dry-run proves
pd_get() { jq -r --arg d "${3:-}" "($2) // \$d | if type==\"string\" then . else tojson end" <<<"$1" 2>/dev/null; }
pd_refused_cmd() { # $1 json -> prints the first command that contains a forbidden operation
  local k c
  for k in deploy_command dry_run_command rollback_command rollback_check_command staging_command error_check_command; do
    c=$(pd_get "$1" ".$k" ""); [ -n "$c" ] || continue
    if printf '%s' "$c" | grep -qiE "$PD_REFUSE_RE|$(prod_refs_re)"; then echo "$k"; return 0; fi
  done
  return 1
}
pd_path() { cfgd .prod_deploy_settings.path "$RUNNER_PATH"; }
pd_shims() { # deny-shims for prod deploy commands (first on PATH). The real binary's absolute path is baked in. npx of a repo-local binary bypasses them; the hard stops cover that
  local d="$BASE/state/prod-deploy/shims" n real; mkdir -p "$d"
  [ -f "$d/.v3" ] && { printf '%s' "$d"; return 0; }
  for n in gh psql pg_dump pg_restore supabase; do
    printf '#!/bin/bash\necho "tars-runner prod deploy: %s is not allowed in a deploy command" >&2; exit 97\n' "$n" > "$d/$n.tmp"; chmod +x "$d/$n.tmp"; mv -f "$d/$n.tmp" "$d/$n"
  done
  real=$(PATH="$(pd_path)" command -v git || echo /usr/bin/git)
  cat > "$d/git.tmp" <<SH
#!/bin/bash
for a in "\$@"; do [ "\$a" = push ] && { echo "tars-runner prod deploy: git push is not allowed in a deploy command" >&2; exit 97; }; done
exec "$real" "\$@"
SH
  real=$(PATH="$(pd_path)" command -v wrangler || echo /opt/homebrew/bin/wrangler)
  cat > "$d/wrangler.tmp" <<SH
#!/bin/bash
for a in "\$@"; do case "\$a" in secret|d1|delete|kv) echo "tars-runner prod deploy: wrangler \$a is not allowed in a deploy command" >&2; exit 97 ;; esac; done
exec "$real" "\$@"
SH
  real=$(PATH="$(pd_path)" command -v firebase || echo /usr/local/bin/firebase)
  cat > "$d/firebase.tmp" <<SH
#!/bin/bash
only=""; prev=""; deploy=false
for a in "\$@"; do
  case "\$a" in functions:secrets*|firestore*|database*|functions:delete|hosting:disable) echo "tars-runner prod deploy: firebase \$a is not allowed" >&2; exit 97 ;; deploy) deploy=true ;; --only=*) only="\${a#--only=}" ;; esac
  [ "\$prev" = --only ] && only="\$a"; prev="\$a"
done
case "\$only" in *firestore*|*database*|*functions*) echo "tars-runner prod deploy: firebase deploy --only \$only is not allowed" >&2; exit 97 ;; esac
[ "\$deploy" = true ] && [ -z "\$only" ] && { echo "tars-runner prod deploy: firebase deploy needs --only hosting (a bare deploy ships every target)" >&2; exit 97; }
exec "$real" "\$@"
SH
  for n in git wrangler firebase; do chmod +x "$d/$n.tmp"; mv -f "$d/$n.tmp" "$d/$n"; done
  : > "$d/.v3"; printf '%s' "$d"
}
pd_exec() { # $1 sha $2 dir $3 cmd $4 logfile $5 timeout_min $6 prev-sha -> rc. Scrubbed env + deny shims; output redacted, never echoed.
  local sh; sh=$(pd_shims)
  ( cd "$2" && env -i HOME="$HOME" USER="${USER:-}" LANG=en_US.UTF-8 TMPDIR="${TMPDIR:-/tmp}" CI=1 PATH="$sh:$(pd_path)" DEPLOY_SHA="$1" PREV_SHA="${6:-}" \
      "$TIMEOUT_BIN" "${5:-30}m" bash -c "$3" ) 2>&1 | redact > "$4"
  return "${PIPESTATUS[0]}"
}
pd_worktree() { # $1 repo $2 sha -> prints the worktree dir
  local clone="$BASE/repos/${1//\//__}" dir="$BASE/wt/proddeploy-${1//\//__}-${2:0:8}"
  [ -d "$clone/.git" ] || return 1
  cgit fetch -q origin 2>/dev/null
  rm -rf "$dir"; cgit worktree prune 2>/dev/null
  cgit worktree add -q --detach "$dir" "$2" 2>/dev/null || return 1
  printf '%s' "$dir"
}
pd_worktree_rm() { local clone="$BASE/repos/${1//\//__}"; cgit worktree remove --force "$2" 2>/dev/null || rm -rf "$2"; }
pd_smoke() { # $1 json array of {url,status?,contains?,not_contains?} -> failure lines on stdout, rc 1 when any
  local n i url want code body c bad=0
  n=$(jq 'length' <<<"${1:-[]}" 2>/dev/null || echo 0); [[ "$n" =~ ^[0-9]+$ ]] || n=0
  for ((i = 0; i < n; i++)); do
    url=$(jq -r ".[$i].url" <<<"$1"); want=$(jq -r ".[$i].status // 200" <<<"$1")
    body=$(mktemp "${TMPDIR:-/tmp}/pd.XXXXXX")
    code=$("$CURL_BIN" -sS -L --max-time 25 -A 'tars-runner-smoke/1' -o "$body" -w '%{http_code}' "$url" 2>/dev/null) || code=000
    if [ "$code" != "$want" ]; then echo "$url answered HTTP $code (wanted $want)"; bad=1; fi
    while IFS= read -r c; do [ -n "$c" ] || continue
      grep -qF -- "$c" "$body" 2>/dev/null || { echo "$url is missing expected content: $c"; bad=1; }
    done < <(jq -r ".[$i].contains // [] | if type==\"array\" then .[] else . end" <<<"$1")
    while IFS= read -r c; do [ -n "$c" ] || continue
      ! grep -qF -- "$c" "$body" 2>/dev/null || { echo "$url contains forbidden content: $c"; bad=1; }
    done < <(jq -r ".[$i].not_contains // [] | if type==\"array\" then .[] else . end" <<<"$1")
    rm -f "$body"
  done
  return $bad
}
pd_validate() { # $1 json checks $2 window_s $3 dir $4 sha $5 error-check cmd -> failures on stdout, rc 1 when still failing at the end
  local t0 out; t0=$(date +%s)
  while :; do
    out=$(pd_smoke "$1")
    if [ -z "$out" ] && [ -n "$5" ]; then
      pd_exec "$4" "$3" "$5" "$3/error-check.log" 5 || out="error check failed (see error-check.log)"
    fi
    [ -z "$out" ] && return 0
    [ $(( $(date +%s) - t0 )) -lt "$2" ] || { printf '%s\n' "$out"; return 1; }
    sleep "${PD_RETRY_SLEEP:-10}"
  done
}
pd_ci_state() { # $1 repo $2 sha -> pass | fail | pending | none (check runs, plus a failing combined status)
  local cr st
  cr=$(gh api "repos/$1/commits/$2/check-runs?per_page=100" --jq '[.check_runs[] | {s:.status,c:.conclusion}]' 2>/dev/null) || { echo none; return; }
  st=$(gh api "repos/$1/commits/$2/status" --jq 'if .total_count > 0 then .state else "" end' 2>/dev/null || echo "")
  case "$st" in failure|error) echo fail; return ;; pending) echo pending; return ;; esac
  jq -r 'if length==0 then "none" elif any(.[]; .s != "completed") then "pending"
         elif all(.[]; .c=="success" or .c=="skipped" or .c=="neutral") then "pass" else "fail" end' <<<"$cr" 2>/dev/null || echo none
}
pd_alert() { # $1 key $2 msg: error-level log (and the webhook, when one is set). Messages never include log tails.
  log error prod_deploy "$2" "$(jq -cn --arg k "$1" '{alert:$k}')"; notify_send "tars-runner: $2"
}
pd_record() { # $1 repo $2 json
  jq -c --arg t "$(date '+%FT%T%z')" '. + {at:$t}' <<<"$2" >> "$(pd_dir "$1")/history.jsonl" 2>/dev/null || true
}
pd_rollback_path() { # $1 block -> rc 0 when a rollback is actually possible: redeploy_previous needs deploy_command; observe mode needs its own command
  local rb; rb=$(pd_get "$1" .rollback_command "redeploy_previous")
  if [ "$rb" = redeploy_previous ]; then [ -n "$(pd_get "$1" .deploy_command "")" ]; else [ -n "$rb" ] && [ -n "$(pd_get "$1" .rollback_check_command "")" ]; fi
}
pd_staging() { # $1 repo $2 sha $3 block $4 dir(worktree) $5 state-dir -> rc 0 ok, 2 waiting, 1 failed (reason on stdout)
  local r="$1" sha="$2" blk="$3" wf runs ok cmd smoke out
  smoke=$(jq -c '.staging_smoke // []' <<<"$blk")
  if [ "$(jq 'length' <<<"$smoke")" = 0 ]; then
    [ -n "$(pd_get "$blk" .staging_waiver "")" ] || { echo "no staging_smoke configured and no staging_waiver: a prod deploy needs a staging smoke test"; return 1; }
  fi
  wf=$(pd_get "$blk" .staging_workflow "")
  if [ -n "$wf" ]; then
    runs=$(gh api "repos/$r/actions/workflows/$wf/runs?per_page=30" --jq '[.workflow_runs[] | {status,conclusion,head_sha}]' 2>/dev/null) || { echo "could not list staging workflow $wf"; return 2; }
    ok=$(jq -r --arg h "$sha" '[.[] | select(.head_sha==$h)] | first // empty | if .status=="completed" then .conclusion else "pending" end' <<<"$runs")
    case "$ok" in success) ;; ""|pending) echo "staging workflow $wf has not finished for ${sha:0:8}"; return 2 ;; *) echo "staging workflow $wf ended '$ok' for ${sha:0:8}"; return 1 ;; esac
  fi
  cmd=$(pd_get "$blk" .staging_command "")
  if [ -n "$cmd" ]; then
    pd_exec "$sha" "$4" "$cmd" "$5/staging.log" "$(pd_get "$blk" .timeout_min 30)" "" || { echo "staging command failed (see $5/staging.log)"; return 1; }
  fi
  out=$(pd_validate "$smoke" "$(pd_get "$blk" .staging_window_s 60)" "$5" "$sha" "")
  [ -z "$out" ] || { echo "staging smoke failed: $(printf '%s' "$out" | tr '\n' ';' | cut -c1-400)"; return 1; }
  return 0
}
pd_scan_range() { # $1 repo $2 last $3 head -> reasons on stdout (fail closed)
  local d; d=$(gh api "repos/$1/compare/$2...$3" -H 'Accept: application/vnd.github.v3.diff' 2>/dev/null) || { echo "could not read the diff since the last prod deploy, so hard stops cannot be ruled out"; return 0; }
  [ -n "$d" ] || { echo "the diff since the last prod deploy is empty or unreadable, so hard stops cannot be ruled out"; return 0; }
  printf '%s\n' "$d" | HS_DEPLOY_TOOLCHAIN=1 HS_ALL_MIGRATIONS=1 hs_scan
}
pd_run() { # $1 repo, $2 true for a dry run that only proves the commands. Returns 0 deployed/ok, 1 failed/held, 2 waiting.
  local r="$1" dry="${2:-false}" blk sd head last wt prevwt="" ci hs rc out why smoke cmd rb ts bad PD_PREV=""
  local slug="${r//\//__}"; blk=$(pd_block "$r"); sd=$(pd_dir "$r")
  if [ "$blk" = '{}' ]; then echo "no prod_deploy_settings block for $r"; return 1; fi
  if [ "$dry" != true ] && { ! prod_deploy_on || [ "$DRY" != false ]; }; then log error guardrail "refused a production deploy: needs prod_deploy: true and live mode"; return 1; fi
  local tmo win observe=false; tmo=$(pd_get "$blk" .timeout_min 30); win=$(pd_get "$blk" .validate_window_s 120)
  [ -n "$(pd_get "$blk" .deploy_workflow "")" ] && observe=true
  if bad=$(pd_refused_cmd "$blk"); then pd_alert "refused-$slug" "prod_deploy for $r refused: $bad contains a forbidden operation (prod DB migration, promote workflow, gh, push or secrets)"; return 1; fi
  smoke=$(jq -c '.smoke // []' <<<"$blk")
  head=$(gh api "repos/$r/commits/$(cfgd ".prod_deploy_settings.branch" main)" --jq .sha 2>/dev/null) || { log warn prod_deploy "could not read $r main HEAD"; return 2; }
  last=$(cat "$sd/last" 2>/dev/null || true)
  if [ "$dry" != true ]; then
    if [ -z "$last" ]; then echo "$head" > "$sd/last"; log info prod_deploy "adopted $r at ${head:0:8} as the current production commit (nothing deployed; the next merge deploys)"; return 0; fi
    [ "$last" != "$head" ] || return 0
    [ "$(cat "$sd/failed" 2>/dev/null)" != "$head" ] || return 0
    [ "$(cat "$sd/held" 2>/dev/null)" != "$head" ] || return 0
    local want; want=$(jq -r '.hash // ""' "$sd/dryrun.json" 2>/dev/null)
    if [ "$(jq -r '.ok // false' "$sd/dryrun.json" 2>/dev/null)" != true ] || [ "$want" != "$(pd_hash "$blk")" ]; then
      log_every "pd-nodry-$slug" 3600 warn prod_deploy "$r prod_deploy is enabled but has no passing dry-run for the current block: run tars-runner.sh --prod-deploy-dry-run $r"; return 1; fi
    ci=$(pd_ci_state "$r" "$head")
    if [ "$observe" = true ]; then   # the repo's own workflow already deployed at merge: CI and the hard-stop scan can only warn, so validation and rollback still run
      case "$ci" in fail) pd_alert "ci-$slug" "$r ${head:0:8}: CI is failing but this repo's own workflow deploys on merge, so production may already run it; validating production now" ;;
        pending|none) log_every "pd-ci-$slug-$head" 1800 info prod_deploy "$r ${head:0:8}: CI is '$ci' (observe mode: validating production anyway)" ;; esac
      hs=$(pd_scan_range "$r" "$last" "$head")
      [ -z "$hs" ] || pd_alert "hold-$slug" "$r ${head:0:8} hit a hard stop since ${last:0:8} but this repo's own workflow deploys on merge (it may already be live; this is advisory, review production now): $(printf '%s' "$hs" | head -n 3 | tr '\n' ';')"
    else
      case "$ci" in pass) ;; pending|none) log_every "pd-ci-$slug-$head" 1800 warn prod_deploy "$r ${head:0:8}: not deploying yet, CI is '$ci'"; return 2 ;;
        *) echo "$head" > "$sd/failed"; pd_alert "ci-$slug" "$r main ${head:0:8} has failing CI; prod deploy skipped until main moves"; return 1 ;; esac
      hs=$(pd_scan_range "$r" "$last" "$head")
      if [ -n "$hs" ]; then
        echo "$head" > "$sd/held"
        pd_alert "hold-$slug" "$r prod deploy of ${head:0:8} is held for a human: the commits since the last prod deploy (${last:0:8}) hit a hard stop: $(printf '%s' "$hs" | head -n 3 | tr '\n' ';'). After you deploy it yourself run tars-runner.sh --prod-deploy-ack $r ${head:0:8}"
        return 1
      fi
    fi
  fi
  wt=$(pd_worktree "$r" "$head") || { log_every "pd-wt-$slug" 3600 error prod_deploy "could not create a worktree of $r at ${head:0:8}"; return 2; }
  ts=$(date +%s)
  if [ "$dry" = true ]; then
    local res='{}' ok=true k c
    for k in dry_run_command rollback_check_command error_check_command; do
      c=$(pd_get "$blk" ".$k" ""); [ -n "$c" ] || { res=$(jq -c --arg k "$k" '.[$k]="not configured"' <<<"$res"); [ "$k" = dry_run_command ] && ok=false; continue; }
      if pd_exec "$head" "$wt" "$c" "$sd/dry-$k.log" "$tmo" ""; then res=$(jq -c --arg k "$k" '.[$k]="ok"' <<<"$res")
      else res=$(jq -c --arg k "$k" --arg t "see $sd/dry-$k.log" '.[$k]="FAILED: "+$t' <<<"$res"); ok=false; fi
    done
    if pd_rollback_path "$blk"; then res=$(jq -c '.rollback_path="ok"' <<<"$res"); else res=$(jq -c '.rollback_path="FAILED: no way to roll back (redeploy_previous needs deploy_command; a custom rollback_command needs a rollback_check_command that proves it can run)"' <<<"$res"); ok=false; fi
    local wf; wf=$(pd_get "$blk" .deploy_workflow "")
    if [ -n "$wf" ]; then   # prove the workflow id is real and has actually succeeded on this repo (a typo must not pass the dry-run)
      if gh api "repos/$r/actions/workflows/$wf" --jq .name >/dev/null 2>&1          && [ -n "$(gh api "repos/$r/actions/workflows/$wf/runs?branch=$(cfgd .prod_deploy_settings.branch main)&status=success&per_page=1" --jq '.workflow_runs[0].id // empty' 2>/dev/null)" ]; then
        res=$(jq -c --arg w "$wf" '.deploy_workflow="ok: "+$w' <<<"$res")
      else res=$(jq -c --arg w "$wf" '.deploy_workflow="FAILED: workflow "+$w+" does not exist or has no successful run on the deploy branch"' <<<"$res"); ok=false; fi
    fi
    # the staging step runs for real: staging is not production (a staging_command here is the same staging deploy a merge triggers)
    out=$(pd_staging "$r" "$head" "$blk" "$wt" "$sd"); rc=$?
    if [ "$rc" = 0 ]; then
      if [ "$(jq '.staging_smoke // [] | length' <<<"$blk")" = 0 ]; then res=$(jq -c --arg t "$(pd_get "$blk" .staging_waiver "")" '.staging="waived: "+$t' <<<"$res"); else res=$(jq -c '.staging="ok"' <<<"$res"); fi
    else res=$(jq -c --arg t "$out" '.staging="FAILED or not ready: "+$t' <<<"$res"); ok=false; fi
    out=$(PD_RETRY_SLEEP=1 pd_validate "$smoke" 10 "$wt" "$head" "$(pd_get "$blk" .error_check_command "")"); [ -z "$out" ] && res=$(jq -c '.prod_smoke_against_live_prod="ok"' <<<"$res") || { res=$(jq -c --arg t "$(printf '%s' "$out" | tr '\n' ';' | cut -c1-300)" '.prod_smoke_against_live_prod="FAILED: "+$t' <<<"$res"); ok=false; }
    [ "$(jq 'length' <<<"$smoke")" -gt 0 ] || { res=$(jq -c '.prod_smoke_against_live_prod="no smoke checks configured"' <<<"$res"); ok=false; }
    pd_worktree_rm "$r" "$wt"
    jq -cn --argjson ok "$ok" --arg h "$(pd_hash "$blk")" --arg sha "$head" --argjson res "$res" --arg t "$(date '+%FT%T%z')" '{ok:$ok,hash:$h,sha:$sha,at:$t,results:$res}' > "$sd/dryrun.json"
    cat "$sd/dryrun.json"; [ "$ok" = true ]; return
  fi
  # staging first (observe mode: staging is the pre-merge preview and CI, nothing to run after the fact)
  if [ "$observe" = true ]; then out=""; rc=0; else out=$(pd_staging "$r" "$head" "$blk" "$wt" "$sd"); rc=$?; fi
  if [ "$rc" = 2 ]; then
    pd_worktree_rm "$r" "$wt"
    local since; since=$(cat "$sd/waiting.since" 2>/dev/null || echo 0); [ "$(cat "$sd/waiting.sha" 2>/dev/null)" = "$head" ] || { since=$ts; echo "$ts" > "$sd/waiting.since"; echo "$head" > "$sd/waiting.sha"; }
    if [ $((ts - since)) -gt $(( $(pd_get "$blk" .wait_min 45) * 60 )) ]; then echo "$head" > "$sd/failed"; pd_alert "staging-wait-$slug" "$r ${head:0:8}: staging never became ready ($out); prod deploy skipped"; return 1; fi
    log_every "pd-wait-$slug-$head" 1800 info prod_deploy "$r ${head:0:8}: $out"; return 2
  fi
  if [ "$rc" != 0 ]; then
    pd_worktree_rm "$r" "$wt"; echo "$head" > "$sd/failed"
    pd_record "$r" "$(jq -cn --arg s "$head" --arg w "$out" '{result:"staging_failed",sha:$s,why:$w}')"
    pd_alert "staging-$slug" "$r ${head:0:8} was NOT deployed to production: $out. Production still runs ${last:0:8}"; return 1
  fi
  log info prod_deploy "$r ${head:0:8}: staging smoke passed; deploying to production"
  PD_PREV="$last"
  cmd=$(pd_get "$blk" .deploy_workflow "")
  if [ -n "$cmd" ]; then   # observe mode: the repo's own workflow deploys on merge; the runner waits for it, then validates
    local runs conc t1 ghrc empty_since="" newer; t1=$(date +%s)
    while :; do
      runs=$(gh api "repos/$r/actions/workflows/$cmd/runs?per_page=30" --jq '[.workflow_runs[] | select(.head_sha=="'"$head"'") | {status,conclusion}] | first // empty' 2>/dev/null); ghrc=$?
      if [ "$ghrc" != 0 ]; then conc=pending; empty_since=""   # an API or network failure is not "no run"
      elif [ -z "$runs" ]; then conc=norun; [ -n "$empty_since" ] || empty_since=$(date +%s)
      else empty_since=""; conc=$(jq -r 'if .status=="completed" then .conclusion else "pending" end' <<<"$runs" 2>/dev/null || echo pending); fi
      case "$conc" in pending) ;; norun) [ $(( $(date +%s) - empty_since )) -lt $(( $(pd_get "$blk" .norun_wait_min 10) * 60 )) ] || break ;; *) break ;; esac
      [ $(( $(date +%s) - t1 )) -lt $(( $(pd_get "$blk" .wait_min 45) * 60 )) ] || { conc=timeout; break; }
      sleep 20
    done
    if [ "$conc" = norun ]; then   # path filter / never queued: production may still have changed if a call was wrong, so validate before recording last
      out=$(pd_validate "$smoke" "$win" "$wt" "$head" "$(pd_get "$blk" .error_check_command "")")
      if [ -z "$out" ]; then
        echo "$head" > "$sd/last"; pd_worktree_rm "$r" "$wt"
        log warn prod_deploy "$r ${head:0:8}: the deploy workflow never ran for this commit; production was validated and is unchanged"
        return 0
      fi
      why="the deploy workflow never ran for this commit, but post-deploy validation failed: $(printf '%s' "$out" | tr '\n' ';' | cut -c1-400)"
      rc=1
    elif [ "$conc" = cancelled ]; then
      newer=$(gh api "repos/$r/actions/workflows/$cmd/runs?per_page=5" --jq '[.workflow_runs[] | select(.head_sha!="'"$head"'") | .head_sha] | first // empty' 2>/dev/null || true)
      if [ -n "$newer" ]; then
        pd_worktree_rm "$r" "$wt"
        log warn prod_deploy "$r ${head:0:8}: the deploy workflow was cancelled and a newer run exists; not rolling back (the next cycle follows the new HEAD)"
        return 2
      fi
      rc=1; echo "deploy workflow $cmd ended cancelled" > "$sd/deploy-${head:0:8}.log"
    elif [ "$conc" = timeout ]; then
      if [ "$ghrc" != 0 ] || [ -z "$runs" ] || [ "$(jq -r '.status // empty' <<<"${runs:-null}" 2>/dev/null)" != completed ]; then
        pd_worktree_rm "$r" "$wt"
        log_every "pd-wf-wait-$slug-$head" 1800 warn prod_deploy "$r ${head:0:8}: still waiting for deploy workflow $cmd (status '$conc'); not rolling back while a run may be in progress"
        return 2
      fi
      rc=1; echo "deploy workflow $cmd timed out" > "$sd/deploy-${head:0:8}.log"
    elif [ "$conc" = success ]; then rc=0
    else rc=1; echo "deploy workflow $cmd ended '$conc'" > "$sd/deploy-${head:0:8}.log"; fi
  else
    cmd=$(pd_get "$blk" .deploy_command "")
    if [ -z "$cmd" ]; then pd_worktree_rm "$r" "$wt"; echo "$head" > "$sd/failed"; pd_alert "nocmd-$slug" "$r prod_deploy has neither deploy_command nor deploy_workflow"; return 1; fi
    pd_exec "$head" "$wt" "$cmd" "$sd/deploy-${head:0:8}.log" "$tmo" "$last"; rc=$?
  fi
  why=""
  if [ "$rc" != 0 ]; then why="the deploy failed (see $sd/deploy-${head:0:8}.log)"
  else
    out=$(pd_validate "$smoke" "$win" "$wt" "$head" "$(pd_get "$blk" .error_check_command "")") || why="post-deploy validation failed: $(printf '%s' "$out" | tr '\n' ';' | cut -c1-400)"
  fi
  if [ -z "$why" ]; then
    echo "$head" > "$sd/last"; rm -f "$sd/waiting.since" "$sd/waiting.sha"; pd_worktree_rm "$r" "$wt"
    pd_record "$r" "$(jq -cn --arg s "$head" --arg p "$last" '{result:"deployed",sha:$s,prev:$p}')"
    log info prod_deploy "$r ${head:0:8} is live in production and passed post-deploy validation (${win}s window)" "$(jq -cn --arg s "$head" '{sha:$s,validated:true}')"
    return 0
  fi
  # failure: roll back from a worktree of the previous commit, re-validate, alert
  echo "$head" > "$sd/failed"; rb=$(pd_get "$blk" .rollback_command "redeploy_previous"); local rbres="no rollback possible"
  if [ -n "$last" ] && prevwt=$(pd_worktree "$r" "$last"); then
    if [ "$rb" = redeploy_previous ]; then
      if [ -n "$(pd_get "$blk" .deploy_command "")" ]; then pd_exec "$last" "$prevwt" "$(pd_get "$blk" .deploy_command "")" "$sd/rollback-${last:0:8}.log" "$tmo" "$head" && rbres="redeployed ${last:0:8}" || rbres="rollback redeploy of ${last:0:8} FAILED"; fi
    else
      pd_exec "$last" "$prevwt" "$rb" "$sd/rollback.log" "$tmo" "$head" && rbres="rollback command ran" || rbres="rollback command FAILED"
    fi
  else prevwt=""; fi
  out=$(PD_RETRY_SLEEP=5 pd_validate "$smoke" 90 "$sd" "$last" "") && rbres="$rbres; production validated healthy after rollback" || rbres="$rbres; production STILL FAILS validation after rollback: $(printf '%s' "$out" | tr '\n' ';' | cut -c1-200)"
  pd_worktree_rm "$r" "$wt"; [ -z "$prevwt" ] || pd_worktree_rm "$r" "$prevwt"
  pd_record "$r" "$(jq -cn --arg s "$head" --arg p "$last" --arg w "$why" --arg rb "$rbres" '{result:"rolled_back",sha:$s,prev:$p,why:$w,rollback:$rb}')"
  pd_alert "fail-$slug" "PROD DEPLOY FAILED for $r ${head:0:8}: $why. Rollback: $rbres. Check $r production now."
  return 1
}
pd_job() { # one repo's deploy, run in the background so a long deploy never stalls polling, merging or staging follow
  local r="$1" sd; REPO="$r"; ISSUE=""; sd=$(pd_dir "$r")
  echo "$BASHPID" > "$sd/lock/pid"
  pd_run "$r" false >/dev/null; rm -rf "$sd/lock"
}
prod_deploy_follow() { # every cycle (rate-limited per repo); live mode only
  prod_deploy_on || return 0
  local r every now last sd blk age
  every=$(cfgd .prod_deploy_settings.check_sec 300); now=$(date +%s)
  while IFS= read -r r; do
    { [ -n "$r" ] && [ "$r" != null ]; } || continue
    blk=$(pd_block "$r"); [ "$(pd_get "$blk" .enabled false)" = true ] || continue
    sd=$(pd_dir "$r"); last=$(cat "$sd/checked" 2>/dev/null || echo 0)
    [ $((now - last)) -ge "$every" ] || continue
    if [ "$DRY" = true ]; then echo "$now" > "$sd/checked"; log_every "pd-dry-$r" 3600 info would_deploy_prod "DRY RUN: would follow $r for prod deploys"; continue; fi
    if ! mkdir "$sd/lock" 2>/dev/null; then   # busy while its pid lives (a job can legitimately run for hours); a lock with no pid file is stale after 2 min
      local lp; lp=$(cat "$sd/lock/pid" 2>/dev/null); age=$(( $(date +%s) - $(mtime_of "$sd/lock") ))
      if { [ -n "$lp" ] && ! kill -0 "$lp" 2>/dev/null; } || { [ -z "$lp" ] && [ "$age" -gt 120 ]; }; then rm -rf "$sd/lock"; fi
      continue
    fi
    echo "$now" > "$sd/checked"
    ( pd_job "$r" ) >> "$BASE/logs/jobs.out" 2>&1 &
  done < <( { cfg '.prod_deploy_settings.repos // {} | keys | .[]'; cfg '.prod_deploy_settings.allow_repos[]?'; } 2>/dev/null | grep -vx null | sort -u)
  REPO=""; ISSUE=""
}
pd_enabled() { # $1 repo -> rc 0 when production deploys are on for it with a passing dry-run for the current block
  prod_deploy_on || return 1
  local blk sd; blk=$(pd_block "$1"); [ "$(pd_get "$blk" .enabled false)" = true ] || return 1
  sd="$BASE/state/prod-deploy/${1//\//__}"
  [ "$(jq -r '.ok // false' "$sd/dryrun.json" 2>/dev/null)" = true ] && [ "$(jq -r '.hash // ""' "$sd/dryrun.json" 2>/dev/null)" = "$(pd_hash "$blk")" ]
}
# Verified auto-merge (needs auto_merge: true). verified_automerge.enabled turns it on for repos listed in the config that
# have no merge_policy of their own. It uses the staging_first gate (size alone no longer blocks) plus the hard stops and
# the proof checks. merge:owner and class:prod labels on the issue or PR still block. Never applies to exclude_repos,
# never_auto_merge_repos, repos whose merge deploys straight to production, or requires_prod_deploy repos until their
# production deploy is enabled and dry-run proven.
never_merge_repo() { cfg '.never_auto_merge_repos[]?' | grep -xF -- "$REPO" >/dev/null; }
verified_applies() {
  auto_merge_on || return 1
  [ "$(cfgd .verified_automerge.enabled false)" = true ] || return 1
  listed_repos | grep -qxF -- "$REPO" || return 1
  if cfg '.verified_automerge.exclude_repos[]?' | grep -qxF -- "$REPO"; then return 1; fi
  [ "$(repo_cfg .project.merge_deploys_to_prod)" = true ] && return 1
  never_merge_repo && return 1
  if cfg '.verified_automerge.requires_prod_deploy[]?' | grep -qxF -- "$REPO"; then pd_enabled "$REPO" || return 1; fi
  return 0
}

# The gate always runs. With auto_merge off (the default) it reports: green work is labelled ready-to-merge for a human,
# with any policy notes (hard stops, size, protected paths) listed. With auto_merge: true those notes block the merge too.
merge_gate() { # $1 pr. rc 0 ready or merged | 1 blocked | 3 behind the base branch: sync and gate again
  local mode view lines maxl files f pat cls="" allowed tier maxr rework behind ci t0 waitm unres reasons=() pol=() never=() gj auto=false
  mode=$(repo_cfg .automerge.mode); { [ -n "$mode" ] && [ "$mode" != null ]; } || mode=off
  auto_merge_on && auto=true
  [ "$auto" = true ] || mode=off
  # an auto-discovered repo (not listed in the config) with no merge_policy never auto-merges
  if ! listed_repos | grep -qxF -- "$REPO" && [ -z "$(cfg ".merge_policy[\"$REPO\"].auto // \"\"" 2>/dev/null)" ]; then mode=off; fi
  stage merge_gate_start "$(jq -cn --arg m "$mode" '{mode:$m}')"
  never_merge_repo && pol+=("$REPO is in never_auto_merge_repos")
  [ "$CHECKS_OK" = true ] || reasons+=("runner checks are not green")
  [ "$GITLEAKS_OK" = true ] || reasons+=("gitleaks is not clean")
  { [ "$VERDICT" = pass ] && [ "$VERDICT_SHA" = "$SHA" ]; } || reasons+=("no verifier PASS on head ${SHA:0:7}")
  [ -z "$EV_MISSING$EV_FAILS" ] || reasons+=("required evidence is missing or failed")
  view=$(gh pr view "$1" -R "$REPO" --json headRefOid,baseRefName,additions,deletions,files,reviewDecision,state,labels)
  [ "$(jq -r .headRefOid <<<"$view")" = "$SHA" ] || reasons+=("the PR head is not the verified SHA ${SHA:0:7}")
  if jq -e 'any(.labels[]?; .name == "merge:owner")' <<<"$view" >/dev/null 2>&1 \
     || gh issue view "$ISSUE" -R "$REPO" --json labels --jq '[.labels[].name] | index("merge:owner") != null' 2>/dev/null | grep -qx true; then
    pol+=("merge:owner is set: the owner merges this one")
  fi
  [ "$(jq -r .state <<<"$view")" = OPEN ] || reasons+=("the PR is not open")
  # Hard stops and verification proof apply to every repo and every policy, before the policy branches below
  local hs_all hsr hs_tc=0; pd_enabled "$REPO" && hs_tc=1
  hs_all=$(HS_DEPLOY_TOOLCHAIN=$hs_tc HS_ALL_MIGRATIONS=$hs_tc hard_stops_pr "$1")
  while IFS= read -r hsr; do [ -n "$hsr" ] && pol+=("HARD STOP, needs a human: $hsr"); done <<<"$hs_all"
  [ "${CHECKS_PASSED:-0}" -gt 0 ] || reasons+=("no verification proof: the runner checks ran no test or build command")
  lines=$(jq '.additions + .deletions' <<<"$view"); maxl=$(repo_cfg .automerge.max_changed_lines); [[ "$maxl" =~ ^[0-9]+$ ]] || maxl=400
  [ "$lines" -le "$maxl" ] || pol+=("the diff is $lines changed lines (limit $maxl)")
  files=$(jq -r '.files[].path' <<<"$view")
  # Config path lists are read into arrays and always quoted, so the shell never glob-expands them against the worktree.
  local -a cfg_never=() prod_pats=() docs_pats=() docs_except=()
  mapfile -t cfg_never < <(repo_cfg '.automerge.never_paths[]?')
  mapfile -t prod_pats < <(repo_cfg '.change_classes.prod.paths[]?')
  mapfile -t docs_pats < <(repo_cfg '.change_classes.docs.paths[]?')
  mapfile -t docs_except < <(repo_cfg '.change_classes.docs.except[]?')
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    for pat in "${HARD_NEVER_PATHS[@]}" "${cfg_never[@]}"; do
      { [ -n "$pat" ] && [ "$pat" != null ]; } || continue; path_match "$f" "$pat" && never+=("$f"); done
  done <<<"$files"
  [ "${#never[@]}" = 0 ] || pol+=("touches never-auto-merge paths: $(printf '%s\n' "${never[@]}" | sort -u | tr '\n' ' ')")
  # change class from the diff: prod beats personal beats docs
  local isdocs=true isprod=false ok
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    for pat in "${prod_pats[@]}"; do { [ -n "$pat" ] && [ "$pat" != null ]; } || continue; path_match "$f" "$pat" && isprod=true; done
    ok=false; for pat in "${docs_pats[@]}"; do { [ -n "$pat" ] && [ "$pat" != null ]; } || continue; path_match "$f" "$pat" && ok=true; done
    for pat in "${docs_except[@]}"; do { [ -n "$pat" ] && [ "$pat" != null ]; } || continue; path_match "$f" "$pat" && ok=false; done
    [ "$ok" = true ] || isdocs=false
  done <<<"$files"
  tier=$(repo_cfg .project.tier)
  if [ "$isprod" = true ]; then cls=prod; elif [ "$isdocs" = true ]; then cls=docs; elif [ "$tier" = personal ]; then cls=personal; else cls=other; fi
  allowed=" $(repo_cfg '.automerge.allowed_classes // [] | join(" ")') "
  if [ "$cls" = prod ]; then pol+=("class:prod is never auto-merged"); elif [[ "$allowed" != *" $cls "* ]]; then [ "$auto" = true ] && pol+=("class '$cls' is not in automerge.allowed_classes"); fi
  maxr=$(repo_cfg .limits.max_rework_cycles); [[ "$maxr" =~ ^[0-9]+$ ]] || maxr=2; rework=$((PASS - 1))
  [ "$rework" -le "$maxr" ] || pol+=("$rework rework cycles (limit $maxr)")
  [ "$(jq -r '.reviewDecision // ""' <<<"$view")" != CHANGES_REQUESTED ] || reasons+=("a reviewer has requested changes")
  unres=$(gh api graphql -f query="query{repository(owner:\"${REPO%%/*}\",name:\"${REPO#*/}\"){pullRequest(number:$1){reviewThreads(first:100){nodes{isResolved}}}}}" \
            --jq '[.data.repository.pullRequest.reviewThreads.nodes[] | select(.isResolved | not)] | length' 2>/dev/null || echo "?")
  [ "$unres" = 0 ] || reasons+=("unresolved review threads: $unres")
  behind=$(gh api "repos/$REPO/compare/$(jq -r .baseRefName <<<"$view")...$SHA" --jq .behind_by 2>/dev/null || echo "?")
  [ "$behind" = 0 ] || reasons+=("the branch is $behind commit(s) behind $(jq -r .baseRefName <<<"$view")")
  # Behind the base branch -> pipeline_loop syncs, re-checks and gates again (gate_resync) instead of stopping, up to
  # merge_gate.max_resyncs times per job. CI on a head that is about to be replaced isn't worth waiting for.
  local resync=false
  if [[ "$behind" =~ ^[1-9][0-9]*$ ]] && [ "${GATE_RESYNCS:-0}" -lt "$(cfgd .merge_gate.max_resyncs 3)" ]; then resync=true; fi
  waitm=$(( $(cfgd .merge_gate.ci_wait_min 20) * 60 )); t0=$(date +%s); ci=$(ci_state "$1")
  local nonem; nonem=$(cfgd .merge_gate.no_ci_wait_s 180); [ "$nonem" -le "$waitm" ] || nonem=$waitm   # CI takes a moment to register; a repo may have none
  while [ "$resync" != true ] && { { [ "$ci" = pending ] && [ $(( $(date +%s) - t0 )) -lt "$waitm" ]; } || { [ "$ci" = none ] && [ $(( $(date +%s) - t0 )) -lt "$nonem" ]; }; }; do sleep 20; ci=$(ci_state "$1"); done
  stage ci_settled "$(jq -cn --arg c "$ci" --argjson s "$(( $(date +%s) - t0 ))" '{ci:$c,waited_s:$s}')"
  if [ "$ci" = none ] && [ "$auto" != true ]; then pol+=("this PR has no CI checks; only the runner's own checks ran")
  elif [ "$ci" != pass ]; then reasons+=("CI is '$ci' on ${SHA:0:7}"); fi
  # staging_first policy: decided by where a merge deploys. Replaces the class, size and never-path rules for this repo.
  local policy vpol=false; policy=$(cfg ".merge_policy[\"$REPO\"].auto // \"\"" 2>/dev/null)
  if { [ -z "$policy" ] || [ "$policy" = null ]; } && verified_applies; then policy=staging_first; vpol=true; fi
  if [ "$auto" = true ] && [ "$policy" = staging_first ]; then
    local -a sf=() pdp=() hit=(); local risky
    [ "$CHECKS_OK" = true ] || sf+=("runner checks are not green")
    [ "$GITLEAKS_OK" = true ] || sf+=("gitleaks is not clean")
    { [ "$VERDICT" = pass ] && [ "$VERDICT_SHA" = "$SHA" ]; } || sf+=("no verifier PASS on head ${SHA:0:7}")
    [ -z "$EV_MISSING$EV_FAILS" ] || sf+=("required evidence is missing or failed")
    [ "$(jq -r .headRefOid <<<"$view")" = "$SHA" ] || sf+=("the PR head is not the verified SHA ${SHA:0:7}")
    [ "$(jq -r .state <<<"$view")" = OPEN ] || sf+=("the PR is not open")
    mapfile -t pdp < <(cfg ".merge_policy[\"$REPO\"].prod_deploy_paths[]?")
    # You can allow production-deploying merges for a time window (merge_policy.<repo>.allow_prod_until, UTC
    # ISO-8601). Inside it, prod_deploy_paths don't block. Owner-only paths (builder permissions) still do.
    local apu; apu=$(cfg ".merge_policy[\"$REPO\"].allow_prod_until // \"\"" 2>/dev/null)
    if [ -n "$apu" ] && [ "$apu" != null ] && [[ "$(date -u +%Y-%m-%dT%H:%M:%SZ)" < "$apu" ]]; then pdp=(); fi
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      for pat in "${pdp[@]}"; do { [ -n "$pat" ] && [ "$pat" != null ]; } || continue; path_match "$f" "$pat" && hit+=("$f"); done
    done <<<"$files"
    [ "${#hit[@]}" = 0 ] || sf+=("touches paths that deploy straight to production on merge, so a human merges: $(printf '%s\n' "${hit[@]}" | sort -u | tr '\n' ' ')")
    # Changes to the builders' own permissions always need a human (hard-coded; config can't relax it).
    local -a own=()
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      for pat in "${OWNER_ONLY_PATHS[@]}"; do path_match "$f" "$pat" && own+=("$f"); done
    done <<<"$files"
    [ "${#own[@]}" = 0 ] || sf+=("changes builder permissions or runner trust config, so a human merges: $(printf '%s\n' "${own[@]}" | sort -u | tr '\n' ' ')")
    risky=$(printf '%s\n' "${PLAN_META:-}" | yq -r '(.risk // []) | length' 2>/dev/null || echo 0); [[ "$risky" =~ ^[0-9]+$ ]] || risky=0
    if [ "$risky" -gt 0 ] && { [ -z "$(risk_review_model)" ] || [ "${V_MODEL:-}" != "$(risk_review_model)" ]; }; then
      sf+=("the plan is risk-flagged and had no review by verifier.risk_review_model")
    fi
    never_merge_repo && sf+=("$REPO is in never_auto_merge_repos")
    [ "$(jq -r '.reviewDecision // ""' <<<"$view")" != CHANGES_REQUESTED ] || sf+=("a reviewer has requested changes")
    [ "$unres" = 0 ] || sf+=("unresolved review threads: $unres")
    [ "$behind" = 0 ] || sf+=("the branch is $behind commit(s) behind $(jq -r .baseRefName <<<"$view")")
    [ "$ci" = pass ] || sf+=("CI is '$ci' on ${SHA:0:7}")
    # Hard stops (any repo, any policy), verification proof and the rework limit (computed above for every policy)
    local hui=false
    while IFS= read -r hsr; do [ -n "$hsr" ] && sf+=("HARD STOP, needs a human: $hsr"); done <<<"$hs_all"
    [ "${CHECKS_PASSED:-0}" -gt 0 ] || sf+=("no verification proof: the runner checks ran no test or build command")
    [ "$rework" -le "$maxr" ] || sf+=("$rework rework cycles (limit $maxr)")
    case "$(repo_cfg .project.type)" in flutter) grep -qE '\.dart$' <<<"$files" && hui=true ;; *) grep -qE '\.(tsx|jsx|vue|svelte|astro|css|scss|html)$' <<<"$files" && hui=true ;; esac
    if [ "$hui" = true ] && [ "$(cfgd .verified_automerge.require_ui_proof true)" = true ] && ! { [ -n "$EV_URL" ] && [ -z "$EV_MISSING$EV_FAILS" ]; } && [ -z "$(repo_cfg .commands.e2e | grep -vx null)" ]; then
      sf+=("no verification proof for a UI change: needs published screenshots/evidence or an e2e check")
    fi
    if [ "$vpol" = true ] && [ "$(cfgd .verified_automerge.honor_never_paths false)" = true ]; then   # opt-in: the repo's own automerge.never_paths also stop it
      local -a nvp=(); local nf nq; mapfile -t nvp < <(repo_cfg '.automerge.never_paths[]?')
      while IFS= read -r nf; do [ -n "$nf" ] || continue
        for nq in "${nvp[@]}"; do { [ -n "$nq" ] && [ "$nq" != null ]; } && path_match "$nf" "$nq" && { sf+=("repo never_paths (honor_never_paths): $nf"); break; }; done
      done <<<"$files"
    fi
    # merge:owner and class:prod on the issue or PR are a per-issue hold under every policy
    if jq -e 'any(.labels[]?; .name == "merge:owner")' <<<"$view" >/dev/null 2>&1 \
       || gh issue view "$ISSUE" -R "$REPO" --json labels --jq '[.labels[].name] | index("merge:owner") != null' 2>/dev/null | grep -qx true; then
      sf+=("merge:owner is set: the owner merges this one")
    fi
    if jq -e 'any(.labels[]?; .name == "class:prod")' <<<"$view" >/dev/null 2>&1 \
       || gh issue view "$ISSUE" -R "$REPO" --json labels --jq '[.labels[].name] | index("class:prod") != null' 2>/dev/null | grep -qx true; then
      sf+=("class:prod is never auto-merged")
    fi
    reasons=("${sf[@]}"); pol=(); mode=on; cls=staging_first; [ "$vpol" = true ] && cls=verified
  fi
  [ "$auto" != true ] || { reasons+=("${pol[@]}"); pol=(); }
  gj=$(jq -cn --arg m "$mode" --arg c "$cls" --argjson l "$lines" --argjson r "$rework" --arg ci "$ci" --arg sha "$SHA" --args '{mode:$m,class:$c,lines:$l,rework:$r,ci:$ci,sha:$sha,reasons:$ARGS.positional}' -- "${reasons[@]}")
  echo "$gj" > "$RUN/merge-gate.json"
  if [ "$resync" = true ]; then
    local x; local -a rest=()
    for x in "${reasons[@]}"; do case "$x" in "the branch is "*" behind "*|"CI is '"*) ;; *) rest+=("$x") ;; esac; done
    if [ "${#rest[@]}" = 0 ]; then
      stage merge_resync "$gj"; log info gate "PR #$1 is $behind commit(s) behind: syncing with $REPO_DEFAULT and re-checking instead of stopping"
      return 3
    fi
  fi
  if [ "${#reasons[@]}" -gt 0 ]; then
    stage merge_blocked "$gj"
    { echo "<!-- tars:merge-gate $gj -->"; echo "**Merge gate: not merged** (automerge \`$mode\`, class \`$cls\`, $lines lines, head \`${SHA:0:7}\`). Labelled \`needs-owner\`: merge it yourself or send it back."
      echo; printf -- '- %s\n' "${reasons[@]}"
      [ "${#pol[@]}" = 0 ] || { echo; echo "Also worth a look:"; printf -- '- %s\n' "${pol[@]}"; }; } > "$RUN/merge-gate.md"
    gh pr comment "$1" -R "$REPO" --body-file "$RUN/merge-gate.md" >/dev/null
    gh pr edit "$1" -R "$REPO" --add-label needs-owner >/dev/null 2>&1; gh issue edit "$ISSUE" -R "$REPO" --add-label needs-owner >/dev/null
    return 1
  fi
  if [ "$mode" != on ]; then
    log info would_merge "automerge $mode: would squash-merge PR #$1 at ${SHA:0:7}" "$gj"; stage would_merge "$gj"
    { echo "<!-- tars:merge-gate $gj -->"; echo "**Ready for a human to merge** at \`${SHA:0:7}\`: checks green, secret scan clean, independent review PASS by \`${V_TOOL:-?}/${V_MODEL:-?}\`. The runner does not merge (automerge \`$mode\`)."
      [ "${#pol[@]}" = 0 ] || { echo; echo "Look at these before you merge:"; printf -- '- %s\n' "${pol[@]}"; }; } > "$RUN/merge-gate.md"
    gh pr ready "$1" -R "$REPO" >/dev/null 2>&1; gh pr edit "$1" -R "$REPO" --add-label ready-to-merge >/dev/null 2>&1
    gh pr comment "$1" -R "$REPO" --body-file "$RUN/merge-gate.md" >/dev/null
    gh issue edit "$ISSUE" -R "$REPO" --add-label ready-to-merge --remove-label building >/dev/null
    notify_send "tars-runner: $REPO PR #$1 is ready for you to merge"; return 0
  fi
  # The verification proof is recorded on the PR before anything merges; if it can't be posted, nothing merges
  local pj dep=""; pj=$(jq -cn --arg sha "$SHA" --arg ci "$ci" --argjson cp "${CHECKS_PASSED:-0}" --arg vm "${V_MODEL:-?}" --arg vt "${V_TOOL:-?}" --arg ev "${EV_URL:-}" --arg run "$RUN_ID" --argjson l "$lines" --arg cls "$cls" \
    '{sha:$sha,ci:$ci,checks_passed:$cp,verifier:$vm,verifier_tool:$vt,evidence:$ev,run:$run,lines:$l,class:$cls,hard_stops:"none"}')
  pj=${pj//-->/--\\u003e}
  { echo "<!-- tars:verification-proof $pj -->"; echo "**Verification proof (recorded before merge)** for head \`${SHA:0:7}\`"
    echo "- Runner checks: green ($CHECKS_PASSED command(s) ran: install/test/typecheck/build/e2e as configured); gitleaks clean"
    echo "- CI on this head: \`$ci\`; branch up to date; no unresolved review threads"
    echo "- Independent review: **PASS** by \`${V_TOOL:-?}/${V_MODEL:-?}\` on this exact SHA"
    echo "- Evidence: ${EV_URL:-none required (no UI proof configured or no UI change)}"
    echo "- Hard-stop scan (prod DB migrations, grants/RLS/policies, auth, billing/Stripe/IAP, secrets, workflow/deploy config): **none hit**"
    echo "- Size: $lines changed lines (not a blocker when verification passes); rework cycles: $rework; run \`$RUN_ID\`"; } > "$RUN/verification-proof.md"
  if ! gh pr comment "$1" -R "$REPO" --body-file "$RUN/verification-proof.md" >/dev/null 2>&1; then
    stage merge_blocked "$gj"; log error gate "could not record the verification proof on PR #$1; not merging"
    gh issue edit "$ISSUE" -R "$REPO" --add-label needs-owner >/dev/null 2>&1; return 1
  fi
  gh pr ready "$1" -R "$REPO" >/dev/null 2>&1
  # merge_policy.<repo>.admin_override: true adds --admin, for a ruleset that wants an approving review the PR's own
  # author can't give. Still pinned to the verified SHA.
  local -a madmin=(); [ "$(cfg ".merge_policy[\"$REPO\"].admin_override // false" 2>/dev/null)" = true ] && madmin=(--admin)
  _MERGE=1; gh pr merge "$1" -R "$REPO" --squash "${madmin[@]}" --match-head-commit "$SHA" > "$RUN/merge.log" 2>&1; f=$?; _MERGE=0
  if [ "$f" != 0 ]; then
    stage merge_failed; gh pr comment "$1" -R "$REPO" --body "Merge gate passed, but \`gh pr merge\` failed (run \`$RUN_ID\`). Labelled \`needs-owner\`." >/dev/null
    gh issue edit "$ISSUE" -R "$REPO" --add-label needs-owner >/dev/null; return 1
  fi
  stage merged "$gj"
  dep="Merging does not deploy; deploy stays manual."
  if pd_enabled "$REPO"; then
    if [ -n "$(pd_get "$(pd_block "$REPO")" .deploy_workflow "")" ]; then dep="This repo's own workflow deploys to production on merge (no pre-deploy staging gate; staging was the pre-merge preview and CI). The runner validates production afterwards and rolls back automatically on failure."
    else dep="Production deploy follows automatically after a staging smoke test, is validated post-deploy and rolls back on failure."; fi
  fi
  { echo "<!-- tars:merge-gate $gj -->"; echo "**Merged by the runner** (squash, \`--match-head-commit ${SHA:0:7}\`): checks green, gitleaks clean, verifier PASS on this SHA, required evidence present, class \`$cls\`, $lines lines, $rework rework cycle(s), branch up to date, CI green. $dep"; } > "$RUN/merge-gate.md"
  gh pr comment "$1" -R "$REPO" --body-file "$RUN/merge-gate.md" >/dev/null
  gh pr edit "$1" -R "$REPO" --add-label merged >/dev/null 2>&1
  gh issue edit "$ISSUE" -R "$REPO" --add-label merged --remove-label building --remove-label needs-owner --remove-label in-review >/dev/null 2>&1
  return 0
}

stop_all() {
  local s pid pids p
  for s in "$BASE"/state/slots/*/; do
    [ -f "$s/pid" ] || continue
    pid=$(cat "$s/pid")
    # Process group kill alone is not enough: bash's setpgid can fail under launchd, and GNU timeout puts the builder in its own group. Kill the whole tree by pid.
    pids=$(proc_tree "$pid" | tr '\n' ' ')
    kill -TERM -- "-$pid" 2>/dev/null
    for p in $pids; do kill -TERM "$p" 2>/dev/null; done
    [ -f "$s/wt" ] && kill_wt_procs "$(cat "$s/wt")"
    [ -f "$s/before_wt" ] && kill_wt_procs "$(cat "$s/before_wt")"   # runner-served preview for the before capture
    sleep 5
    for p in $pids; do kill -KILL "$p" 2>/dev/null; done
  done
  local lp ldir
  for ldir in "$BASE"/state/prod-deploy/*/lock; do
    [ -d "$ldir" ] || continue
    lp=$(cat "$ldir/pid" 2>/dev/null) || continue
    pids=$(proc_tree "$lp" | tr '\n' ' ')
    kill -TERM -- "-$lp" 2>/dev/null
    for p in $pids; do kill -TERM "$p" 2>/dev/null; done
    sleep 2
    for p in $pids; do kill -KILL "$p" 2>/dev/null; done
  done
  log warn kill_switch "STOP present: stopped all jobs (claimed issues stay labelled building)"
}

# ── commands ─────────────────────────────────────────────────────────────────
status() {
  echo "tars-runner $VERSION  base=$BASE"
  echo "config: ${CFG:-none found}"
  echo "mode: $MODE   (config dry_run=$(cfg .dry_run), ARMED=$([ -f "$BASE/ARMED" ] && echo yes || echo no))"
  echo "auto_merge: $(auto_merge_on && echo on || echo off)   prod_deploy: $(prod_deploy_on && echo on || echo off)"
  echo "PAUSE: $([ -f "$BASE/PAUSE" ] && echo present || echo absent)   STOP: $([ -f "$BASE/STOP" ] && echo present || echo absent)"
  echo "local heartbeat: $(cat "$BASE/state/heartbeat_local" 2>/dev/null || echo none)"
  echo "active jobs: $(active_jobs)"
  echo "--- last log lines"; tail -n 8 "$LOG" 2>/dev/null | redact
  return 0   # no log yet is fine
}

expect_rc() { # $1 want $2 got $3 label
  if [ "$2" -eq "$1" ]; then echo "ok: $3"; else echo "FAIL: $3 (rc=$2, want $1)"; return 1; fi
}
selftest_guard() { # proves the guards refuse what they should. GH_BIN is replaced by a stub, so no network call is possible
  local rc fails=0 tmp s c
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/tars-selftest.XXXXXX") || return 1
  printf '#!/bin/sh\nexit 0\n' > "$tmp/gh"; chmod 755 "$tmp/gh"; GH_BIN="$tmp/gh"
  # the guards are tested against the shipped defaults, whatever your own config says
  printf 'dry_run: true\nauto_merge: false\nprod_deploy: false\nowner_github_login: selftest-owner\nlanes: {claude: {enabled: true, allowed_models: [claude-opus-5-6, claude-sonnet-5-6, claude-fable-5-2]}, mac-agy: {enabled: true}, deepseek: {enabled: true}}\n' > "$tmp/off.yaml"
  sed 's/auto_merge: false/auto_merge: true/' "$tmp/off.yaml" > "$tmp/on.yaml"
  CFG="$tmp/off.yaml"
  t() { local want=$1 label=$2; shift 2; "$@" >/dev/null 2>&1; rc=$?; expect_rc "$want" "$rc" "$label" || fails=1; }
  DRY=true; MODE=dry_run
  t 98 "dry-run gh issue edit refused" gh issue edit 1 -R your-org/your-app --add-label building
  t 98 "dry-run gh issue comment refused" gh issue comment 1 -R your-org/your-app --body x
  t 98 "dry-run gh api -X PATCH refused" gh api -X PATCH repos/x/y/issues/1
  t 98 "dry-run gh api -f (implicit POST) refused" gh api repos/x/y/labels -f name=x
  t 98 "dry-run gh variable set refused" gh variable set X --body y -R x/y
  t 98 "dry-run unknown gh subcommand refused" gh project item-add 1
  t 0  "dry-run gh issue list allowed" gh issue list -R your-org/your-app
  DRY=false; MODE=live
  t 95 "live: the runner can't approve a plan" gh issue edit 1 -R your-org/your-app --add-label "plan:approved,lane:claude"
  t 97 "live: gh pr merge refused while auto_merge is off" eval '_MERGE=1; gh pr merge 1 --match-head-commit abc; rc=$?; _MERGE=0; (exit $rc)'
  CFG="$tmp/on.yaml"
  t 97 "live, auto_merge on: gh pr merge refused outside the merge gate" gh pr merge 1 -R your-org/your-app
  t 97 "live, auto_merge on: gh pr merge refused without a pinned head" eval '_MERGE=1; gh pr merge 1; rc=$?; _MERGE=0; (exit $rc)'
  t 96 "live: gh workflow run refused outside the staging follower" gh workflow run deploy.yml
  CFG="$tmp/off.yaml"; DRY=true; MODE=dry_run
  # reviewer family: a model never reviews its own family
  local lane model fam
  for s in claude:claude-opus-5-6 deepseek:deepseek/deepseek-flash mac-agy:gemini-4-neon-high; do
    lane=${s%%:*}; model=${s#*:}; PLAN_VERIFIER_MODEL="$model"; fam=$(model_family "$model")
    if pick_verifier "$lane" "$model" && [ "$(model_family "$V_MODEL")" != "$fam" ]; then echo "ok: $lane is reviewed by $V_MODEL, even when the plan asks for $model"
    else echo "FAIL: $lane reviewer is '${V_MODEL:-none}'"; fails=1; fi
  done
  PLAN_VERIFIER_MODEL=""
  # PATH shims, run for real from a temp folder whose "real" tools only say they were reached
  mkdir -p "$tmp/base/shims" "$tmp/real"
  for s in git npm npx pnpm yarn gh wrangler fly; do printf '#!/bin/sh\necho reached\n' > "$tmp/real/$s"; done; chmod 755 "$tmp/real"/*
  ( BASE="$tmp/base"; write_shims ) || { echo "FAIL: shims could not be written"; fails=1; }
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    ( PATH="$tmp/base/shims:$tmp/real:/usr/bin:/bin"; command $c ) >/dev/null 2>&1; rc=$?   # word splitting on purpose
    expect_rc 126 "$rc" "builder shim refuses: $c" || fails=1
  done <<'CMDS'
gh pr list
wrangler deploy
fly deploy
git push origin main
git -C . push
git -c alias.p=push p
git remote add x y
npm run deploy
npm publish
npm install -g x
npx wrangler deploy
pnpm publish
yarn publish
CMDS
  for c in "git status" "git commit -m push" "npm test" "npx vitest run"; do
    ( PATH="$tmp/base/shims:$tmp/real:/usr/bin:/bin"; command $c ) 2>/dev/null | grep -qx reached; rc=$?
    expect_rc 0 "$rc" "builder shim allows: $c" || fails=1
  done
  # a shim must skip its own folder however PATH spells it, or it would run itself forever
  ln -s "$tmp/base/shims" "$tmp/link"
  for s in "$tmp/base//shims" "$tmp/link"; do
    ( ulimit -t 5; PATH="$s:$tmp/real:/usr/bin:/bin"; command git status ) 2>/dev/null | grep -qx reached; rc=$?
    expect_rc 0 "$rc" "builder shim finds the real git from ${s#"$tmp"/}" || fails=1
  done
  for s in "claude-opus-5-6=claude-opus-5-6" "opus=claude-opus-5-6" "Opus 5.6=claude-opus-5-6" "Claude Sonnet 5.6=claude-sonnet-5-6" \
           "anthropic/claude-sonnet-5.6=claude-sonnet-5-6" "fable=claude-fable-5-2" "claude-opus-4-1=" "gemini-4-neon-high=" "="; do
    c=$(claude_model "${s%%=*}" || true)
    if [ "$c" = "${s#*=}" ]; then echo "ok: model '${s%%=*}' -> '${c:-rejected}'"; else echo "FAIL: model '${s%%=*}' -> '$c' (want '${s#*=}')"; fails=1; fi
  done
  unset -f t; rm -rf "$tmp"
  [ "$fails" = 0 ] && echo "guard self-test passed" || echo "guard self-test FAILED"
  return "$fails"
}

# ── staging follower (only for repos listed in staging_deploy) ─────────────────────────────────────────────────
STAGING_ACTIVE_RE='^(queued|in_progress|waiting|requested|pending)$'
staging_follow() { # every cycle; checks each staging_deploy repo at most every staging_deploy_check_sec (300)
  local r wf ref inp every now last head runs active ok latest lst lsha lurl fkey
  every=$(cfgd .staging_deploy_check_sec 300); now=$(date +%s)
  mkdir -p "$BASE/state/staging"
  while IFS= read -r r; do
    { [ -n "$r" ] && [ "$r" != null ]; } || continue
    REPO="$r"; ISSUE=""
    last=$(cat "$BASE/state/staging/${r//\//__}.checked" 2>/dev/null || echo 0)
    [ $((now - last)) -ge "$every" ] || continue
    echo "$now" > "$BASE/state/staging/${r//\//__}.checked"
    wf=$(cfgd ".staging_deploy[\"$r\"].workflow" ""); ref=$(cfgd ".staging_deploy[\"$r\"].ref" main); inp=$(cfgd ".staging_deploy[\"$r\"].sha_input" sha)
    # staging only: the workflow file name must say staging and must not name production
    if ! [[ "$wf" =~ ^[A-Za-z0-9._-]+\.ya?ml$ ]] || [[ "$wf" != *staging* ]] || [[ "$wf" =~ prod|promot|release ]]; then
      log_every "staging-wf-$r" 3600 error staging_deploy "refused staging_deploy workflow '$wf' for $r: it must be a staging workflow file name (contains 'staging', never prod/promotion/release)"; continue
    fi
    head=$(gh api "repos/$r/commits/$ref" --jq .sha 2>/dev/null) || { log warn staging_deploy "could not read $r $ref HEAD"; continue; }
    runs=$(gh api "repos/$r/actions/workflows/$wf/runs?per_page=30" --jq '[.workflow_runs[] | {id, status, conclusion, head_sha, html_url, created_at}]' 2>/dev/null) \
      || { log warn staging_deploy "could not list $wf runs for $r"; continue; }
    active=$(jq -r --arg re "$STAGING_ACTIVE_RE" '[.[] | select(.status | test($re))] | length' <<<"$runs")
    if [ "${active:-0}" -gt 0 ]; then log_every "staging-active-$r" 1800 info staging_deploy "$wf already running for $r; waiting"; continue; fi
    ok=$(jq -r '[.[] | select(.conclusion == "success")] | first | .head_sha // ""' <<<"$runs")
    [ "$ok" = "$head" ] && continue   # staging already runs HEAD
    latest=$(jq -c --arg h "$head" '[.[] | select(.head_sha == $h and .status == "completed")] | first // empty' <<<"$runs")
    if [ -n "$latest" ]; then   # HEAD was already deployed and did not succeed: log it once, never redispatch this SHA
      lst=$(jq -r .conclusion <<<"$latest"); lurl=$(jq -r .html_url <<<"$latest"); fkey="$BASE/state/staging/${r//\//__}.failed"
      if [ "$(cat "$fkey" 2>/dev/null)" != "$head" ]; then
        log error staging_deploy "staging deploy of ${head:0:8} ended '$lst' and will not be retried until $ref moves: $lurl"
        echo "$head" > "$fkey"
      fi
      continue
    fi
    lsha=${ok:0:8}
    if [ "$DRY" = true ]; then
      log_every "staging-dry-$r-$head" 3600 info would_deploy_staging "DRY RUN: would dispatch $wf for $r at ${head:0:8} (staging runs ${lsha:-nothing yet})"; continue
    fi
    if _STAGING=1 gh workflow run "$wf" -R "$r" --ref "$ref" -f "$inp=$head" >/dev/null 2>&1; then
      log info staging_deploy "dispatched $wf for ${head:0:8} (staging was at ${lsha:-unknown})" "$(jq -cn --arg s "$head" --arg w "$wf" '{sha:$s,workflow:$w}')"
    else
      log error staging_deploy "could not dispatch $wf for $r at ${head:0:8}"
    fi
  done < <(cfg '.staging_deploy // {} | keys | .[]' 2>/dev/null)
  REPO=""; ISSUE=""
}

one_cycle() {
  if [ -z "$CFG" ]; then echo "no config: set TARS_CONFIG, or copy tars.config.example.yaml to $BASE/tars.config.yaml" >&2; return 2; fi
  setup_dirs
  rotate_logs
  acquire_cycle_lock || { log info cycle_skip "previous cycle still running"; return 0; }
  # shellcheck disable=SC2064
  trap "release_cycle_lock" EXIT
  decide_mode
  if [ -f "$BASE/STOP" ]; then
    [ -f "$BASE/state/stop.logged" ] || { stop_all; touch "$BASE/state/stop.logged"; }
    return 0
  fi
  rm -f "$BASE/state/stop.logged"
  if [ -f "$BASE/PAUSE" ]; then   # paused: no new claims and no heartbeat (the dead-man check should notice)
    local last; last=$(cat "$BASE/state/pause.logged" 2>/dev/null || echo 0)
    if [ $(( $(date +%s) - last )) -ge 600 ]; then log info paused "PAUSE present: not polling, no heartbeat"; date +%s > "$BASE/state/pause.logged"; fi
    return 0
  fi
  preflight || { log error preflight "preflight failed; nothing polled this cycle"; return 1; }
  heartbeat
  reap_slots
  poll_cycle
  staging_follow
  prod_deploy_follow
}

main() {
  local cmd=once
  while [ $# -gt 0 ]; do
    case "$1" in
      --once) cmd=once ;;
      --dry-run) DRY_RUN=1; export DRY_RUN ;;
      --loop) cmd=loop ;;
      --status) cmd=status ;;
      --selftest-guard) cmd=selftest ;;
      --prod-deploy-dry-run) cmd=pddry; CLI_ARG="${2:-}"; shift ;;
      --prod-deploy-ack) cmd=pdack; CLI_ARG="${2:-}"; CLI_SHA="${3:-}"; shift; [ $# -gt 1 ] && shift ;;
      --hard-stops) cmd=hscheck; CLI_ARG="${2:-}"; shift ;;
      --force-lane) FORCE_LANE="${2:-}"; shift ;;
      --only) ONLY="${2:-}"; shift ;;
      -h|--help) sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'; return 0 ;;
      *) echo "unknown argument: $1" >&2; return 2 ;;
    esac
    shift
  done
  case "$FORCE_LANE" in   # claude is deliberately not forceable: only a lane:claude label opts an issue in
    ""|deepseek|mac-agy) ;;
    claude) echo "--force-lane claude is not allowed: label the issue lane:claude instead" >&2; return 2 ;;
    *) echo "--force-lane must be deepseek or mac-agy" >&2; return 2 ;;
  esac
  if [ -n "$FORCE_LANE" ] && [ -z "$ONLY" ]; then echo "--force-lane needs --only owner/repo#N" >&2; return 2; fi
  [ "$cmd" = selftest ] || mkdir -p "$BASE/logs"
  case "$cmd" in
    status) decide_mode >/dev/null 2>&1; status ;;
    selftest) LOG=/dev/null; selftest_guard ;;
    pddry) LOG="$BASE/logs/prod-deploy-cli.log"; REPO="$CLI_ARG"; [ -n "$CLI_ARG" ] || { echo "usage: --prod-deploy-dry-run owner/repo" >&2; return 2; }
           mkdir "$(pd_dir "$CLI_ARG")/lock" 2>/dev/null || { echo "a prod deploy job is running for $CLI_ARG; try again when it ends" >&2; return 1; }
           echo "$BASHPID" > "$(pd_dir "$CLI_ARG")/lock/pid"
           pd_run "$CLI_ARG" true; local drc=$?
           [ "$(cat "$(pd_dir "$CLI_ARG")/lock/pid" 2>/dev/null)" = "$BASHPID" ] && rm -rf "$(pd_dir "$CLI_ARG")/lock"
           return $drc ;;
    pdack) LOG="$BASE/logs/prod-deploy-cli.log"; [ -n "$CLI_ARG" ] || { echo "usage: --prod-deploy-ack owner/repo [sha]" >&2; return 2; }
           local full held; held=$(cat "$(pd_dir "$CLI_ARG")/held" 2>/dev/null); { [ -z "${CLI_SHA:-}" ] || [[ "$CLI_SHA" =~ ^[0-9a-f]{7,40}$ ]]; } || { echo "that is not a commit sha" >&2; return 2; }; [ -n "${CLI_SHA:-$held}" ] || { echo "give the commit you deployed: --prod-deploy-ack owner/repo <sha> (there is no held commit to default to)" >&2; return 2; }
           full=$(gh api "repos/$CLI_ARG/commits/${CLI_SHA:-$held}" --jq .sha 2>/dev/null) || { echo "unknown commit" >&2; return 1; }
           echo "$full" > "$(pd_dir "$CLI_ARG")/last"; rm -f "$(pd_dir "$CLI_ARG")/held" "$(pd_dir "$CLI_ARG")/failed"; echo "production for $CLI_ARG recorded as ${full:0:8}" ;;
    hscheck) LOG="$BASE/logs/prod-deploy-cli.log"; [[ "$CLI_ARG" == */*#[0-9]* ]] || { echo "usage: --hard-stops owner/repo#N" >&2; return 2; }; REPO="${CLI_ARG%#*}"; hard_stops_pr "${CLI_ARG#*#}" ;;
    once) set -m; one_cycle ;;
    loop) set -m; while :; do ( one_cycle ); sleep "$(cfgd .poll_interval_sec 120)"; done ;;
  esac
}

# Optional webhook: posts {"text": ...} (Slack-compatible) to TARS_NOTIFY_WEBHOOK_URL. Without one it does nothing; the log
# always has the same event. Live mode only, unless the caller passes force.
notify_send() { # $1 text [$2 force]
  [ -n "${TARS_NOTIFY_WEBHOOK_URL:-}" ] && { [ "$DRY" = false ] || [ "${2:-}" = force ]; } || return 0
  jq -cn --arg t "$1" '{text:$t}' | curl -fsS --max-time 15 -H 'Content-Type: application/json' --data-binary @- "$TARS_NOTIFY_WEBHOOK_URL" >/dev/null 2>&1 \
    || log warn notify "webhook post failed"
}

# TARS_RUNNER_SOURCE_ONLY=1 loads the functions without running (unit tests, manual smoke tests).
if [ "${TARS_RUNNER_SOURCE_ONLY:-0}" != 1 ]; then main "$@"; fi
