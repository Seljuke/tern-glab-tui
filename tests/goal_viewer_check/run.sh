#!/usr/bin/env bash
# Run the host message and process lifecycle in a disposable headless Tern VM.
set -euo pipefail
umask 077
root=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
tern=$(command -v "${TERN_BIN:-tern}")
box=$(mktemp -d "${TMPDIR:-/tmp}/goal-viewer-check.XXXXXX")
plugin=$box/plugin-root
ctl=$box/control.sock
isolated=(env -i PATH=/usr/bin:/bin SHELL=/bin/false HOME="$box/home" TMPDIR="$box/tmp"
	XDG_CONFIG_HOME="$box/config" XDG_CACHE_HOME="$box/cache" XDG_DATA_HOME="$box/data"
	XDG_STATE_HOME="$box/state" XDG_RUNTIME_DIR="$box/runtime" STENCIL_LOG_DIR="$box/logs"
	TERN_CONFIG_DIR="$box/cfg" TERN_DAEMON_SOCKET="$box/daemon.sock" VIEWER_REPORT="$box/report"
	TERN_GLAB_DISABLE_OMP_SWARM_INSTALL=1)
cleanup() {
	if [[ -S $ctl ]]; then timeout 2 "${isolated[@]}" "$tern" ctl --control "$ctl" quit >/dev/null 2>&1 || true; fi
	if [[ -s $box/pid ]]; then kill -- "-$(<"$box/pid")" 2>/dev/null || true; fi
	if [[ -n ${launcher:-} ]]; then wait "$launcher" 2>/dev/null || true; fi
	rm -rf -- "$box"
}
trap cleanup EXIT
mkdir -p "$plugin/plugin/lib" "$box"/{home,tmp,config,cache,data,state,runtime,cfg/plugins,logs,demo,shots}
cp "$root/tests/goal_viewer_check/plugin.toml" "$plugin/"
cp "$root/tests/goal_viewer_check/plugin/host.luau" "$plugin/plugin/"
cp "$root"/plugin/lib/*.luau "$plugin/plugin/lib/"
shared=$root/tests/board_io_check/plugin/lib
cp "$shared"/{host_fixture_sdk,fake_state}.luau "$plugin/plugin/lib/"
cp "$shared/fake_auth.luau" "$plugin/plugin/lib/auth.luau"
{
	printf '%s\n' 'local tern = require("./host_fixture_sdk").tern'
	cat "$root/plugin/lib/goal_viewer.luau"
} >"$plugin/plugin/lib/goal_viewer.luau"
{
	printf '%s\n' 'local tern = require("./host_fixture_sdk").tern'
	cat "$root/plugin/lib/goal_dock.luau"
} >"$plugin/plugin/lib/goal_dock.luau"
# Only external project/checkout/preparation I/O is simulated. The host owns
# the real pending launch, take, paced reply, acknowledgment and viewer IPC.
{
	printf '%s\n' 'local tern = require("./lib/host_fixture_sdk").tern'
	cat "$root/plugin/host.luau"
	cat <<'LUA'
gitlab.get_project = function(_, _, cb) cb({ default_branch = "main" }) end
gitlab.resolve_project_identity = function(_, _, _, cb) cb({ default_branch = "main" }) end
agent_prep.prepare = function(_, _, _, _, _, cb) cb({ skills = {} }) end
project_notes.generate = function(_, _, _, cb) cb(nil) end
issue_worktree.ensure = function(entry, root, default, cb)
	cb({
		path = root .. "/issue-1", main_root = root, branch = "issue-1",
		base = if entry.exec_mode == "swarm" then "origin/dev" else "origin/" .. default,
		dev_sha = string.rep("a", 40),
	})
end
return function()
	local state = { host = "gitlab.mock.local", pane = 11, agent_pending = true }
	local id
	local cx = { open = function(_, link) id = string.match(link, "#tern%-glab%-agent=(%x+)$") end }
	running[state.pane] = { state = state, cx = cx }
	launch_agent(state, cx, {
		mode = "work", kind = "issue", iid = 1, host = state.host, project_path = "demo/test", project_id = 501,
	}, tostring(tern.plugin.data), false)
	return state, assert(id)
end
LUA
} >"$plugin/plugin/host_for_viewer.luau"
mkfifo "$box/report" "$box/out"
exec 3<>"$box/report" 4<>"$box/out"
"${isolated[@]}" python3 "$root/tests/launch_detached.py" "$box/pid" "$tern" serve --control "$ctl" \
	--out "$box/shots" "$box/demo" 3>&- 4>&- </dev/null >"$box/out" 2>&1 &
launcher=$!
while IFS= read -r -t 4 line <&4; do
	[[ $line == "tern: serving "* ]] && break
done
timeout 4 "${isolated[@]}" "$tern" ctl --control "$ctl" plugins load "$plugin"
if ! IFS= read -r -t 3 result <&3; then
	echo 'No host fixture result' >&2
	timeout 2 "${isolated[@]}" "$tern" ctl --control "$ctl" plugins list
	exit 1
fi
printf '%s\n' "$result"
[[ $result == 'PASS goal-viewer-host' ]]
