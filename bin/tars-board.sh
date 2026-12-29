#!/usr/bin/env bash
# tars-board.sh: what is every runner item doing right now?
#
# Prints a table of the open issues and PRs in the managed repos that carry a runner label (plan:*, lane:*, building,
# verifying, needs-owner, ready-to-merge, pipeline:hold, owner:interactive) or sit on a tars/* branch. Read-only.
#
# --sync also mirrors them to a GitHub Project, writing its Status field. It needs board.enabled: true, board.owner and
# board.project, and live mode; otherwise it writes the calls it would make to state/board/dry-run.log.
# The project's Status field needs these options: Planning, Building, In review, Waiting on owner, Stalled, Done
# (Interactive is optional). Closed items show Done for 7 days, then are archived. Items you add by hand are left alone.
#
# Usage: tars-board.sh [--json] [--sync [--dry-run]]

# shellcheck disable=SC2034  # LOG is read by the sourced runner functions
if [ "${BASH_VERSINFO[0]:-0}" -lt 5 ]; then echo "tars-board needs bash 5 or newer" >&2; exit 1; fi
set -uo pipefail
BDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export TARS_RUNNER_SOURCE_ONLY=1
# shellcheck source=tars-runner.sh disable=SC1091
source "$BDIR/tars-runner.sh"
LOG="$BASE/logs/board.log"
B_DRY=false B_SYNC=false B_JSON=false
B_DONE_DAYS=7

bgh() { # project writes: recorded, not made, unless the runner is live
  if [ "$B_DRY" = true ] || [ "$DRY" != false ]; then
    printf 'gh %s\n' "$*" >> "$BASE/state/board/dry-run.log"; [ "${2:-}" = item-add ] && echo "DRY-ITEM"; return 0
  fi
  command "$GH_BIN" "$@"
}

desired_status() { # $1 kind (issue|pr) $2 state (OPEN|CLOSED|MERGED) $3 labels (json array) [$4 url] -> Status option name
  [ "$2" = OPEN ] || { echo Done; return; }
  if [ -n "${4:-}" ] && ! has_label "$3" owner:interactive && grep -qxF -- "$4" "$BASE/state/stall/stalled-urls.txt" 2>/dev/null; then echo Stalled; return; fi
  jq -r --arg kind "$1" '. as $l | def has($x): $l | index($x) != null;
    if has("owner:interactive") then "Interactive"
    elif has("plan:needs-input") or has("needs-owner") or has("ready-to-merge") then "Waiting on owner"
    elif $kind == "pr" or has("verifying") or has("in-review") then "In review"
    elif has("plan:approved") or has("building") then "Building"
    elif has("plan:proposed") then "Waiting on owner"
    else "Planning" end' <<<"$3"
}

RUNNER_LABEL_SEL='[.labels[].name] | any(test("^(plan|lane):") or . == "building" or . == "verifying" or . == "needs-owner" or . == "ready-to-merge" or . == "pipeline:hold" or . == "owner:interactive")'

candidates() { # stdout: one JSON per open runner issue/PR: {url,kind,state,labels}
  local r
  while IFS= read -r r; do
    [ -n "$r" ] || continue
    command "$GH_BIN" issue list -R "$r" --state open --limit 300 --json number,title,url,labels \
      --jq ".[] | select($RUNNER_LABEL_SEL) | {url, repo:\"$r\", n:.number, title, kind:\"issue\", state:\"OPEN\", labels:[.labels[].name]} | @json" 2>/dev/null
    command "$GH_BIN" pr list -R "$r" --state open --limit 200 --json number,title,url,labels,headRefName \
      --jq ".[] | select((.headRefName | startswith(\"tars/\")) or ($RUNNER_LABEL_SEL)) | {url, repo:\"$r\", n:.number, title, kind:\"pr\", state:\"OPEN\", labels:[.labels[].name]} | @json" 2>/dev/null
  done < <(managed_repos)
}

board_print() { # stdout: a table, or JSON lines with --json
  local c st rows=""
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    st=$(desired_status "$(jq -r .kind <<<"$c")" OPEN "$(jq -c .labels <<<"$c")" "$(jq -r .url <<<"$c")")
    rows+=$(jq -c --arg s "$st" '. + {status:$s}' <<<"$c")$'\n'
  done < <(candidates)
  if [ "$B_JSON" = true ]; then printf '%s' "$rows"; return 0; fi
  [ -n "$rows" ] || { echo "nothing in flight"; return 0; }
  printf '%-17s %-32s %s\n' STATUS ITEM TITLE
  printf '%s' "$rows" | jq -rs 'sort_by(.status, .repo, .n)[] | [.status, (.repo + (if .kind == "pr" then " PR #" else " #" end) + (.n|tostring)), .title[0:70]] | @tsv' \
    | while IFS=$'\t' read -r a b d; do printf '%-17s %-32s %s\n' "$a" "$b" "$d"; done
}

project_items() { # $1 project node id -> one JSON per non-archived item: {id,status,url,kind,state,closed_at,labels}
  local after="" page
  while :; do
    page=$(command "$GH_BIN" api graphql -f query='query($id:ID!,$after:String){ node(id:$id){ ... on ProjectV2 { items(first:100, after:$after){
        pageInfo{ hasNextPage endCursor }
        nodes{ id isArchived status: fieldValueByName(name:"Status"){ ... on ProjectV2ItemFieldSingleSelectValue{ name } }
          content{ __typename
            ... on Issue{ url state closedAt labels(first:50){ nodes{ name } } }
            ... on PullRequest{ url state closedAt mergedAt labels(first:50){ nodes{ name } } } } } } } } }' \
      -f id="$1" ${after:+-f after="$after"} 2>/dev/null) || return 1
    jq -c '.data.node.items.nodes[] | select((.isArchived | not) and .content.url != null)
      | {id, status:(.status.name // ""), url:.content.url, kind:(if .content.__typename == "PullRequest" then "pr" else "issue" end),
         state:.content.state, closed_at:(.content.mergedAt // .content.closedAt // ""), labels:[.content.labels.nodes[].name]}' <<<"$page"
    [ "$(jq -r '.data.node.items.pageInfo.hasNextPage' <<<"$page")" = true ] || break
    after=$(jq -r '.data.node.items.pageInfo.endCursor' <<<"$page")
  done
}

board_sync() {
  [ "$(cfgd .board.enabled false)" = true ] || { echo "board.enabled is not true in the config" >&2; return 1; }
  local owner num pid fields fid items cands c url kind st labels item_id cur want added=0 edited=0 archived=0 cutoff
  owner=$(cfgd .board.owner "$(owner_login)"); num=$(cfgd .board.project "")
  [ -n "$num" ] || { log warn board "board.project is not set in the config"; return 1; }
  mkdir -p "$BASE/state/board"
  pid=$(command "$GH_BIN" project view "$num" --owner "$owner" --format json --jq .id 2>/dev/null) || { log error board "cannot read project $owner/$num"; return 1; }
  fields=$(command "$GH_BIN" project field-list "$num" --owner "$owner" --format json 2>/dev/null) || { log error board "cannot read project fields"; return 1; }
  fid=$(jq -r '.fields[] | select(.name == "Status") | .id' <<<"$fields")
  [ -n "$fid" ] || { log error board "project $owner/$num has no Status field"; return 1; }
  opt() { jq -r --arg n "$1" '.fields[] | select(.name == "Status") | .options[] | select(.name == $n) | .id' <<<"$fields"; }
  items=$(project_items "$pid") || { log error board "cannot list project items"; return 1; }
  cands=$(candidates)
  set_status() { # $1 item id $2 current $3 wanted
    [ "$2" = "$3" ] && return 0
    local o; o=$(opt "$3"); [ -n "$o" ] || { log warn board "no Status option named '$3'"; return 1; }
    bgh project item-edit --id "$1" --project-id "$pid" --field-id "$fid" --single-select-option-id "$o" >/dev/null 2>&1 \
      && edited=$((edited + 1)) || log warn board "could not set Status '$3' on item $1"
  }
  # 1) every open runner issue/PR is on the board with the right Status
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    url=$(jq -r .url <<<"$c"); kind=$(jq -r .kind <<<"$c"); labels=$(jq -c .labels <<<"$c")
    want=$(desired_status "$kind" OPEN "$labels" "$url")
    if [ "$want" = Interactive ] && [ -z "$(opt Interactive)" ]; then want="Waiting on owner"; fi
    item_id=$(jq -r --arg u "$url" 'select(.url == $u) | .id' <<<"$items" | head -1); cur=$(jq -r --arg u "$url" 'select(.url == $u) | .status' <<<"$items" | head -1)
    if [ -z "$item_id" ]; then
      item_id=$(bgh project item-add "$num" --owner "$owner" --url "$url" --format json --jq .id 2>/dev/null) || { log warn board "could not add $url"; continue; }
      added=$((added + 1)); cur=""
    fi
    set_status "$item_id" "$cur" "$want"
  done <<<"$cands"
  # 2) items that closed or merged: Done for B_DONE_DAYS, then archived. Open items not in the runner set are left alone.
  cutoff=$(date -u -v-"${B_DONE_DAYS}"d +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "${B_DONE_DAYS} days ago" +%Y-%m-%dT%H:%M:%SZ)
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    st=$(jq -r .state <<<"$c"); [ "$st" = OPEN ] && continue
    item_id=$(jq -r .id <<<"$c")
    if [[ "$(jq -r .closed_at <<<"$c")" < "$cutoff" ]]; then
      bgh project item-archive "$num" --owner "$owner" --id "$item_id" >/dev/null 2>&1 && archived=$((archived + 1)) || log warn board "could not archive item $item_id"
    else
      set_status "$item_id" "$(jq -r .status <<<"$c")" Done
    fi
  done <<<"$items"
  log info board "synced $owner/projects/$num: $(grep -c . <<<"$cands" || true) runner items; added $added, status changes $edited, archived $archived"
}

board_main() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --sync) B_SYNC=true ;;
      --json) B_JSON=true ;;
      --dry-run) B_DRY=true ;;
      -h|--help) sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'; return 0 ;;
      *) echo "unknown argument: $1" >&2; return 2 ;;
    esac; shift
  done
  if [ -z "$CFG" ]; then echo "no config: set TARS_CONFIG, or copy tars.config.example.yaml to $BASE/tars.config.yaml" >&2; return 2; fi
  mkdir -p "$BASE/logs" "$BASE/state/board" "$BASE/state/cache"
  decide_mode
  if [ "$B_SYNC" = true ]; then board_sync; else board_print; fi
}

if [ "${TARS_BOARD_SOURCE_ONLY:-0}" != 1 ]; then board_main "$@"; fi
