#!/usr/bin/env bash
# One polling tick: query agent-status-collector for live tracked agents,
# compute per-pane/window/session state (bubbling up the highest-priority
# state per window/session), and apply/clear the corresponding @asc_* tmux
# user-options. Safe to run standalone and repeatedly (idempotent).
#
# Cost model: every tmux change is queued (asc_queue) and applied by one
# asc_flush, and all grouping/bubbling happens inside jq, so a tick spawns a
# fixed handful of processes regardless of how many agents are tracked.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
# shellcheck source=./lib.sh
source "$SCRIPT_DIR/lib.sh"

PANE_SNAPSHOT="$(asc_state_dir)/last-panes"
WINDOW_SNAPSHOT="$(asc_state_dir)/last-windows"
SESSION_SNAPSHOT="$(asc_state_dir)/last-sessions"
RATELIMIT_SNAPSHOT="$(asc_state_dir)/last-ratelimit-options"
COUNT_SNAPSHOT="$(asc_state_dir)/last-count-options"

# asc_clear_all unsets everything recorded in the snapshots, then forgets them.
asc_clear_all() {
	local id
	while IFS= read -r id; do
		[ -n "$id" ] && asc_queue_clear_scope pane "$id"
	done < <(asc_read_lines "$PANE_SNAPSHOT")
	while IFS= read -r id; do
		[ -n "$id" ] && asc_queue_clear_scope window "$id"
	done < <(asc_read_lines "$WINDOW_SNAPSHOT")
	while IFS= read -r id; do
		[ -n "$id" ] && asc_queue_clear_scope session "$id"
	done < <(asc_read_lines "$SESSION_SNAPSHOT")
	while IFS= read -r id; do
		[ -n "$id" ] && asc_queue set-option -g -u "$id"
	done < <(asc_read_lines "$RATELIMIT_SNAPSHOT" "$COUNT_SNAPSHOT")
	asc_flush
	rm -f "$PANE_SNAPSHOT" "$WINDOW_SNAPSHOT" "$SESSION_SNAPSHOT" "$RATELIMIT_SNAPSHOT" "$COUNT_SNAPSHOT"
}

# asc_icon_of <state> sets $ICON from the preloaded icon table; states
# outside ASC_KNOWN_STATES get the built-in fallback glyph.
asc_icon_of() {
	local var="ICON_$1"
	if [ -n "${!var+x}" ]; then
		ICON="${!var}"
	else
		ICON="$(asc_default_icon "$1")"
	fi
}

# asc_in_list <id> <newline-list> reports via exit status whether <id> is a line of the list.
asc_in_list() {
	case $'\n'"$2" in
	*$'\n'"$1"$'\n'*) return 0 ;;
	*) return 1 ;;
	esac
}

# asc_load_icons reads every @asc_icon_<state> in one tmux call into
# ICON_<state> variables, falling back to the built-in glyph when unset.
asc_load_icons() {
	local state fmt="" values value
	for state in $ASC_KNOWN_STATES; do
		fmt+="#{@asc_icon_${state}}"$'\t'
	done
	values="$(tmux display-message -p "$fmt" 2>/dev/null || true)"
	for state in $ASC_KNOWN_STATES; do
		value="${values%%$'\t'*}"
		values="${values#*$'\t'}"
		printf -v "ICON_${state}" '%s' "${value:-$(asc_default_icon "$state")}"
	done
}

# asc_queue_clear_scope <pane|window|session> <id> queues unsets for the scope's options.
asc_queue_clear_scope() {
	local scope="$1" id="$2"
	case "$scope" in
	pane)
		asc_queue set-option -p -u -t "$id" @asc_pane_state
		asc_queue set-option -p -u -t "$id" @asc_pane_icon
		asc_queue set-option -p -u -t "$id" @asc_pane_session_id
		;;
	window)
		asc_queue set-option -w -u -t "$id" @asc_window_state
		asc_queue set-option -w -u -t "$id" @asc_window_icon
		;;
	session)
		asc_queue set-option -u -t "$id" @asc_session_state
		asc_queue set-option -u -t "$id" @asc_session_icon
		;;
	esac
}

# asc_queue_stale <scope> <snapshot-file> <current-list> queues unsets for ids
# tracked last tick but absent now.
asc_queue_stale() {
	local scope="$1" prev_file="$2" current="$3" id
	while IFS= read -r id; do
		[ -n "$id" ] || continue
		asc_in_list "$id" "$current" || asc_queue_clear_scope "$scope" "$id"
	done < <(asc_read_lines "$prev_file")
}

# asc_queue_stale_globals <snapshot-file> <current-list> queues global-option
# unsets for names tracked last tick but absent now.
asc_queue_stale_globals() {
	local prev_file="$1" current="$2" name
	while IFS= read -r name; do
		[ -n "$name" ] || continue
		asc_in_list "$name" "$current" || asc_queue set-option -g -u "$name"
	done < <(asc_read_lines "$prev_file")
}

# asc_read_lines <file>... prints the files that exist; silent for missing ones.
asc_read_lines() {
	local f
	for f in "$@"; do
		[ -f "$f" ] && cat "$f"
	done
	return 0
}

if ! command -v tmux >/dev/null 2>&1; then
	exit 0
fi

if ! asc_enabled; then
	asc_clear_all
	exit 0
fi

BIN="$(asc_binary)"
if [ -z "$BIN" ]; then
	exit 0
fi

LIST_JSON="$("$BIN" list --json 2>/dev/null || true)"
[ -n "$LIST_JSON" ] || LIST_JSON="[]"

RATELIMIT_JSON="$("$BIN" rate-limits --json 2>/dev/null || true)"
[ -n "$RATELIMIT_JSON" ] || RATELIMIT_JSON="[]"

asc_load_icons

# One jq pass over the agent list. Output rows, tab separated:
#   P <pane_id> <state> <asc_session_id>   tracked tmux pane
#   W <window_id> <state>                  best state in a window
#   S <session_id> <state>                 best state in a session
#   C <state> <count> <known 1|0>          agents per state, known states first
# "Best" = highest priority, first seen on ties. Priority comes from
# ASC_KNOWN_STATES (earlier = higher), unknown states rank 0.
LIST_ROWS="$(jq -r --arg order "$ASC_KNOWN_STATES" '
  ($order | split(" ")) as $known
  | def prio: . as $s | ($known | index($s)) as $i | if $i == null then 0 else ($known | length) - 1 - $i end;
  def best(idkey): map(select(.[idkey] != "")) | group_by(.[idkey])
    | map(sort_by(-(.state | prio)) | .[0]);
  [.[] | select(.status.multiplexer.type == "tmux")
       | select((.status.multiplexer.pane_id // "") != "")
       | {pane: .status.multiplexer.pane_id,
          window: (.status.multiplexer.window_id // ""),
          session: (.status.multiplexer.session_id // ""),
          state: .status.state,
          asc: .status.session_id}] as $rows
  | ($rows[] | ["P", .pane, .state, .asc]),
    ($rows | best("window")[] | ["W", .window, .state]),
    ($rows | best("session")[] | ["S", .session, .state]),
    ([.[] | .status.state] | group_by(.)
      | map(.[0] as $s | {state: $s, count: length, rank: ($known | index($s))})
      | sort_by(.rank // 99)[]
      | ["C", .state, (.count | tostring), (if .rank == null then "0" else "1" end)])
  | @tsv
' <<<"$LIST_JSON" 2>/dev/null || true)"

CUR_PANES=""
CUR_WINDOWS=""
CUR_SESSIONS=""
CUR_COUNTS=""
COUNTS_SUMMARY=""

while IFS=$'\t' read -r kind a b c; do
	case "$kind" in
	P)
		asc_icon_of "$b"
		asc_queue set-option -p -t "$a" @asc_pane_state "$b"
		asc_queue set-option -p -t "$a" @asc_pane_icon "$ICON"
		asc_queue set-option -p -t "$a" @asc_pane_session_id "$c"
		CUR_PANES+="$a"$'\n'
		;;
	W)
		asc_icon_of "$b"
		asc_queue set-option -w -t "$a" @asc_window_state "$b"
		asc_queue set-option -w -t "$a" @asc_window_icon "$ICON"
		CUR_WINDOWS+="$a"$'\n'
		;;
	S)
		asc_icon_of "$b"
		asc_queue set-option -t "$a" @asc_session_state "$b"
		asc_queue set-option -t "$a" @asc_session_icon "$ICON"
		CUR_SESSIONS+="$a"$'\n'
		;;
	C)
		# Aggregate counts cover all providers/multiplexers, not just tmux-tracked
		# ones. The summary ("?1 *3 -2") lists known states in priority order.
		asc_queue set-option -g "@asc_count_${a}" "$b"
		CUR_COUNTS+="@asc_count_${a}"$'\n'
		if [ "$c" = "1" ] && [ "$b" -gt 0 ]; then
			asc_icon_of "$a"
			COUNTS_SUMMARY+="${COUNTS_SUMMARY:+ }${ICON}${b}"
		fi
		;;
	esac
done <<<"$LIST_ROWS"

if [ -n "$COUNTS_SUMMARY" ]; then
	asc_queue set-option -g @asc_counts_summary "$COUNTS_SUMMARY"
	CUR_COUNTS+="@asc_counts_summary"$'\n'
fi

# Account-level rate limits (e.g. Claude's 5h/7d usage windows) apply to the
# whole account, so they are global options keyed by provider and window label.
# Rows: O <name> <value> (an option), M <provider_key> <summary> (joined text).
RATELIMIT_NOW="$(date -u +%FT%TZ 2>/dev/null || true)"
RATELIMIT_ROWS="$(jq -r --arg now "$RATELIMIT_NOW" '
  def fmtdur(secs):
    if secs == null then ""
    elif secs <= 0 then "0m"
    else
      (secs / 86400 | floor) as $d
      | ((secs % 86400) / 3600 | floor) as $h
      | ((secs % 3600) / 60 | floor) as $m
      | if $d > 0 then "\($d)d\($h)h\($m)m"
        elif $h > 0 then "\($h)h\($m)m"
        else "\($m)m"
        end
    end;
  def key: gsub("[^A-Za-z0-9_]"; "_");
  [.[] as $rec
   | $rec.windows[]
   | ((.percent_used + 0.5) | floor) as $pct
   | (if .resets_at then (try (.resets_at | fromdateiso8601) catch null) else null end) as $epoch
   | (if $epoch then ($epoch - now) else null end) as $secs
   | {provider: ($rec.provider | key), label: .label, label_key: (.label | key),
      pct: ($pct | tostring), resets_in: fmtdur($secs), resets_at: (.resets_at // "")}] as $w
  | ($w[] | "@asc_ratelimit_\(.provider)_\(.label_key)" as $p
      | ["O", "\($p)_pct", "\(.pct)%"],
        (if $now != "" then ["O", "\($p)_updated_at", $now] else empty end),
        (if .resets_in != "" then ["O", "\($p)_resets_in", .resets_in] else empty end),
        (if .resets_at != "" then ["O", "\($p)_resets_at", .resets_at] else empty end)),
    ($w | group_by(.provider)[]
      | ["M", .[0].provider,
         (map("\(.label) \(.pct)%" + (if .resets_in != "" then " \(.resets_in)" else "" end)) | join(" | "))])
  | @tsv
' <<<"$RATELIMIT_JSON" 2>/dev/null || true)"

CUR_RATELIMITS=""
while IFS=$'\t' read -r kind a b; do
	case "$kind" in
	O)
		asc_queue set-option -g "$a" "$b"
		CUR_RATELIMITS+="$a"$'\n'
		;;
	M)
		asc_queue set-option -g "@asc_ratelimit_${a}_summary" "$b"
		CUR_RATELIMITS+="@asc_ratelimit_${a}_summary"$'\n'
		;;
	esac
done <<<"$RATELIMIT_ROWS"

# Unset options for anything tracked last tick but absent this tick.
asc_queue_stale pane "$PANE_SNAPSHOT" "$CUR_PANES"
asc_queue_stale window "$WINDOW_SNAPSHOT" "$CUR_WINDOWS"
asc_queue_stale session "$SESSION_SNAPSHOT" "$CUR_SESSIONS"
asc_queue_stale_globals "$RATELIMIT_SNAPSHOT" "$CUR_RATELIMITS"
asc_queue_stale_globals "$COUNT_SNAPSHOT" "$CUR_COUNTS"

asc_flush

printf '%s' "$CUR_PANES" >"$PANE_SNAPSHOT"
printf '%s' "$CUR_WINDOWS" >"$WINDOW_SNAPSHOT"
printf '%s' "$CUR_SESSIONS" >"$SESSION_SNAPSHOT"
printf '%s' "$CUR_RATELIMITS" >"$RATELIMIT_SNAPSHOT"
printf '%s' "$CUR_COUNTS" >"$COUNT_SNAPSHOT"
