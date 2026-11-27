#!/usr/bin/env bash
# Tests for the agent integrations (OpenCode plugin, pi extension) and the
# hook installer. Needs node and python3; doesn't touch the real agent configs.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
failures=0

pass() { printf 'ok   - %s\n' "$1"; }
fail() {
	printf 'FAIL - %s\n' "$1"
	[[ -n ${2:-} ]] && printf '       %s\n' "$2"
	failures=$((failures + 1))
}

# Stand-in for agent-state.sh that records every reported state/context call.
cat >"$TMP/stub.sh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"${0%/*}/states"
STUB
chmod +x "$TMP/stub.sh"

expect_states() {
	local name=$1 want=$2 got=''
	[[ -f $TMP/states ]] && got=$(tr '\n' ' ' <"$TMP/states" | sed 's/ $//')
	if [[ $got == "$want" ]]; then pass "$name"; else fail "$name" "want: '$want', got: '$got'"; fi
	rm -f "$TMP/states"
}

run_node() { TMUX_PANE=%0 node --input-type=module -e "$1"; }

# --- OpenCode plugin ------------------------------------------------------------
sed "s|@AGENT_STATE@|$TMP/stub.sh|" "$ROOT/integrations/opencode.js" >"$TMP/opencode.mjs"
run_node "
const { TmuxHerdr } = await import('$TMP/opencode.mjs')
const hooks = await TmuxHerdr({})
const ev = (type, properties) => hooks.event({ event: { type, properties } })
await ev('session.status', { sessionID: 'a', status: { type: 'busy' } })
await ev('session.status', { sessionID: 'b', status: { type: 'busy' } })
await ev('permission.asked', { id: 'p1', sessionID: 'b' })
await ev('permission.replied', { sessionID: 'b', requestID: 'p1', reply: 'once' })
await ev('session.idle', { sessionID: 'b' })
await ev('question.asked', { id: 'q1', sessionID: 'a' })
await ev('question.rejected', { sessionID: 'a', requestID: 'q1' })
await ev('message.updated', {})
await ev('session.status', { sessionID: 'a', status: { type: 'idle' } })
"
expect_states "opencode plugin reports state changes" "idle working waiting working waiting working idle clear"

run_node "
const { TmuxHerdr } = await import('$TMP/opencode.mjs')
const hooks = await TmuxHerdr({
  client: {
    config: {
      providers: async () => ({
        data: { providers: [{ id: 'anthropic', models: { sonnet: { limit: { context: 200000 } } } }] },
      }),
    },
  },
})
const ev = (type, properties) => hooks.event({ event: { type, properties } })
await ev('session.created', { info: { id: 'sub1', parentID: 'main' } })
await ev('message.updated', { info: { role: 'assistant', sessionID: 'sub1', providerID: 'anthropic', modelID: 'sonnet', tokens: { input: 190000, output: 0, reasoning: 0, cache: { read: 0, write: 0 } } } })
await ev('message.updated', { info: { role: 'assistant', sessionID: 'main', providerID: 'anthropic', modelID: 'sonnet', tokens: { input: 2000, output: 1000, reasoning: 500, cache: { read: 46500, write: 0 } } } })
await hooks['chat.params']({ sessionID: 'main', model: { providerID: 'openai', modelID: 'custom', limit: { context: 100000 } } })
await ev('message.updated', { info: { role: 'assistant', sessionID: 'main', providerID: 'openai', modelID: 'custom', tokens: { input: 60000, output: 5000, reasoning: 0, cache: { read: 10000, write: 5000 } } } })
"
expect_states "opencode plugin reports context usage and ignores subagents" "idle context 25 context 80 clear"

# --- pi extension -----------------------------------------------------------------
sed "s|@AGENT_STATE@|$TMP/stub.sh|" "$ROOT/integrations/pi.ts" >"$TMP/pi.mjs"
PI_HARNESS="
const { default: ext } = await import('$TMP/pi.mjs')
const handlers = {}
ext({ on: (name, fn) => { handlers[name] = fn } })
const fire = (name, ctx = {}) => handlers[name]({ type: name }, ctx)
"
run_node "$PI_HARNESS
fire('agent_start')
fire('session_start', { mode: 'tui', isIdle: () => true })
fire('agent_start')
fire('ui_prompt_start')
fire('ui_prompt_end')
fire('agent_settled', { isIdle: () => false })
fire('agent_settled', { isIdle: () => true })
fire('session_shutdown')
"
expect_states "pi extension reports state changes" "idle working waiting working idle clear"

run_node "$PI_HARNESS
fire('session_start', { mode: 'tui', isIdle: () => true, getContextUsage: () => ({ percent: 12.4 }) })
fire('turn_end', { getContextUsage: () => ({ percent: 12.2 }) })
fire('turn_end', { getContextUsage: () => ({ percent: 67.6 }) })
fire('session_compact', { getContextUsage: () => ({ percent: null }) })
fire('model_select', { getContextUsage: () => ({ percent: 33.1 }) })
fire('session_shutdown')
"
expect_states "pi extension reports context usage changes" "idle context 12 context 68 context clear context 33 clear"

run_node "$PI_HARNESS
fire('session_start', { mode: 'print' })
fire('agent_start')
fire('session_shutdown')
"
expect_states "pi extension stays quiet outside the TUI" ""

# --- statusLine wrapper ----------------------------------------------------------
mkdir -p "$TMP/sl"
sed "s|@AGENT_STATE@|$TMP/stub.sh|" "$ROOT/integrations/statusline.sh" >"$TMP/sl/tmux-herdr-statusline.sh"
chmod +x "$TMP/sl/tmux-herdr-statusline.sh"

sl_out=$(TMUX=test,0,0 TMUX_PANE=%0 "$TMP/sl/tmux-herdr-statusline.sh" <<'JSON'
{
  "spend_limit": { "used_percentage": 99 },
  "context_window": {
    "context_window_size": 200000,
    "current_usage": { "input_tokens": 1000, "used_percentage": 88 },
    "used_percentage": 41.7
  }
}
JSON
)
if [[ -z $sl_out ]]; then
	expect_states "statusline wrapper extracts context_window.used_percentage only" "context 41.7"
else
	fail "statusline wrapper prints nothing when no original command exists" "got: '$sl_out'"
fi

TMUX=test,0,0 TMUX_PANE=%0 "$TMP/sl/tmux-herdr-statusline.sh" <<<'{"context_window":{"used_percentage":null}}' >/dev/null
expect_states "statusline wrapper clears context on null percentage" "context clear"

printf '%s' 'cat | tr a-z A-Z' >"$TMP/sl/tmux-herdr-statusline.orig.cmd"
sl_chained=$(TMUX=test,0,0 TMUX_PANE=%0 "$TMP/sl/tmux-herdr-statusline.sh" <<<'{"context_window":{"used_percentage":55}}')
if [[ $sl_chained == '{"CONTEXT_WINDOW":{"USED_PERCENTAGE":55}}' ]]; then
	expect_states "statusline wrapper chains existing user statusLine command" "context 55"
else
	fail "statusline wrapper chains existing user statusLine command" "got: '$sl_chained'"
fi
rm -f "$TMP/sl/tmux-herdr-statusline.orig.cmd"

# --- installer ----------------------------------------------------------------------
home="$TMP/home"
mkdir -p "$home/.claude" "$home/.codex" "$home/.hermes" "$home/.copilot" "$TMP/dotfiles"
echo '{"model":"x","statusLine":{"type":"command","command":"echo my-claude-sl","padding":2},"hooks":{"Stop":[{"hooks":[{"type":"command","command":"echo mine"}]}]}}' >"$home/.claude/settings.json"
echo '{"model":"y","statusLine":{"type":"command","command":"echo my-copilot-sl"}}' >"$TMP/dotfiles/copilot-settings.json"
ln -s "$TMP/dotfiles/copilot-settings.json" "$home/.copilot/settings.json"
cat >"$home/.codex/config.toml" <<'TOML'
model = "x"

[hooks]

[[hooks.Stop]]
hooks = [{ type = "command", command = "echo mine" }]
TOML
echo 'model: x' >"$home/.hermes/config.yaml"
installer() { HOME=$home XDG_CONFIG_HOME=$home/.config "$ROOT/scripts/install-agent-hooks.sh" "$@" >/dev/null; }

installer copilot codex claude opencode pi hermes
installer copilot codex claude opencode pi hermes

if python3 - "$home/.claude/settings.json" "$home/.claude/tmux-herdr-statusline.sh" "$home/.claude/tmux-herdr-statusline.orig.cmd" <<'PY'; then
import json, os, sys
d = json.load(open(sys.argv[1]))
wrapper, orig_cmd = sys.argv[2], sys.argv[3]
ours = [h for gs in d["hooks"].values() for g in gs for h in g["hooks"] if "# tmux-herdr" in h["command"]]
assert d["model"] == "x"
assert len(d["hooks"]["Stop"]) == 2, d["hooks"]["Stop"]
assert len(ours) == 10, len(ours)
assert "tmux-herdr-statusline.sh" in d["statusLine"]["command"], d["statusLine"]
assert d["statusLine"]["padding"] == 2, d["statusLine"]
assert os.access(wrapper, os.X_OK)
assert open(orig_cmd).read() == "echo my-claude-sl"
PY
	pass "installer merges claude hooks and wraps statusLine idempotently"
else
	fail "installer merges claude hooks and wraps statusLine idempotently"
fi

if [[ -L $home/.copilot/settings.json ]] && python3 - "$home/.copilot/settings.json" "$home/.copilot/hooks/tmux-herdr-statusline.sh" "$home/.copilot/hooks/tmux-herdr-statusline.orig.cmd" <<'PY'; then
import json, os, sys
d = json.load(open(sys.argv[1]))
wrapper, orig_cmd = sys.argv[2], sys.argv[3]
assert d["model"] == "y"
assert "tmux-herdr-statusline.sh" in d["statusLine"]["command"], d["statusLine"]
assert os.access(wrapper, os.X_OK)
assert open(orig_cmd).read() == "echo my-copilot-sl"
PY
	pass "installer wraps copilot statusLine idempotently and preserves symlinks"
else
	fail "installer wraps copilot statusLine idempotently and preserves symlinks"
fi

if python3 - "$home/.codex/config.toml" "$home/.codex/tmux-herdr-notify.sh" "$ROOT/scripts/agent-state.sh" <<'PY'; then
import os, sys, tomllib
d = tomllib.load(open(sys.argv[1], "rb"))
wrapper, state = sys.argv[2], sys.argv[3]
hook_command = '"${CODEX_HOME:-$HOME/.codex}/tmux-herdr-notify.sh"'
ours = [h for gs in d["hooks"].values() for g in gs for h in g["hooks"] if h["command"].startswith(hook_command)]
mine = [h for g in d["hooks"]["Stop"] for h in g["hooks"] if "echo mine" in h["command"]]
assert d["model"] == "x"
assert len(ours) == 8, len(ours)
assert len(mine) == 1, mine
assert os.access(wrapper, os.X_OK)
assert state in open(wrapper).read()
assert all(wrapper not in h["command"] for h in ours), ours
PY
	pass "installer writes portable Codex hooks idempotently"
else
	fail "installer writes portable Codex hooks idempotently"
fi

if [[ $(grep -c '^hooks:' "$home/.hermes/config.yaml") -eq 1 ]]; then
	pass "installer adds hermes hooks once"
else
	fail "installer adds hermes hooks once"
fi

if python3 -m json.tool "$home/.copilot/hooks/tmux-herdr.json" >/dev/null &&
	grep -qF "$ROOT/scripts/agent-state.sh" "$home/.config/opencode/plugins/tmux-herdr.js" &&
	grep -qF "$ROOT/scripts/agent-state.sh" "$home/.pi/agent/extensions/tmux-herdr.ts"; then
	pass "installer writes copilot, opencode and pi integrations"
else
	fail "installer writes copilot, opencode and pi integrations"
fi

installer --uninstall copilot codex claude opencode pi hermes
if [[ ! -e $home/.copilot/hooks/tmux-herdr.json && ! -e $home/.copilot/hooks/tmux-herdr-statusline.sh &&
	! -e $home/.copilot/hooks/tmux-herdr-statusline.orig.json && ! -e $home/.copilot/hooks/tmux-herdr-statusline.orig.cmd &&
	! -e $home/.claude/tmux-herdr-statusline.sh && ! -e $home/.claude/tmux-herdr-statusline.orig.json &&
	! -e $home/.claude/tmux-herdr-statusline.orig.cmd &&
	! -e $home/.config/opencode/plugins/tmux-herdr.js &&
	! -e $home/.pi/agent/extensions/tmux-herdr.ts && ! -e $home/.codex/tmux-herdr-notify.sh ]] &&
	! grep -q tmux-herdr "$home/.claude/settings.json" "$home/.copilot/settings.json" "$home/.hermes/config.yaml" "$home/.codex/config.toml" &&
	grep -q 'echo mine' "$home/.claude/settings.json" "$home/.codex/config.toml" &&
	python3 - "$home/.claude/settings.json" "$home/.copilot/settings.json" <<'PY'; then
import json, sys
c = json.load(open(sys.argv[1]))
g = json.load(open(sys.argv[2]))
assert c["statusLine"] == {"type": "command", "command": "echo my-claude-sl", "padding": 2}, c
assert g["statusLine"] == {"type": "command", "command": "echo my-copilot-sl"}, g
PY
	pass "uninstall removes only tmux-herdr hooks and restores original statusLine"
else
	fail "uninstall removes only tmux-herdr hooks and restores original statusLine"
fi

# Also verify uninstall removes statusLine completely when none existed before.
home2="$TMP/home2"
mkdir -p "$home2/.claude" "$home2/.copilot"
echo '{"model":"z"}' >"$home2/.claude/settings.json"
echo '{"model":"z"}' >"$home2/.copilot/settings.json"
HOME=$home2 XDG_CONFIG_HOME=$home2/.config "$ROOT/scripts/install-agent-hooks.sh" copilot claude >/dev/null
HOME=$home2 XDG_CONFIG_HOME=$home2/.config "$ROOT/scripts/install-agent-hooks.sh" --uninstall copilot claude >/dev/null
if python3 - "$home2/.claude/settings.json" "$home2/.copilot/settings.json" <<'PY'; then
import json, sys
for p in sys.argv[1:]:
    d = json.load(open(p))
    assert d == {"model": "z"}, (p, d)
PY
	pass "uninstall drops statusLine when none existed before"
else
	fail "uninstall drops statusLine when none existed before"
fi

echo
if ((failures)); then
	echo "$failures test(s) failed"
	exit 1
fi
echo "all tests passed"
