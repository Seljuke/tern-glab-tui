#!/usr/bin/env bash
# Exercise the real checkout module in its own Tern daemon, home and store.
set -euo pipefail
export TERN_GLAB_DISABLE_OMP_SWARM_INSTALL=1
[[ ${1:-} == leases || ${1:-} == disposal || ${1:-} == cleanup ]] || { echo 'usage: run.sh leases|disposal|cleanup' >&2; exit 2; }
suite=$1
ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
TERN_BIN=$(command -v "${TERN_BIN:-tern}")
SANDBOX=$(mktemp -d "${TMPDIR:-/tmp}/managed-checkout.XXXXXX")
export HOME="$SANDBOX/home" TMPDIR="$SANDBOX/tmp" TERN_CONFIG_DIR="$SANDBOX/cfg"
export XDG_CONFIG_HOME="$SANDBOX/config" XDG_CACHE_HOME="$SANDBOX/cache"
export XDG_DATA_HOME="$SANDBOX/data" XDG_STATE_HOME="$SANDBOX/state" XDG_RUNTIME_DIR="$SANDBOX/runtime"
export STENCIL_LOG_DIR="$SANDBOX/logs" MANAGED_CHECKOUT_FIXTURE="$SANDBOX/report"
export PATH="$SANDBOX/bin:/usr/local/bin:/usr/bin:/bin"
export SHELL="$SANDBOX/shell/bash"
export GIT_CONFIG_GLOBAL="$SANDBOX/gitconfig" GIT_CONFIG_NOSYSTEM=1
unset DISPLAY WAYLAND_DISPLAY TERN_PANE TERN_PANE_SOCKET TERN_WINDOW_KEY
unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_INDEX_FILE GIT_NAMESPACE GIT_ALTERNATE_OBJECT_DIRECTORIES
umask 077
PLUGIN="$SANDBOX/plugin-root"
mkdir -p "$HOME" "$TMPDIR" "$TERN_CONFIG_DIR" "$XDG_CONFIG_HOME" "$XDG_CACHE_HOME" \
	"$XDG_DATA_HOME" "$XDG_STATE_HOME" "$XDG_RUNTIME_DIR" "$STENCIL_LOG_DIR" "$MANAGED_CHECKOUT_FIXTURE" \
	"$PLUGIN/plugin/lib" "$SANDBOX"/{bin,shell}
cp "$ROOT/tests/managed_checkout_check/plugin.toml" "$PLUGIN/"
cp "$ROOT/tests/managed_checkout_check/plugin/host.luau" "$PLUGIN/plugin/"
cp "$ROOT/plugin/lib/"*.luau "$PLUGIN/plugin/lib/"
cp "$ROOT/tests/board_io_check/plugin/lib/"{host_fixture_sdk,fake_state}.luau "$PLUGIN/plugin/lib/"
cp "$ROOT/tests/board_io_check/plugin/lib/fake_auth.luau" "$PLUGIN/plugin/lib/auth.luau"
# Exercise the real host's take, spawn and exit callbacks. Seed only the
# UI/handoff inputs; the checkout module and subprocesses stay real.
{
	printf '%s\n' 'local tern = require("./lib/host_fixture_sdk").tern'
	cat "$ROOT/plugin/host.luau"
	cat <<'LUA'
return function(id, unit, kind, pane, prep)
	local origin = running[pane]
	if not origin then
		origin = { state = { pane = pane, host = unit.host, agent_pending = true }, cx = {} }
		running[pane] = origin
	end
	if kind == "issue" then
		loading_entries[id] = { id = id, launch_id = id, pane = pane + 1,
			origin_pane = pane, kind = kind, host = unit.host, project_path = unit.project,
			mode = "draft", iid = 1, steps = {}, busy = true }
	end
	pending_launches[id] = { mode = "draft", kind = kind, host = unit.host, project_path = unit.project,
		iid = 1, cwd = managed_checkout.repo_path(unit), storage = "managed", unit = unit,
		expires_at = tern.now() + 300000, pane = pane }
	gitlab.get_project = function(_, _, done)
		prep()
		done(nil)
	end
end
LUA
} >"$PLUGIN/plugin/host_fixture.luau"
{
	cat <<'LUA'
local route_link
local tern = setmetatable({
	command = function() end,
	route = { link = function(fn) route_link = fn end },
	-- Draft typing is not part of the lease lifecycle. Do not mix its
	-- window-context timers into the fake host's reconciliation clock.
	timer = function() end,
}, { __index = require("./lib/host_fixture_sdk").tern })
LUA
	# Draft does not invoke the Swarm dock; its module registers window-only
	# hooks on the real global SDK, outside this test window's local shim.
	sed 's|^local goal_dock = require("./lib/goal_dock")$|local goal_dock = nil|' "$ROOT/plugin/window.luau"
	printf '\n%s\n' 'return route_link'
} >"$PLUGIN/plugin/window_fixture.luau"
# Use installed plugin state: `tern serve` / `plugins load` creates a
# temporary store that cannot be tested across a real daemon restart.
KV_FILE="$TERN_CONFIG_DIR/plugin-data/managed-checkout-check/kv.json"

# The first acquisition for the barrier unit wins the real mkdir, but
# its process cannot deliver success until competing attempts finish.
cat >"$SANDBOX/bin/mkdir" <<'EOF'
#!/bin/sh
# The claim has finished the comparator and dispatched the actual
# foreground-slot operation. Hold only that final control-side mkdir.
case "${MANAGED_CHECKOUT_PHASE-}:$*" in
	late:*'./prune.'*|orphan:*'./prune.'*)
		if [ "$(pwd -P)" = "$HOME/.tern-glab/control" ]; then
			report=$MANAGED_CHECKOUT_FIXTURE
			if [ "$MANAGED_CHECKOUT_PHASE" = late ]; then
				: >"$report/late-entered"
				until [ -e "$report/late-resume" ]; do sleep 0.02; done
			fi
			/bin/mkdir "$@" || exit 1
			for target do :; done
			printf '%s' "$(pwd -P)/${target#./}" >"$report/$MANAGED_CHECKOUT_PHASE-slot"
			# The parent shell must not receive a confirmed mkdir. Leave
			# the real empty directory in place, without writing a record.
			if [ "$MANAGED_CHECKOUT_PHASE" = orphan ]; then exit 93; fi
			exit 0
		fi ;;
esac
if ! /bin/mkdir "$@"; then
	for arg do
		case "$arg" in "$HOME"/.tern-glab/control/.use.*.lock) ;; *) continue ;; esac
		if [ "$(pwd -P)" = "$(cat "$MANAGED_CHECKOUT_FIXTURE/exit-root" 2>/dev/null)" ]; then
			: >"$MANAGED_CHECKOUT_FIXTURE/exit-blocked"
			while [ ! -e "$MANAGED_CHECKOUT_FIXTURE/exit-continue" ]; do sleep 0.02; done
		fi
	done
	exit 1
fi
for arg do
	case "$arg" in "$HOME"/.tern-glab/control/.use.*.lock) ;; *) continue ;; esac
	if [ "$(pwd -P)" = "$(cat "$MANAGED_CHECKOUT_FIXTURE/barrier-root" 2>/dev/null)" ] &&
	   [ ! -e "$MANAGED_CHECKOUT_FIXTURE/barrier-entered" ]; then
		: >"$MANAGED_CHECKOUT_FIXTURE/barrier-entered"
		while [ ! -e "$MANAGED_CHECKOUT_FIXTURE/barrier-continue" ]; do sleep 0.02; done
	fi
done
EOF
# As in the worktree sandbox, keep the fixture bin in the environment
# Tern imports from its shell, not just in the runner's own PATH.
bind_fixture_shell() {
	cat >"$SHELL" <<EOF
#!/bin/sh
export HOME='$HOME'
export PATH='$PATH'
exec /bin/bash "\$@"
EOF
}
bind_fixture_shell
cat >"$SANDBOX/bin/mv" <<'EOF'
#!/bin/sh
case "${2-}" in
	"$HOME"/.tern-glab/control/.use.*.lock/next)
		if [ "$(pwd -P)" = "$(cat "$MANAGED_CHECKOUT_FIXTURE/refuse-publish" 2>/dev/null)" ]; then exit 1; fi ;;
esac
exec /bin/mv "$@"
EOF
cat >"$SANDBOX/bin/touch" <<'EOF'
#!/bin/sh
if [ "$1" = ./.use.json ] && [ "$(pwd -P)" = "$(cat "$MANAGED_CHECKOUT_FIXTURE/refuse-note" 2>/dev/null)" ]; then
	exit 1
fi
exec /usr/bin/touch "$@"
EOF
chmod +x "$SANDBOX/bin/"{mkdir,mv,touch} "$SHELL"

pid=
stop() {
	if [[ -n $pid ]]; then
		timeout 5 "$TERN_BIN" daemon stop --socket "$TERN_DAEMON_SOCKET" >/dev/null 2>&1 || kill "$pid" 2>/dev/null || true
		wait "$pid" 2>/dev/null || true
		pid=
	fi
}
cleanup() {
	stop
	rm -rf -- "$SANDBOX"
}
trap cleanup EXIT

phase() {
	local phase=$1 clock=$2 out="$SANDBOX/$1.out"
	export MANAGED_CHECKOUT_PHASE="$phase" MANAGED_CHECKOUT_CLOCK="$clock" TERN_DAEMON_SOCKET="$SANDBOX/$1.sock"
	"$TERN_BIN" daemon --socket "$TERN_DAEMON_SOCKET" </dev/null >"$out" 2>&1 &
	pid=$!
	for _ in {1..80}; do
		[[ -S "$TERN_DAEMON_SOCKET" ]] && break
		sleep 0.05
	done
	if [[ ! -S "$TERN_DAEMON_SOCKET" ]]; then
		echo "FAIL managed-checkout $suite: no daemon socket for $phase" >&2
		tail -n 60 "$out" >&2
		return 1
	fi
	if [[ $phase == seed || $phase == disposal || $phase == late ]]; then
		timeout 10 "$TERN_BIN" plugin link "$PLUGIN" || { tail -n 60 "$out" >&2; return 1; }
	fi
	for _ in {1..700}; do
		if [[ -f "$MANAGED_CHECKOUT_FIXTURE/$phase.result" ]]; then
			local result
			result=$(<"$MANAGED_CHECKOUT_FIXTURE/$phase.result")
			echo "$result"
			[[ $result == "OK $phase" ]]
			return
		fi
		sleep 0.05
	done
	echo "FAIL managed-checkout $suite: no result for $phase" >&2
	tail -n 60 "$out" >&2
	return 1
}

if [[ $suite == cleanup ]]; then
	source "$ROOT/tests/managed_checkout_check/cleanup.sh"
	for gate in late admission orphan; do
		phase "$gate" 1800000000
		stop
		export HOME="$SANDBOX/after-$gate"
		mkdir "$HOME"
		: >"$MANAGED_CHECKOUT_FIXTURE/inject"
		bind_fixture_shell
	done
	phase cleanup 1800000000
	[[ -s "$KV_FILE" ]]
	stop
	phase restart 1800000000
	stop
	# A separate private home for a second interruption. Keep the original
	# project's fence and all of its remnants in place through shutdown.
	export HOME="$SANDBOX/late-home"
	mkdir "$HOME"
	: >"$MANAGED_CHECKOUT_FIXTURE/inject"
	bind_fixture_shell
	phase quarantine 1800000000
	echo 'PASS managed-checkout cleanup'
	exit 0
fi

if [[ $suite == disposal ]]; then
	source "$ROOT/tests/managed_checkout_check/disposal.sh"
	phase disposal 1700000000
	echo 'PASS managed-checkout disposal'
	exit 0
fi

phase seed 1700000000
if [[ ! -s "$KV_FILE" ]]; then
	echo 'FAIL managed-checkout leases: seed did not write the registered store' >&2
	exit 1
fi
stop
phase restart 1700259200
echo 'PASS managed-checkout leases'
