#!/usr/bin/env bash
# tmux-herdr: statusLine wrapper for GitHub Copilot CLI and Claude Code.
# Installed by tmux-herdr's install-agent-hooks.sh; reinstalling overwrites it.
#
# Reads the statusLine JSON payload from stdin, reports context_window.used_percentage
# to the tmux sidebar, and forwards the unmodified payload to any pre-existing
# user statusLine command recorded alongside this wrapper.

payload=
[[ -t 0 ]] || payload=$(cat)

AGENT_STATE="@AGENT_STATE@"
ORIG_CMD_FILE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/tmux-herdr-statusline.orig.cmd"

if [[ -n ${TMUX:-} && -n ${TMUX_PANE:-} && -n $payload ]]; then
	# Extract context_window.used_percentage without matching sibling objects
	# (e.g. spend_limit.used_percentage) or nested objects inside context_window.
	ctx=$(awk '
		{ buf = buf " " $0 }
		END {
			if (!match(buf, /"context_window"[ \t\r\n]*:[ \t\r\n]*\{/)) exit
			i = RSTART + RLENGTH - 1
			n = length(buf)
			depth = 0
			in_str = 0
			esc = 0
			top = ""
			for (; i <= n; i++) {
				c = substr(buf, i, 1)
				if (in_str) {
					if (depth == 1) top = top c
					if (esc) { esc = 0 }
					else if (c == "\\") { esc = 1 }
					else if (c == "\"") { in_str = 0 }
					continue
				}
				if (c == "\"") {
					in_str = 1
					if (depth == 1) top = top c
				} else if (c == "{") {
					depth++
				} else if (c == "}") {
					depth--
					if (depth == 0) break
				} else if (depth == 1) {
					top = top c
				}
			}
			if (match(top, /"used_percentage"[ \t\r\n]*:[ \t\r\n]*([0-9]+(\.[0-9]+)?|null)/)) {
				val = substr(top, RSTART, RLENGTH)
				sub(/.*:[ \t\r\n]*/, "", val)
				if (val == "null") printf "clear"
				else printf "%s", val
			}
		}
	' <<<"$payload")
	if [[ -n $ctx ]]; then
		"$AGENT_STATE" context "$ctx" </dev/null
	fi
fi

if [[ -f $ORIG_CMD_FILE ]]; then
	orig_cmd=$(<"$ORIG_CMD_FILE")
	if [[ -n $orig_cmd ]]; then
		printf '%s\n' "$payload" | /bin/sh -c "$orig_cmd"
		exit $?
	fi
fi

exit 0
