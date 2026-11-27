#!/usr/bin/env bash
# tmux-herdr: Codex CLI hook wrapper.
# Installed by tmux-herdr's install-agent-hooks.sh; reinstalling overwrites it.
#
# Hooks run either in the codex TUI process or in the shared app-server
# daemon, whose environment belongs to the pane that started it. Resolve the
# pane of the codex session this event came from (matching its cwd) and
# report there instead. When no pane can be identified, only report to the
# hook's own pane while it is running codex, so a stale environment can't
# pollute a shell pane.
# Always exits 0 so it can never block or alter the agent.

state=${1:-}
payload=
[[ -t 0 ]] || payload=$(cat)
cwd=$(printf '%s' "$payload" | sed -n 's/.*"cwd"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
transcript=$(printf '%s' "$payload" | sed -n 's/.*"transcript_path"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')

target=${TMUX_PANE:-}
if [[ -n ${TMUX:-} && -n $target ]]; then
	panes=$(tmux list-panes -a -F '#{pane_id}|#{pane_current_path}|#{pane_current_command}' 2>/dev/null)
	if [[ -n $cwd ]]; then
		candidates=$(awk -F'|' -v d="$cwd" '$2 == d && $3 == "codex" { print $1 }' <<<"$panes")
		if [[ -n $candidates ]]; then
			grep -qx -- "$target" <<<"$candidates" || target=$(head -n1 <<<"$candidates")
		fi
	fi
	# The fallback target (the hook's own pane) is only valid while it is
	# actually running codex; a stale daemon environment must not report to
	# a shell or some other program.
	if [[ $(awk -F'|' -v t="$target" '$1 == t { print $3; exit }' <<<"$panes") != codex ]]; then
		exit 0
	fi
fi

ctx=
if [[ $state != clear && -n $transcript && -r $transcript ]]; then
	line=$(grep '"last_token_usage"' "$transcript" 2>/dev/null | tail -n 1)
	if [[ -n $line ]]; then
		ctx=$(awk '
			{
				s = $0
				win = 0
				if (match(s, /"model_context_window"[ \t]*:[ \t]*[0-9]+/)) {
					t = substr(s, RSTART, RLENGTH)
					sub(/.*:[ \t]*/, "", t)
					win = t + 0
				}
				if (win <= 0) exit
				if (!match(s, /"last_token_usage"[ \t]*:[ \t]*\{[^}]*\}/)) exit
				blk = substr(s, RSTART, RLENGTH)
				used = -1
				if (match(blk, /"total_tokens"[ \t]*:[ \t]*[0-9]+/)) {
					t = substr(blk, RSTART, RLENGTH)
					sub(/.*:[ \t]*/, "", t)
					used = t + 0
				} else if (match(blk, /"input_tokens"[ \t]*:[ \t]*[0-9]+/)) {
					t = substr(blk, RSTART, RLENGTH)
					sub(/.*:[ \t]*/, "", t)
					used = t + 0
				}
				if (used >= 0) {
					pct = int((used * 100 + win / 2) / win)
					if (pct > 100) pct = 100
					printf "%d", pct
				}
			}
		' <<<"$line")
	fi
fi

AGENT_STATE="@AGENT_STATE@"
if [[ -n $ctx ]]; then
	TMUX_PANE=$target exec "$AGENT_STATE" "$state" "$ctx" </dev/null
else
	TMUX_PANE=$target exec "$AGENT_STATE" "$state" </dev/null
fi
