#!/usr/bin/env bash
# Records a coding agent's status and/or context usage on its tmux pane so the
# sidebar can show it.
# Called from agent hooks/plugins:
#   agent-state.sh working|waiting|idle [pct|clear]
#   agent-state.sh context <pct|clear>
#   agent-state.sh clear
# Always exits 0 and prints nothing, so it can never block or alter the agent.

state=${1:-}
ctx_arg=${2-}
[[ -t 0 ]] || cat >/dev/null # drain the hook's JSON payload
[[ -n ${TMUX:-} && -n ${TMUX_PANE:-} ]] || exit 0

SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# The first non-shell ancestor is the agent process itself; the sidebar uses
# its pid to ignore state left behind if the agent dies without a sessionEnd.
agent_pid() {
	local pid=$PPID comm
	while ((pid > 1)); do
		comm=$(ps -o comm= -p "$pid" 2>/dev/null) || return
		[[ $comm =~ ^-?(ba|z|fi|k|tc|c|da)?sh$ ]] || break
		pid=$(ps -o ppid= -p "$pid" 2>/dev/null) || return
		pid=${pid//[^0-9]/}
	done
	echo "$pid"
}

# Rounds a non-negative integer or decimal to an integer percentage in 0..100.
normalize_pct() {
	local raw=$1 int frac
	[[ $raw =~ ^[0-9]+(\.[0-9]+)?$ ]] || return 1
	int=$((10#${raw%%.*}))
	if [[ $raw == *.* ]]; then
		frac=${raw#*.}
		((10#${frac:0:1} >= 5)) && int=$((int + 1))
	fi
	((int > 100)) && int=100
	printf '%d' "$int"
}

# Options are set synchronously so back-to-back hook calls can't be applied
# out of order; only the sidebar redraw runs in the background.
case $state in
working | waiting | idle)
	args=(
		set-option -p -t "$TMUX_PANE" @herdr_agent "$state" \;
		set-option -p -t "$TMUX_PANE" @herdr_agent_pid "$(agent_pid)"
	)
	if [[ $ctx_arg == clear ]]; then
		args+=(\; set-option -pu -t "$TMUX_PANE" @herdr_agent_ctx)
	elif [[ -n $ctx_arg ]] && pct=$(normalize_pct "$ctx_arg"); then
		args+=(\; set-option -p -t "$TMUX_PANE" @herdr_agent_ctx "$pct")
	fi
	tmux "${args[@]}" >/dev/null 2>&1
	;;
context)
	if [[ $ctx_arg == clear ]]; then
		tmux set-option -pu -t "$TMUX_PANE" @herdr_agent_ctx >/dev/null 2>&1
	elif pct=$(normalize_pct "$ctx_arg"); then
		tmux set-option -p -t "$TMUX_PANE" @herdr_agent_ctx "$pct" \; \
			set-option -p -t "$TMUX_PANE" @herdr_agent_pid "$(agent_pid)" >/dev/null 2>&1
	else
		exit 0
	fi
	;;
clear)
	tmux set-option -pu -t "$TMUX_PANE" @herdr_agent \; \
		set-option -pu -t "$TMUX_PANE" @herdr_agent_pid \; \
		set-option -pu -t "$TMUX_PANE" @herdr_agent_ctx >/dev/null 2>&1
	;;
*) exit 0 ;;
esac

"$SCRIPTS_DIR/herdr.sh" refresh </dev/null >/dev/null 2>&1 &

exit 0
