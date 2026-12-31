#!/usr/bin/env bash
# Emit one picker row per running Claude that lives in a tmux pane.
#
# Claude self-reports its status: each session writes its own state to disk. We
# read those files, falling back to `claude agents --json`. So this needs no
# Claude Code hooks, and no `pane_current_command` scan — on macOS a pane reports
# its parent shell there, never the `claude` child running inside it.
#
# Identity is the Claude process, not the tmux session. Joining pid -> tty -> pane
# is what lets several Claudes in one project (same cwd, same session, different
# windows) each get a row of their own.
#
#   Row: rank \t pane_id \t pid \t kind \t icon \t age \t loc \t label \t path
#   rank/pane_id/pid/kind are hidden from the display via fzf's --with-nth.
set -uo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=helpers.sh
. "$DIR/helpers.sh"

# session_recs
# `procStart` lets render() tell a live agent from a stale file; `statusUpdatedAt`
# feeds the age column. The files are an internal Claude Code detail, so a missing
# directory or a file caught mid-write fails this, and the caller asks the CLI.
#
#   Rec: pid \t status \t session-id \t cwd \t seen-at \t proc-start \t label \t active-at
#
# A background session ("claude --bg", or one parked by the daemon) is split in
# two: the interactive front end in the pane, whose own record goes quiet, and a
# `kind: bg` record that does the work. The front end names it by `parkedJobId`,
# so its status, label and transcript come from the bg record and its job file
# (jobs/<id>/state.json: working / blocked / done, plus a one-line detail).
#
# status is busy, idle or waiting. A job that finished its turn `blocked` asked
# you something, so it counts as waiting. active-at is the transcript's mtime,
# filled for busy rows only; render() calls a busy agent with an old one stuck.
session_recs() {
  local base files jobs recs
  base="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
  files=("$base"/sessions/*.json)
  [ -f "${files[0]}" ] || return 1
  jobs="$(jq -cn 'reduce inputs as $j ({};
      . + {(input_filename | split("/") | .[-2]): {state: ($j.state // ""), detail: ($j.detail // "")}})' \
    "$base"/jobs/*/state.json 2>/dev/null)" || jobs='{}'
  [ -n "$jobs" ] || jobs='{}'
  recs="$(jq -rs --argjson jobs "$jobs" '
    (map(select(.kind == "bg" and .jobId != null)) | map({key: .jobId, value: .}) | from_entries) as $bg
    | .[] | select(.kind == "interactive")
    | (if .parkedJobId then $bg[.parkedJobId] else null end) as $b
    | ($b // .) as $w
    | ($jobs[($b.jobId // .jobId // "")] // {}) as $job
    | (if $w.status == "waiting" or ($w.status != "busy" and $job.state == "blocked") then "waiting"
       else $w.status end) as $status
    | (($w.statusUpdatedAt // $w.updatedAt) as $t | if $t then ($t / 1000 | floor) else "" end) as $seen
    | (($job.detail // "") | if . == "" then ($w.name // .name // "") else . end
       | gsub("[\t\n\r]+"; " ") | if length > 60 then .[0:59] + "…" else . end) as $label
    | [.pid, $status, $w.sessionId, .cwd, $seen, .procStart, $label] | @tsv' "${files[@]}" 2>/dev/null)" || return 1
  printf '%s\n' "$recs" | while IFS=$'\t' read -r pid status sid cwd seen start label; do
    active=''
    [ "$status" = busy ] && active="$(claude_transcript_mtime "$sid")"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$pid" "$status" "$sid" "$cwd" "$seen" "$start" "$label" "$active"
  done
}

# cli_recs
# Fallback when the session files can't be read. It has already dropped dead
# agents, so proc-start stays empty. It reports no last-activity time either; the
# transcript's mtime stands in for it.
cli_recs() {
  $(get_tmux_option @claude_command 'claude') agents --json 2>/dev/null |
    jq -r '.[] | select(.kind == "interactive") | [.pid, .status, .sessionId, .cwd] | @tsv' 2>/dev/null |
    while IFS=$'\t' read -r pid status sid cwd; do
      printf '%s\t%s\t%s\t%s\t%s\t\n' "$pid" "$status" "$sid" "$cwd" "$(claude_transcript_mtime "$sid")"
    done
}

# proc_starts <recs>
# Linux only: Claude records field 22 of /proc/<pid>/stat as proc-start there.
# Strip greedily past ") " first — field 2 is the parenthesised command name and
# may itself contain ") " — which leaves field 22 as the 20th of what remains.
proc_starts() {
  printf '%s\n' "$1" | cut -f1 | while IFS= read -r pid; do
    IFS= read -r stat 2>/dev/null <"/proc/$pid/stat" || continue
    # shellcheck disable=SC2086 # deliberate split into positional parameters
    set -- ${stat##*) }
    [ $# -ge 20 ] && printf 'S\t%s\t%s\n' "$pid" "${20}"
  done
}

# render <recs> <verify>
# Tagged streams into one awk: pid->tty+start, tty->pane, and the agents. One `ps`
# serves both joins, which matters on macOS where each call costs over 100ms.
#
# With <verify> set, the recs came from the session files and liveness is on us —
# ctrl-x kills the pid on the row. A crashed Claude leaves its file behind and the
# pid may since have been recycled, so a rec counts only while that pid still has
# the start time the file recorded: `ps lstart` in UTC, or /proc on Linux. A rec
# missing a field, or not one pid verified, means the format moved on: fail, so
# the caller falls back to the CLI.
render() {
  {
    # Rejoining the fields with single spaces undoes the padding of a
    # single-digit day ("Sep  1").
    TZ=UTC LC_ALL=C ps -o pid=,tty=,lstart= -p "$(printf '%s\n' "$1" | cut -f1 | paste -sd, -)" 2>/dev/null |
      awk '{ print "P\t" $1 "\t" $2 "\t" $3 " " $4 " " $5 " " $6 " " $7 }'
    [ -r /proc/self/stat ] && proc_starts "$1"
    tmux list-panes -a -F $'T\t#{pane_tty}\t#{pane_id}\t#{session_name}\t#{session_name}:#{window_index}.#{pane_index}' 2>/dev/null
    printf '%s\n' "$1" | sed $'s/^/A\t/'
  } | awk -F'\t' -v verify="$2" -v now="$(date +%s)" -v home="$HOME" \
    -v stuck="$(get_tmux_option @claude_stuck_minutes '10')" \
    -v prefix="$(get_tmux_option @claude_session_prefix 'claude-')" '
    $1 == "P" { tty_of[$2] = $3; start[$2] = $4; next }
    $1 == "S" { start[$2] = $3; next }
    $1 == "T" { sub(/^\/dev\//, "", $2); pane[$2] = $3; sess[$2] = $4; loc[$2] = $5; next }
    $1 == "A" && $2 != "" {
      if (verify) {
        if ($3 == "" || $4 == "" || $5 == "" || $7 == "") { bad = 1; exit }
        gsub(/ +/, " ", $7)
        if (start[$2] != $7) next             # stale file: dead, or the pid was recycled
      }
      live++

      tty = tty_of[$2]
      if (tty == "" || !(tty in pane)) next   # this Claude is not running inside tmux

      # busy with no transcript write for @claude_stuck_minutes: likely hung
      # on a long command, or stuck in a loop.
      st = $3
      if (st == "busy" && $9 != "" && stuck > 0 && now - $9 >= stuck * 60) st = "stuck"

      if      (st == "waiting") { icon = "\033[33m●\033[0m needs you"; rank = 0 }  # yellow  - asked you something
      else if (st == "stuck")   { icon = "\033[35m●\033[0m stuck?   "; rank = 1 }  # magenta - busy but silent
      else if (st == "idle")    { icon = "\033[32m●\033[0m done     "; rank = 2 }  # green   - done, your turn
      else if (st == "busy")    { icon = "\033[31m●\033[0m working  "; rank = 4 }  # red     - busy, leave it
      else                      { icon = "\033[90m●\033[0m   ?      "; rank = 3 }  # grey    - unrecognised status

      label = $8

      secs = ($6 != "") ? now - $6 : 1e12   # unknown activity sorts last
      mins = int(secs / 60)
      if      ($6 == "")    age = "-"
      else if (mins < 60)   age = mins "m"
      else if (mins < 2880) age = int(mins / 60) "h"
      else                  age = int(mins / 1440) "d"
      kind = (index(sess[tty], prefix) == 1) ? "dedicated" : "loose"

      path = $5
      if (index(path, home) == 1) path = "~" substr(path, length(home) + 1)

      printf "%d\t%s\t%s\t%s\t%s\t%s\t%5s\t%s\t%s\t%s\n",
        secs, rank, pane[tty], $2, kind, icon, age, loc[tty], label, path
    }
    END { exit (bad || !live) }
  ' | sort -t$'\t' $sort_keys | cut -f2-
  # The age column mixes units ("5m", "3h", "2d"), so the sort runs on a leading
  # seconds column, cut off once it has served.
}

# status: rank asc (what needs you floats up), then age asc so whatever just went
# idle sits at the top of its group. recent: age asc alone.
if [ "$(get_tmux_option @claude_sort 'status')" = recent ]; then
  sort_keys='-k1,1n'
else
  sort_keys='-k2,2n -k1,1n'
fi

{ recs="$(session_recs)" && out="$(render "$recs" 1)"; } ||
  { recs="$(cli_recs)" && out="$(render "$recs" '')"; } || exit 0
[ -n "$out" ] && printf '%s\n' "$out"
exit 0
