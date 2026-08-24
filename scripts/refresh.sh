#!/usr/bin/env bash
# One polling tick: query agent-status-collector for live tracked agents,
# compute per-pane/window/session state (bubbling up the highest-priority
# state per window/session), and apply/clear the corresponding @asc_* tmux
# user-options. Safe to run standalone and repeatedly (idempotent).
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
# shellcheck source=./lib.sh
source "$SCRIPT_DIR/lib.sh"

PANE_SNAPSHOT="$(asc_state_dir)/last-panes"
WINDOW_SNAPSHOT="$(asc_state_dir)/last-windows"
SESSION_SNAPSHOT="$(asc_state_dir)/last-sessions"
RATELIMIT_SNAPSHOT="$(asc_state_dir)/last-ratelimit-options"
COUNT_SNAPSHOT="$(asc_state_dir)/last-count-options"

# asc_clear_scope <flag(-p|-w|"")> <id> unsets the three @asc_<scope>_* options at <id>.
asc_clear_scope() {
	local flag="$1" id="$2" prefix="$3"
	if [ -n "$flag" ]; then
		tmux set-option "$flag" -u -t "$id" "@asc_${prefix}_state" 2>/dev/null || true
		tmux set-option "$flag" -u -t "$id" "@asc_${prefix}_icon" 2>/dev/null || true
	else
		tmux set-option -u -t "$id" "@asc_${prefix}_state" 2>/dev/null || true
		tmux set-option -u -t "$id" "@asc_${prefix}_icon" 2>/dev/null || true
	fi
}

asc_clear_all() {
	if [ -f "$PANE_SNAPSHOT" ]; then
		while IFS= read -r id; do
			[ -n "$id" ] || continue
			tmux set-option -p -u -t "$id" @asc_pane_state 2>/dev/null || true
			tmux set-option -p -u -t "$id" @asc_pane_icon 2>/dev/null || true
			tmux set-option -p -u -t "$id" @asc_pane_session_id 2>/dev/null || true
		done <"$PANE_SNAPSHOT"
	fi
	if [ -f "$WINDOW_SNAPSHOT" ]; then
		while IFS= read -r id; do
			[ -n "$id" ] || continue
			asc_clear_scope -w "$id" window
		done <"$WINDOW_SNAPSHOT"
	fi
	if [ -f "$SESSION_SNAPSHOT" ]; then
		while IFS= read -r id; do
			[ -n "$id" ] || continue
			asc_clear_scope "" "$id" session
		done <"$SESSION_SNAPSHOT"
	fi
	if [ -f "$RATELIMIT_SNAPSHOT" ]; then
		while IFS= read -r name; do
			[ -n "$name" ] || continue
			tmux set-option -g -u "$name" 2>/dev/null || true
		done <"$RATELIMIT_SNAPSHOT"
	fi
	if [ -f "$COUNT_SNAPSHOT" ]; then
		while IFS= read -r name; do
			[ -n "$name" ] || continue
			tmux set-option -g -u "$name" 2>/dev/null || true
		done <"$COUNT_SNAPSHOT"
	fi
	rm -f "$PANE_SNAPSHOT" "$WINDOW_SNAPSHOT" "$SESSION_SNAPSHOT" "$RATELIMIT_SNAPSHOT" "$COUNT_SNAPSHOT"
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
if [ -z "$LIST_JSON" ]; then
	LIST_JSON="[]"
fi

# pane_id \t window_id \t session_id \t state \t priority \t asc_session_id
ROWS="$(printf '%s' "$LIST_JSON" | jq -r '
  .[]
  | select(.status.multiplexer.type == "tmux")
  | select((.status.multiplexer.pane_id // "") != "")
  | [.status.multiplexer.pane_id, .status.multiplexer.window_id, .status.multiplexer.session_id, .status.state, .status.session_id]
  | @tsv
' 2>/dev/null || true)"

CUR_PANES_FILE="$(mktemp)"
CUR_WINDOWS_FILE="$(mktemp)"
CUR_SESSIONS_FILE="$(mktemp)"
trap 'rm -f "$CUR_PANES_FILE" "$CUR_WINDOWS_FILE" "$CUR_SESSIONS_FILE"' EXIT

# window_id/session_id -> best (priority, state) seen so far, tracked via
# plain files (one "id\tpriority\tstate" line per id) rather than bash
# associative arrays, so this runs under bash 3.2 (stock macOS) too.
WINDOW_BEST="$(mktemp)"
SESSION_BEST="$(mktemp)"
CUR_RATELIMIT_FILE="$(mktemp)"
RATELIMIT_SUMMARY="$(mktemp)"
CUR_COUNT_FILE="$(mktemp)"
trap 'rm -f "$CUR_PANES_FILE" "$CUR_WINDOWS_FILE" "$CUR_SESSIONS_FILE" "$WINDOW_BEST" "$SESSION_BEST" "$CUR_RATELIMIT_FILE" "$RATELIMIT_SUMMARY" "$CUR_COUNT_FILE"' EXIT

asc_track_best() {
	# asc_track_best <best-file> <id> <priority> <state>
	local best_file="$1" id="$2" prio="$3" state="$4"
	local existing
	existing="$(awk -F'\t' -v id="$id" '$1==id{print $2}' "$best_file" 2>/dev/null | head -n1)"
	if [ -z "$existing" ] || [ "$prio" -gt "$existing" ]; then
		grep -v -F -- "$(printf '%s\t' "$id")" "$best_file" 2>/dev/null >"${best_file}.tmp" || true
		mv "${best_file}.tmp" "$best_file"
		printf '%s\t%s\t%s\n' "$id" "$prio" "$state" >>"$best_file"
	fi
}

if [ -n "$ROWS" ]; then
	while IFS=$'\t' read -r pane_id window_id session_id state asc_session_id; do
		[ -n "$pane_id" ] || continue
		icon="$(asc_icon "$state")"
		tmux set-option -p -t "$pane_id" @asc_pane_state "$state" 2>/dev/null || true
		tmux set-option -p -t "$pane_id" @asc_pane_icon "$icon" 2>/dev/null || true
		tmux set-option -p -t "$pane_id" @asc_pane_session_id "$asc_session_id" 2>/dev/null || true
		printf '%s\n' "$pane_id" >>"$CUR_PANES_FILE"

		if [ -n "$window_id" ]; then
			prio="$(asc_priority "$state")"
			asc_track_best "$WINDOW_BEST" "$window_id" "$prio" "$state"
		fi
		if [ -n "$session_id" ]; then
			prio="$(asc_priority "$state")"
			asc_track_best "$SESSION_BEST" "$session_id" "$prio" "$state"
		fi
	done <<<"$ROWS"
fi

if [ -s "$WINDOW_BEST" ]; then
	while IFS=$'\t' read -r window_id _prio state; do
		[ -n "$window_id" ] || continue
		icon="$(asc_icon "$state")"
		tmux set-option -w -t "$window_id" @asc_window_state "$state" 2>/dev/null || true
		tmux set-option -w -t "$window_id" @asc_window_icon "$icon" 2>/dev/null || true
		printf '%s\n' "$window_id" >>"$CUR_WINDOWS_FILE"
	done <"$WINDOW_BEST"
fi

if [ -s "$SESSION_BEST" ]; then
	while IFS=$'\t' read -r session_id _prio state; do
		[ -n "$session_id" ] || continue
		icon="$(asc_icon "$state")"
		tmux set-option -t "$session_id" @asc_session_state "$state" 2>/dev/null || true
		tmux set-option -t "$session_id" @asc_session_icon "$icon" 2>/dev/null || true
		printf '%s\n' "$session_id" >>"$CUR_SESSIONS_FILE"
	done <"$SESSION_BEST"
fi

# Account-level rate limits (e.g. Claude's 5h/7d usage windows): these apply
# to the whole account, not any one pane/window/session, so they're exposed
# as global options keyed by provider (and window label).
RATELIMIT_JSON="$("$BIN" rate-limits --json 2>/dev/null || true)"
[ -n "$RATELIMIT_JSON" ] || RATELIMIT_JSON="[]"

# provider \t label \t pct \t resets_in \t resets_at
RATELIMIT_ROWS="$(printf '%s' "$RATELIMIT_JSON" | jq -r '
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
  .[] as $rec
  | $rec.provider as $provider
  | $rec.windows[]
  | ((.percent_used + 0.5) | floor) as $pct
  | (if .resets_at then (try (.resets_at | fromdateiso8601) catch null) else null end) as $resets_epoch
  | (if $resets_epoch then ($resets_epoch - now) else null end) as $secs
  | [$provider, .label, ($pct | tostring), fmtdur($secs), (.resets_at // "")]
  | @tsv
' 2>/dev/null || true)"

asc_append_summary_part() {
	# asc_append_summary_part <summary-file> <provider> <part>
	local summary_file="$1" provider="$2" part="$3"
	local existing
	existing="$(awk -F'\t' -v p="$provider" '$1==p{print $2}' "$summary_file" 2>/dev/null | head -n1)"
	grep -v -F -- "$(printf '%s\t' "$provider")" "$summary_file" 2>/dev/null >"${summary_file}.tmp" || true
	mv "${summary_file}.tmp" "$summary_file"
	if [ -n "$existing" ]; then
		printf '%s\t%s | %s\n' "$provider" "$existing" "$part" >>"$summary_file"
	else
		printf '%s\t%s\n' "$provider" "$part" >>"$summary_file"
	fi
}

RATELIMIT_NOW="$(date -u +%FT%TZ 2>/dev/null || true)"

if [ -n "$RATELIMIT_ROWS" ]; then
	while IFS=$'\t' read -r provider label pct resets_in resets_at; do
		[ -n "$provider" ] && [ -n "$label" ] || continue
		provider_key="$(asc_sanitize_key "$provider")"
		label_key="$(asc_sanitize_key "$label")"
		opt_prefix="@asc_ratelimit_${provider_key}_${label_key}"

		tmux set-option -g "${opt_prefix}_pct" "${pct}%" 2>/dev/null || true
		printf '%s\n' "${opt_prefix}_pct" >>"$CUR_RATELIMIT_FILE"

		# Last-write timestamp: lets a stuck/hung refresh loop be diagnosed
		# from tmux directly (`tmux show-options -g | grep updated_at`)
		# instead of only noticing the displayed value looks wrong.
		if [ -n "$RATELIMIT_NOW" ]; then
			tmux set-option -g "${opt_prefix}_updated_at" "$RATELIMIT_NOW" 2>/dev/null || true
			printf '%s\n' "${opt_prefix}_updated_at" >>"$CUR_RATELIMIT_FILE"
		fi

		if [ -n "$resets_in" ]; then
			tmux set-option -g "${opt_prefix}_resets_in" "$resets_in" 2>/dev/null || true
			printf '%s\n' "${opt_prefix}_resets_in" >>"$CUR_RATELIMIT_FILE"
		fi
		if [ -n "$resets_at" ]; then
			tmux set-option -g "${opt_prefix}_resets_at" "$resets_at" 2>/dev/null || true
			printf '%s\n' "${opt_prefix}_resets_at" >>"$CUR_RATELIMIT_FILE"
		fi

		part="$label ${pct}%"
		[ -n "$resets_in" ] && part="$part $resets_in"
		asc_append_summary_part "$RATELIMIT_SUMMARY" "$provider_key" "$part"
	done <<<"$RATELIMIT_ROWS"
fi

if [ -s "$RATELIMIT_SUMMARY" ]; then
	while IFS=$'\t' read -r provider_key summary; do
		[ -n "$provider_key" ] || continue
		tmux set-option -g "@asc_ratelimit_${provider_key}_summary" "$summary" 2>/dev/null || true
		printf '%s\n' "@asc_ratelimit_${provider_key}_summary" >>"$CUR_RATELIMIT_FILE"
	done <"$RATELIMIT_SUMMARY"
fi

# Aggregate counts of tracked agents per state (across all providers/
# multiplexers, not just tmux-tracked ones -- unlike the pane/window/session
# bubbling above, a count of "how many agents are blocked" isn't scoped to
# any one pane), plus a pre-joined "<icon><count> ..." summary in the same
# priority order used for bubbling (blocked > active > done > unknown >
# stopped), so a status bar can show e.g. "?1 *3 -2" without its own logic.
COUNT_ROWS="$(printf '%s' "$LIST_JSON" | jq -r '
  [.[] | .status.state] | group_by(.) | map({state: .[0], count: length})
  | .[] | [.state, (.count|tostring)] | @tsv
' 2>/dev/null || true)"

COUNTS_BY_STATE="$(mktemp)"
trap 'rm -f "$CUR_PANES_FILE" "$CUR_WINDOWS_FILE" "$CUR_SESSIONS_FILE" "$WINDOW_BEST" "$SESSION_BEST" "$CUR_RATELIMIT_FILE" "$RATELIMIT_SUMMARY" "$CUR_COUNT_FILE" "$COUNTS_BY_STATE"' EXIT

if [ -n "$COUNT_ROWS" ]; then
	while IFS=$'\t' read -r state count; do
		[ -n "$state" ] || continue
		tmux set-option -g "@asc_count_${state}" "$count" 2>/dev/null || true
		printf '%s\n' "@asc_count_${state}" >>"$CUR_COUNT_FILE"
		printf '%s\t%s\n' "$state" "$count" >>"$COUNTS_BY_STATE"
	done <<<"$COUNT_ROWS"
fi

COUNTS_SUMMARY_PARTS=""
for state in $ASC_KNOWN_STATES; do
	count="$(awk -F'\t' -v s="$state" '$1==s{print $2}' "$COUNTS_BY_STATE" 2>/dev/null | head -n1)"
	[ -n "$count" ] && [ "$count" -gt 0 ] || continue
	icon="$(asc_icon "$state")"
	if [ -n "$COUNTS_SUMMARY_PARTS" ]; then
		COUNTS_SUMMARY_PARTS="$COUNTS_SUMMARY_PARTS ${icon}${count}"
	else
		COUNTS_SUMMARY_PARTS="${icon}${count}"
	fi
done

if [ -n "$COUNTS_SUMMARY_PARTS" ]; then
	tmux set-option -g @asc_counts_summary "$COUNTS_SUMMARY_PARTS" 2>/dev/null || true
	printf '%s\n' "@asc_counts_summary" >>"$CUR_COUNT_FILE"
fi

# Unset options for anything tracked last tick but absent this tick.
asc_unset_stale() {
	local prev_file="$1" cur_file="$2" flag="$3" prefix="$4"
	[ -f "$prev_file" ] || return 0
	while IFS= read -r id; do
		[ -n "$id" ] || continue
		if ! grep -qxF "$id" "$cur_file" 2>/dev/null; then
			if [ "$prefix" = "pane" ]; then
				tmux set-option -p -u -t "$id" @asc_pane_state 2>/dev/null || true
				tmux set-option -p -u -t "$id" @asc_pane_icon 2>/dev/null || true
				tmux set-option -p -u -t "$id" @asc_pane_session_id 2>/dev/null || true
			else
				asc_clear_scope "$flag" "$id" "$prefix"
			fi
		fi
	done <"$prev_file"
}

asc_unset_stale "$PANE_SNAPSHOT" "$CUR_PANES_FILE" -p pane
asc_unset_stale "$WINDOW_SNAPSHOT" "$CUR_WINDOWS_FILE" -w window
asc_unset_stale "$SESSION_SNAPSHOT" "$CUR_SESSIONS_FILE" "" session

# Rate-limit globals no longer reported (provider/window disappeared, or
# @asc_enabled toggled off and back on) get explicitly unset too.
if [ -f "$RATELIMIT_SNAPSHOT" ]; then
	while IFS= read -r name; do
		[ -n "$name" ] || continue
		if ! grep -qxF "$name" "$CUR_RATELIMIT_FILE" 2>/dev/null; then
			tmux set-option -g -u "$name" 2>/dev/null || true
		fi
	done <"$RATELIMIT_SNAPSHOT"
fi

# Count globals no longer reported (a state has zero agents this tick, or
# @asc_enabled toggled off and back on) get explicitly unset too.
if [ -f "$COUNT_SNAPSHOT" ]; then
	while IFS= read -r name; do
		[ -n "$name" ] || continue
		if ! grep -qxF "$name" "$CUR_COUNT_FILE" 2>/dev/null; then
			tmux set-option -g -u "$name" 2>/dev/null || true
		fi
	done <"$COUNT_SNAPSHOT"
fi

cp "$CUR_PANES_FILE" "$PANE_SNAPSHOT" 2>/dev/null || true
cp "$CUR_WINDOWS_FILE" "$WINDOW_SNAPSHOT" 2>/dev/null || true
cp "$CUR_SESSIONS_FILE" "$SESSION_SNAPSHOT" 2>/dev/null || true
cp "$CUR_RATELIMIT_FILE" "$RATELIMIT_SNAPSHOT" 2>/dev/null || true
cp "$CUR_COUNT_FILE" "$COUNT_SNAPSHOT" 2>/dev/null || true

rm -f "$WINDOW_BEST" "$SESSION_BEST" "$COUNTS_BY_STATE"
