#!/usr/bin/env bash
# install.sh: install TARS Runner in DRY-RUN mode. Run it from a clone of this repo.
#
# It copies the scripts to TARS_HOME (default ~/tars-runner), creates tars.config.yaml from the example when there is
# none, and on macOS writes the two LaunchAgents to ~/Library/LaunchAgents. It never arms the runner. It refuses to touch
# a TARS_HOME that is armed or whose config is live, so to upgrade: delete ARMED, set dry_run: true, run it, re-arm.
#
# Usage: ./install.sh [--home DIR] [--github-login NAME] [--load] [--yes]
#        ./install.sh --unload
#   --home DIR           install here instead of $TARS_HOME or ~/tars-runner
#   --github-login NAME  put this login in a newly created config
#   --load               start the LaunchAgents now, still in dry run (macOS)
#   --unload             stop the LaunchAgents and remove their plists; TARS_HOME is kept
#   --yes                ask nothing: use the flags and defaults

set -u   # keep this file bash 3.2 compatible: it is what explains how to get bash 5
SRC="$(cd "$(dirname "$0")" && pwd)"
DEST="${TARS_HOME:-$HOME/tars-runner}" LOGIN="" LOAD=false UNLOAD=false YES=false
AGENTS="$HOME/Library/LaunchAgents"
LABELS="com.tars-runner.daemon com.tars-runner.planner"
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
die() { echo "install: $*" >&2; exit 1; }

while [ $# -gt 0 ]; do
  case "$1" in
    --home) [ $# -ge 2 ] || die "--home needs a folder"; DEST="$2"; shift ;;
    --github-login) [ $# -ge 2 ] || die "--github-login needs a name"; LOGIN="$2"; shift ;;
    --load) LOAD=true ;;
    --unload) UNLOAD=true ;;
    --yes|-y) YES=true ;;
    -h|--help) sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "install: unknown argument $1 (see --help)" >&2; exit 2 ;;
  esac
  shift
done
MAC=false; [ "$(uname -s)" = Darwin ] && MAC=true

if [ "$UNLOAD" = true ]; then
  [ "$MAC" = true ] || die "--unload is for macOS LaunchAgents; remove your cron or systemd entries by hand"
  for l in $LABELS; do
    if launchctl bootout "gui/$(id -u)/$l" 2>/dev/null; then echo "stopped $l"; else echo "$l was not running"; fi
    rm -f "${AGENTS:?}/${l:?}.plist"
  done
  exit 0
fi

# ── checks that must pass before anything is written ─────────────────────────
# shellcheck disable=SC2088  # "~/" is matched as text
case "$DEST" in "~/"*) DEST="$HOME/${DEST#\~/}" ;; /*) ;; *) DEST="$PWD/$DEST" ;; esac
[ -z "$LOGIN" ] || printf '%s' "$LOGIN" | grep -qE '^[A-Za-z0-9-]+$' || die "'$LOGIN' is not a GitHub login"
missing=""
for b in bash git gh jq yq python3; do command -v "$b" >/dev/null 2>&1 || missing="$missing $b"; done
if [ -n "$missing" ]; then
  echo "Missing:$missing" >&2
  [ "$MAC" = true ] && echo "Install them with: brew install bash git gh jq yq python coreutils gitleaks" >&2
  exit 1
fi
# shellcheck disable=SC2016  # expanded by the bash being checked
bash -c '[ "${BASH_VERSINFO[0]}" -ge 5 ]' || die "bash 5 or newer must come first on PATH (macOS: brew install bash)"
yq --version 2>/dev/null | grep -qi mikefarah || die "yq must be mikefarah/yq v4: https://github.com/mikefarah/yq"
command -v gitleaks >/dev/null 2>&1 || echo "note: gitleaks is not installed; the runner needs it before live mode"
command -v gtimeout >/dev/null 2>&1 || command -v timeout >/dev/null 2>&1 \
  || echo "note: GNU timeout is not installed (macOS: brew install coreutils); the runner needs it before live mode"

if [ -e "$DEST/ARMED" ]; then die "$DEST/ARMED exists, so that runner is armed. Delete ARMED first, or pick another folder with --home."; fi
for c in "$DEST/tars.config.yaml" "$DEST/runner.yml"; do
  [ -f "$c" ] || continue
  dry=$(yq -r '.dry_run' "$c" 2>/dev/null)
  [ "$dry" = true ] || die "$c has dry_run: ${dry:-unreadable}. Set dry_run: true first, or pick another folder with --home."
done

# ── files ────────────────────────────────────────────────────────────────────
if [ ! -d "$DEST" ]; then { mkdir -p "$DEST" && chmod 700 "$DEST"; } || die "cannot create $DEST"; fi
DEST="$(cd "$DEST" && pwd)"
mkdir -p "$DEST/bin" "$DEST/prompts" "$DEST/docs" "$DEST/launchd" "$DEST/logs" "$DEST/state" || die "cannot write to $DEST"
if [ "$SRC" != "$DEST" ]; then
  { cp "$SRC"/bin/*.sh "$SRC"/bin/*.py "$DEST/bin/" && cp "$SRC"/prompts/*.md "$DEST/prompts/" && cp "$SRC"/docs/*.md "$DEST/docs/" \
    && cp "$SRC"/launchd/*.example "$DEST/launchd/" \
    && cp "$SRC/tars.config.example.yaml" "$SRC/pipeline.config.example.yml" "$SRC/.env.example" "$DEST/"; } || die "copy failed"
  chmod 755 "$DEST"/bin/*
fi
if [ -f "$DEST/tars.config.yaml" ]; then
  echo "kept    $DEST/tars.config.yaml"
else
  if [ -z "$LOGIN" ] && [ "$YES" = false ] && [ -t 0 ]; then
    printf 'Your GitHub login (Enter to fill it in later): '; read -r LOGIN
    printf '%s\n' "$LOGIN" | grep -qE '^[A-Za-z0-9-]*$' || die "'$LOGIN' is not a GitHub login"
  fi
  sed "s/your-github-username/${LOGIN:-your-github-username}/g" "$DEST/tars.config.example.yaml" > "$DEST/tars.config.yaml" || die "cannot write the config"
  chmod 600 "$DEST/tars.config.yaml"; echo "created $DEST/tars.config.yaml (dry_run: true)"
fi

# ── schedule ─────────────────────────────────────────────────────────────────
if [ "$MAC" = true ]; then
  mkdir -p "$AGENTS"
  for l in $LABELS; do
    python3 - "$DEST/launchd/$l.plist.example" "$AGENTS/$l.plist.tmp" "$HOME" "$DEST" <<'PY' || die "could not render $l"
import sys
from xml.sax.saxutils import escape
src, out, home, tars = sys.argv[1:]
text = open(src).read().replace("__TARS_HOME__", escape(tars)).replace("__HOME__", escape(home))
open(out, "w").write(text)
PY
    plutil -lint "$AGENTS/$l.plist.tmp" >/dev/null || die "$AGENTS/$l.plist.tmp did not pass plutil -lint"
    mv "$AGENTS/$l.plist.tmp" "$AGENTS/$l.plist"; echo "wrote   $AGENTS/$l.plist"
  done
  if [ "$LOAD" = false ] && [ "$YES" = false ] && [ -t 0 ]; then
    printf 'Start polling now, in dry run? [y/N] '; read -r a; case "$a" in y|Y|yes) LOAD=true ;; esac
  fi
  if [ "$LOAD" = true ]; then
    gh auth status >/dev/null 2>&1 || die "gh is not logged in. Run: gh auth login, then ./install.sh --load"
    for l in $LABELS; do
      launchctl bootout "gui/$(id -u)/$l" 2>/dev/null
      launchctl bootstrap "gui/$(id -u)" "$AGENTS/$l.plist" || die "launchctl could not load $l"
      echo "started $l"
    done
  else
    echo "Not started. Start it with: ./install.sh --load"
  fi
else
  [ "$LOAD" = false ] || echo "note: --load is macOS only"
  cat <<EOF

Add these lines with 'crontab -e' to poll every 2 minutes and plan every 5:
  PATH=$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin
  */2 * * * * cd "$DEST" && TARS_HOME="$DEST" bash "$DEST/bin/tars-runner.sh" --once >> "$DEST/logs/daemon.out.log" 2>&1
  */5 * * * * cd "$DEST" && TARS_HOME="$DEST" bash "$DEST/bin/tars-planner.sh" --once >> "$DEST/logs/planner.out.log" 2>&1
On systemd, use a user timer with the same commands and KillMode=process, so builds outlive the poll that started them.
EOF
fi
cat <<EOF

TARS Runner is installed in DRY RUN: it reads GitHub and logs what it would build in $DEST/logs/runner.log.
Next: edit $DEST/tars.config.yaml, then check it with: TARS_HOME="$DEST" "$DEST/bin/tars-runner.sh" --status
Live mode needs both dry_run: false in that file and: touch "$DEST/ARMED"
EOF
