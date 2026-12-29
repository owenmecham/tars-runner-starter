#!/usr/bin/env bash
# tars-stall.sh: find work that has stopped moving. Read-only on GitHub; it changes no labels and re-runs nothing.
#
# It fingerprints every open runner item (labels, PR head, CI results, last update, last runner log event). A changed
# fingerprint resets the item's clock. An item idle past its state's threshold (stall.*_hours) is reported, then reported
# again every stall.repeat_hours while it stays put. A `stall:snooze` label silences an item while the label is on.
# It also reports a queue stall: runnable candidates, nothing running and nothing claimed for stall.queue_min.
# Items labelled pipeline:hold or owner:interactive are ignored: a human parked them.
#
# Output goes to stdout, and to TARS_NOTIFY_WEBHOOK_URL when that is set. Run it by hand or from cron.
# Usage: tars-stall.sh [--all]     --all also lists stalled items that were already reported recently

# shellcheck disable=SC2034  # LOG, DRY are read by the sourced runner functions
if [ "${BASH_VERSINFO[0]:-0}" -lt 5 ]; then echo "tars-stall needs bash 5 or newer" >&2; exit 1; fi
set -uo pipefail
SDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export TARS_RUNNER_SOURCE_ONLY=1
# shellcheck source=tars-runner.sh disable=SC1091
source "$SDIR/tars-runner.sh"
LOG="$BASE/logs/stall.log"
NSTATE="$BASE/state/stall"
STALL_STATE="$NSTATE/progress.json"

stall_now() { echo "${STALL_NOW:-$(date +%s)}"; }
stall_thresholds() { # JSON of hours per state (config stall.*)
  jq -cn --argjson needed "$(cfgd .stall.needed_hours 2)" --argjson planned "$(cfgd .stall.planned_hours 3)" \
    --argjson building "$(cfgd .stall.building_hours 4)" --argjson verifying "$(cfgd .stall.verifying_hours 2)" \
    --argjson pr "$(cfgd .stall.pr_hours 3)" --argjson owner "$(cfgd .stall.owner_hours 24)" \
    '{needed:$needed, planned:$planned, building:$building, verifying:$verifying, pr:$pr, "needs-owner":$owner, "needs-input":$owner, proposed:$owner, ready:$owner}'
}

stall_log_summary() { # stdout: {"repo#issue": {progress: <last non-waiting event ts>, reason: <last skip/queued/loop/error msg>}}
  local n="${STALL_LOG_LINES:-20000}" f
  { for f in "$BASE/logs/runner.log" "$BASE/logs/planner.log"; do [ -f "$f" ] && tail -n "$n" "$f"; done; true; } \
    | jq -cs '[ .[] | select(type == "object" and ((.repo // "") != "") and ((.issue // "" | tostring) != "")) ]
      | group_by(.repo + "#" + (.issue | tostring))
      | map({ key: (.[0].repo + "#" + (.[0].issue | tostring)),
              value: { progress: ([ .[] | select(.event as $e | ["skip","queued","cycle_done","cycle","start","would_build","would_plan","previewed","heartbeat_remote","overlap","staging_deploy"] | index($e) | not) | .ts ] | max // ""),
                       reason: ([ .[] | select(.event == "skip" or .event == "queued" or .event == "loop" or .lvl == "error") | .msg ] | last // "") } })
      | from_entries' 2>/dev/null || echo '{}'
}

stall_items() { # stdout: one JSON array of open runner items across managed repos
  local r iss prs
  while IFS= read -r r; do
    { [ -z "$r" ] || [ "$r" = null ]; } && continue
    iss=$(gh issue list -R "$r" --state open --limit 200 --json number,title,url,labels,updatedAt 2>/dev/null) || continue
    prs=$(gh pr list -R "$r" --state open --limit 100 --json number,title,url,labels,updatedAt,headRefName,headRefOid,statusCheckRollup 2>/dev/null) || prs='[]'
    jq -cn --arg r "$r" --argjson iss "$iss" --argjson prs "$prs" '
      def lnames: [.labels[].name] | sort;
      ($prs | map(select(.headRefName | test("^tars/[^/]+/[0-9]+-"))) | map(. + {issue: (.headRefName | capture("^tars/[^/]+/(?<n>[0-9]+)-").n | tonumber)})) as $rp
      | ($rp | map(.issue)) as $withpr
      | ($iss | map(select(lnames | any(. == "plan:needed" or . == "plan:proposed" or . == "ready-to-merge" or . == "plan:approved" or . == "building" or . == "verifying" or . == "needs-owner" or . == "plan:needs-input")))
              | map(select(lnames | (index("pipeline:hold") or index("owner:interactive")) | not))
              | map(select((.number as $n | $withpr | index($n)) | not))
              | map({ key: ($r + "#" + (.number | tostring)), repo: $r, kind: "issue", n: .number, issue: .number, title, url,
                      labels: lnames, head: "", ci: "", updatedAt,
                      state: (lnames as $l | if ($l | index("needs-owner")) then "needs-owner" elif ($l | index("plan:needs-input")) then "needs-input"
                              elif ($l | index("verifying")) then "verifying" elif ($l | index("building")) then "building"
                              elif ($l | index("plan:approved")) then "planned" elif ($l | index("ready-to-merge")) then "ready"
                              elif ($l | index("plan:proposed")) then "proposed" else "needed" end) })) as $ii
      | ($rp | map(. as $p | ($iss | map(select(.number == $p.issue)) | first // {labels: []}) as $i
              | { key: ($r + "#" + ($p.issue | tostring)), repo: $r, kind: "pr", n: $p.number, issue: $p.issue, title: $p.title, url: $p.url,
                  labels: ([$p.labels[].name] + [$i.labels[].name] | unique), head: $p.headRefOid,
                  ci: ([$p.statusCheckRollup[]? | (.conclusion // .state // .status // "") | ascii_upcase] | unique | join(",")),
                  updatedAt: $p.updatedAt,
                  state: (([$p.labels[].name] + [$i.labels[].name]) as $l | if ($l | index("needs-owner")) then "needs-owner"
                          elif ($l | index("ready-to-merge")) then "ready" elif ($l | index("verifying")) then "verifying" else "pr" end) })) as $pp
      | $ii + $pp'
  done < <(managed_repos) | jq -cs 'add // []'
}

stall_eval() { # $1 items $2 log summary $3 previous state $4 now $5 thresholds $6 repeat secs -> {state, stalled, due}
  jq -cn --argjson items "$1" --argjson logs "$2" --argjson prev "$3" --argjson now "$4" --argjson thr "$5" --argjson rep "$6" '
    ($items | map(. + { fp: ([(.labels | join(",")), .head, .ci, .updatedAt, ($logs[.key].progress // "")] | join("|")),
                        reason: ($logs[.key].reason // "") })) as $it
    | ($it | map(. as $x | ($prev[$x.key] // {}) as $p
        # first sight: the clock starts at the last real activity (updatedAt / last non-waiting log event), not now
        | ([($x.updatedAt | fromdateiso8601?), (($logs[$x.key].progress // "") | fromdateiso8601?)] | map(select(. != null)) | max) as $seen
        | (if ($p.fp // "") == $x.fp then $p
           elif ($p | length) == 0 then {fp: $x.fp, since: ([$seen // $now, $now] | min), last_ping: 0}
           else {fp: $x.fp, since: $now, last_ping: 0} end) as $s0
        | ($s0 + { snoozed_at: (if ($x.labels | index("stall:snooze")) then ($p.snoozed_at // $now) else null end) }) as $s
        | $x + {s: $s}) ) as $all
    | { state: ($all | map({key: .key, value: .s}) | from_entries),
                stalled: ($all | map(select(.s.snoozed_at == null and ($now - .s.since) >= (($thr[.state] // 3) * 3600)))
                       | map(. + {age_h: ((($now - .s.since) / 3600) | floor)})) }
    | .due = (.stalled | map(select(.s.last_ping == 0 or ($now - .s.last_ping) >= $rep)))
    | .state += {queue: ($prev.queue // {})}'
}

stall_action() { # $1 state -> one-line suggested action
  case "$1" in
    needed) echo "the planner hasn't planned it; check logs/planner.log" ;;
    proposed) echo "read the plan, then add plan:approved or reply with changes" ;;
    planned) echo "it isn't being claimed; see the reason, then clear the blocker" ;;
    building) echo "the build may be hung; check the run dir and logs/jobs.out" ;;
    verifying) echo "re-verify isn't running; the verifying label must be on the PR, not the issue" ;;
    pr) echo "no commits or check changes; look at its CI and merge-gate comment" ;;
    ready) echo "it is ready for you to merge" ;;
    needs-owner) echo "it needs your decision" ;;
    needs-input) echo "the planner has questions for you" ;;
    *) echo "take a look" ;;
  esac
}

stall_queue() { # stdout: one line when runner cycles had runnable candidates, nothing running and no claims for queue_min
  local qm now; qm=$(cfgd .stall.queue_min 60); now=$(stall_now)
  [ -f "$BASE/logs/runner.log" ] || return 0
  tail -n "${STALL_LOG_LINES:-20000}" "$BASE/logs/runner.log" | jq -rs --argjson now "$now" --argjson qm "$qm" '
    ($now - $qm * 60) as $from
    | [ .[] | select(type == "object") | . + {t: (.ts | fromdateiso8601? // 0)} | select(.t >= $from) ] as $w
    | ($w | map(select(.event == "cycle_done") | .msg | capture("candidates=(?<c>[0-9]+).*active_jobs=(?<a>[0-9]+)") | {c: (.c|tonumber), a: (.a|tonumber)})) as $cy
    | ($w | map(select(.event == "claim")) | length) as $claims
    | ([ .[] | select(type == "object" and .event == "cycle_done") | (.ts | fromdateiso8601? // 0) ] | map(select(. < $from)) | length) as $before
    | if ($cy | length) >= 3 and $before > 0 and $claims == 0 and ($cy | all(.c > 0 and .a == 0))
      then "Queue stall: the runner has had \($cy[-1].c) candidate(s) and nothing running or claimed for \($qm)+ min. Check logs/runner.log skip reasons." else empty end' 2>/dev/null
}

stall_main() {
  local all=false now items logs prev out sel lines="" row q ql rep key
  case "${1:-}" in
    --all) all=true ;;
    ""|--once|--dry-run) ;;   # the runner's flags; every run is one read-only pass
    -h|--help) sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'; return 0 ;;
    *) echo "unknown argument: $1" >&2; return 2 ;;
  esac
  if [ -z "$CFG" ]; then echo "no config: set TARS_CONFIG, or copy tars.config.example.yaml to $BASE/tars.config.yaml" >&2; return 2; fi
  mkdir -p "$BASE/logs" "$NSTATE" "$BASE/state/cache"
  DRY=true   # only reads: the gh guard refuses anything else
  now=$(stall_now); rep=$(( $(cfgd .stall.repeat_hours 3) * 3600 ))
  items=$(stall_items); [ -n "$items" ] || items='[]'
  logs=$(stall_log_summary)
  prev=$(cat "$STALL_STATE" 2>/dev/null || echo '{}'); jq -e . <<<"$prev" >/dev/null 2>&1 || prev='{}'
  out=$(stall_eval "$items" "$logs" "$prev" "$now" "$(stall_thresholds)" "$rep") || { echo "could not evaluate items" >&2; return 1; }
  sel=due; [ "$all" = true ] && sel=stalled
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    lines+=$(jq -r --arg act "$(stall_action "$(jq -r .state <<<"$row")")" '"- \(.repo) #\(.issue)\(if .kind == "pr" then " (PR #\(.n))" else "" end): \(.state), no progress for \(.age_h) h\(if .reason != "" then ". Last: \(.reason[0:110])" else "" end)\n  \($act)\n  \(.url)"' <<<"$row")$'\n'
    key=$(jq -r .key <<<"$row"); out=$(jq -c --arg k "$key" --argjson now "$now" '.state[$k].last_ping = $now' <<<"$out")
  done < <(jq -c --arg s "$sel" '.[$s] | sort_by(-.age_h)[]' <<<"$out")
  q=$(stall_queue); ql=$(jq -r '.queue.last_ping // 0' <<<"$prev")
  if [ -n "$q" ] && { [ "$all" = true ] || [ $(( now - ql )) -ge "$rep" ]; }; then
    lines+="- $q"$'\n'; out=$(jq -c --argjson now "$now" '.state.queue = {last_ping:$now}' <<<"$out")
  fi
  jq -c .state <<<"$out" > "$STALL_STATE"
  # tars-board.sh shows these as Stalled (a stalled PR marks its issue too)
  jq -r '.stalled[] | .url, (if .kind == "pr" then "https://github.com/\(.repo)/issues/\(.issue)" else empty end)' <<<"$out" > "$NSTATE/stalled-urls.txt"
  if [ -z "$lines" ]; then echo "nothing newly stalled"; return 0; fi
  printf 'Stalled work:\n%s' "$lines"
  notify_send "Stalled work:"$'\n'"$lines" force
}

if [ "${TARS_STALL_SOURCE_ONLY:-0}" != 1 ]; then stall_main "$@"; fi
