#!/usr/bin/env bash
# Background polling loop: calls refresh.sh every @asc_refresh_interval
# seconds. Guards against duplicate daemons (e.g. across a tmux config
# reload) via a pidfile: a stale/duplicate daemon is killed before this one
# starts looping.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
# shellcheck source=./lib.sh
source "$SCRIPT_DIR/lib.sh"

PIDFILE="$(asc_state_dir)/daemon.pid"
LOGFILE="$(asc_state_dir)/daemon.log"
: >"$LOGFILE" 2>/dev/null || true

asc_kill_stale_daemon() {
	[ -f "$PIDFILE" ] || return 0
	local old_pid
	old_pid="$(cat "$PIDFILE" 2>/dev/null || true)"
	if [ -n "$old_pid" ] && kill -0 "$old_pid" 2>/dev/null; then
		kill "$old_pid" 2>/dev/null || true
		# The old daemon may be mid-refresh (or otherwise deferring the
		# signal until its current foreground command completes), so give
		# it a bounded grace period to exit on its own before escalating.
		local waited=0
		while kill -0 "$old_pid" 2>/dev/null && [ "$waited" -lt 30 ]; do
			sleep 0.1
			waited=$((waited + 1))
		done
		kill -9 "$old_pid" 2>/dev/null || true
	fi
	rm -f "$PIDFILE"
}

asc_kill_stale_daemon
echo $$ >"$PIDFILE"

cleanup() {
	rm -f "$PIDFILE"
}
trap cleanup EXIT
trap 'cleanup; exit 0' INT TERM

while true; do
	# Exit when the tmux server this daemon serves is gone; otherwise every
	# tmux call would hit a dead socket and fail silently forever.
	tmux display-message -p '' >/dev/null 2>&1 || exit 0

	interval="$(asc_get_option refresh_interval 5)"
	case "$interval" in
	'' | *[!0-9]*) interval=5 ;;
	esac

	# Bound each tick so a hang inside refresh.sh (a wedged agent-status or
	# tmux subcommand) can't freeze every @asc_* option at its last value
	# forever with no visibility - the loop just moves on to the next tick
	# and logs what happened instead of silently swallowing it.
	timeout_secs=$((interval * 5))
	[ "$timeout_secs" -ge 10 ] || timeout_secs=10
	if command -v timeout >/dev/null 2>&1; then
		timeout "$timeout_secs" "$SCRIPT_DIR/refresh.sh" 2>>"$LOGFILE"
		status=$?
		if [ "$status" -eq 124 ]; then
			printf '%s refresh.sh timed out after %ss\n' "$(date -u +%FT%TZ 2>/dev/null || true)" "$timeout_secs" >>"$LOGFILE"
		elif [ "$status" -ne 0 ]; then
			printf '%s refresh.sh exited %s\n' "$(date -u +%FT%TZ 2>/dev/null || true)" "$status" >>"$LOGFILE"
		fi
	else
		"$SCRIPT_DIR/refresh.sh" 2>>"$LOGFILE"
		status=$?
		[ "$status" -eq 0 ] || printf '%s refresh.sh exited %s\n' "$(date -u +%FT%TZ 2>/dev/null || true)" "$status" >>"$LOGFILE"
	fi

	sleep "$interval"
done
