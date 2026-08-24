#!/usr/bin/env bats

load test_helper/common-setup

setup() {
	asc_test_setup
}

teardown() {
	asc_test_teardown
}

@test "refresh.sh sets per-state counts and a joined icon summary" {
	# multi-bubble-up.json.tmpl has one done, one active, one blocked agent.
	# Its multiplexer ids are irrelevant to counting -- stub it unrendered.
	asc_stub_agent_status "$FIXTURES_DIR/multi-bubble-up.json.tmpl"

	run "$SCRIPTS_DIR/refresh.sh"
	[ "$status" -eq 0 ]

	[ "$(asc_tmux show-options -g -v @asc_count_done)" = "1" ]
	[ "$(asc_tmux show-options -g -v @asc_count_active)" = "1" ]
	[ "$(asc_tmux show-options -g -v @asc_count_blocked)" = "1" ]

	# Priority order: blocked > active > done, using the default icons.
	[ "$(asc_tmux show-options -g -v @asc_counts_summary)" = "?1 *1 -1" ]
}

@test "refresh.sh's counts summary honors @asc_icon_* overrides" {
	asc_tmux set-option -g @asc_icon_done "✓"
	asc_stub_agent_status "$FIXTURES_DIR/multi-bubble-up.json.tmpl"

	run "$SCRIPTS_DIR/refresh.sh"
	[ "$status" -eq 0 ]

	[ "$(asc_tmux show-options -g -v @asc_counts_summary)" = "?1 *1 ✓1" ]
}

@test "refresh.sh sets a single count with no other states present" {
	pane_id="$(asc_tmux display-message -p -t main:0.0 '#{pane_id}')"
	window_id="$(asc_tmux display-message -p -t main:0.0 '#{window_id}')"
	session_id="$(asc_tmux display-message -p -t main:0.0 '#{session_id}')"

	fixture="$(asc_render_fixture "$FIXTURES_DIR/single-active.json.tmpl" \
		PANE_ID "$pane_id" WINDOW_ID "$window_id" SESSION_ID "$session_id")"
	asc_stub_agent_status "$fixture"

	run "$SCRIPTS_DIR/refresh.sh"
	[ "$status" -eq 0 ]

	[ "$(asc_tmux show-options -g -v @asc_count_active)" = "1" ]
	[ -z "$(asc_tmux show-options -g -v @asc_count_blocked 2>/dev/null)" ]
	[ -z "$(asc_tmux show-options -g -v @asc_count_done 2>/dev/null)" ]
	[ "$(asc_tmux show-options -g -v @asc_counts_summary)" = "*1" ]
}

@test "refresh.sh unsets counts when no agents are tracked" {
	asc_stub_agent_status "$FIXTURES_DIR/multi-bubble-up.json.tmpl"
	run "$SCRIPTS_DIR/refresh.sh"
	[ "$status" -eq 0 ]
	[ -n "$(asc_tmux show-options -g -v @asc_count_blocked 2>/dev/null)" ]

	asc_stub_agent_status "$FIXTURES_DIR/empty.json"
	run "$SCRIPTS_DIR/refresh.sh"
	[ "$status" -eq 0 ]

	[ -z "$(asc_tmux show-options -g -v @asc_count_done 2>/dev/null)" ]
	[ -z "$(asc_tmux show-options -g -v @asc_count_active 2>/dev/null)" ]
	[ -z "$(asc_tmux show-options -g -v @asc_count_blocked 2>/dev/null)" ]
	[ -z "$(asc_tmux show-options -g -v @asc_counts_summary 2>/dev/null)" ]
}

@test "refresh.sh clears counts when @asc_enabled is turned off" {
	asc_stub_agent_status "$FIXTURES_DIR/multi-bubble-up.json.tmpl"
	run "$SCRIPTS_DIR/refresh.sh"
	[ "$status" -eq 0 ]
	[ -n "$(asc_tmux show-options -g -v @asc_counts_summary 2>/dev/null)" ]

	asc_tmux set-option -g @asc_enabled off
	run "$SCRIPTS_DIR/refresh.sh"
	[ "$status" -eq 0 ]

	[ -z "$(asc_tmux show-options -g -v @asc_count_blocked 2>/dev/null)" ]
	[ -z "$(asc_tmux show-options -g -v @asc_counts_summary 2>/dev/null)" ]
}
