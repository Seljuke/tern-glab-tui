#!/usr/bin/env bash
# Drive the production board adapter and host mailbox lifecycle in an isolated
# Tern sandbox. Only auth and transport are faked; the host fixture controls
# time and IPC, and reads mailbox files through the real SDK. No network.
set -euo pipefail
export TERN_GLAB_DISABLE_OMP_SWARM_INSTALL=1

# Prefer the system python3 so the sandbox's `python3 "$LAUNCH"` is fast
# and deterministic (the mise shim can stall on first resolution).
export PATH="/usr/bin:/bin:/usr/local/bin:$PATH"
REPO_ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
TERN_BIN=${TERN_BIN:-tern}
LAUNCH="$REPO_ROOT/tests/launch_detached.py"

SANDBOX=$(mktemp -d "${TMPDIR:-/tmp}/board-io.XXXXXX")
REPORT="$SANDBOX/report"
PLUGIN_SRC="$REPO_ROOT/tests/board_io_check"
PLUGIN_ROOT="$SANDBOX/plugin-root"
mkdir -p "$REPORT" "$PLUGIN_ROOT/plugin/lib" "$PLUGIN_ROOT/omp/swarm" \
	"$SANDBOX"/{home,tmp,cfg,logs,xdg-config,xdg-cache,xdg-data,xdg-state,xdg-runtime,demo,shots}

cp "$REPO_ROOT"/plugin/lib/*.luau "$PLUGIN_ROOT/plugin/lib/"
cp "$PLUGIN_SRC/plugin/lib/fake_gitlab.luau" "$PLUGIN_ROOT/plugin/lib/"
sed '/^return M$/i M.request = require("./fake_gitlab").request' "$REPO_ROOT/plugin/lib/gitlab.luau" >"$PLUGIN_ROOT/plugin/lib/gitlab.luau"
cp "$PLUGIN_SRC/plugin/lib/fake_graphql.luau" "$PLUGIN_ROOT/plugin/lib/"
{
	head -n 1 "$REPO_ROOT/plugin/lib/graphql.luau"
	printf '%s\n' 'local tern = require("./fake_graphql").tern'
	tail -n +2 "$REPO_ROOT/plugin/lib/graphql.luau"
} >"$PLUGIN_ROOT/plugin/lib/graphql.luau"
cp "$PLUGIN_SRC/plugin/lib/fake_state.luau" "$PLUGIN_ROOT/plugin/lib/fake_state.luau"
cp "$PLUGIN_SRC/plugin/lib/fake_auth.luau" "$PLUGIN_ROOT/plugin/lib/auth.luau"
cp "$PLUGIN_SRC/plugin/lib/host_fixture_sdk.luau" "$PLUGIN_ROOT/plugin/lib/host_fixture_sdk.luau"
cp "$REPO_ROOT/omp/swarm/index.ts" "$PLUGIN_ROOT/omp/swarm/"
# Seed the production take-reply seam without running preflight/git/omp.
# The real registration, IPC handlers, and board code run unmodified.
{
	printf '%s\n' 'local tern = require("./lib/host_fixture_sdk").tern'
	cat "$REPO_ROOT/plugin/host.luau"
	cat <<'LUA'
return function(entry, toast)
	running[entry.origin_pane] = { state = {}, cx = if toast then { toast = toast } else nil }
	loading_finish_ok(entry, { ok = true, mode = "work" })
end
LUA
} >"$PLUGIN_ROOT/plugin/host_for_mailbox.luau"
cp "$PLUGIN_SRC/plugin.toml" "$PLUGIN_ROOT/plugin.toml"
cp "$PLUGIN_SRC/plugin/host.luau" "$PLUGIN_ROOT/plugin/host.luau"
cp "$PLUGIN_SRC/plugin/window.luau" "$PLUGIN_ROOT/plugin/window.luau"

CTL="$SANDBOX/ctl.sock"
PID="$SANDBOX/tern.pid"

cleanup() {
	if [ -f "$PID" ]; then
		kill "$(cat "$PID")" 2>/dev/null || true
	fi
}
trap cleanup EXIT

(
	export HOME="$SANDBOX/home" TMPDIR="$SANDBOX/tmp"
	export XDG_CONFIG_HOME="$SANDBOX/xdg-config" XDG_CACHE_HOME="$SANDBOX/xdg-cache"
	export XDG_DATA_HOME="$SANDBOX/xdg-data" XDG_STATE_HOME="$SANDBOX/xdg-state"
	export XDG_RUNTIME_DIR="$SANDBOX/xdg-runtime"
	export TERN_CONFIG_DIR="$SANDBOX/cfg"
	export STENCIL_LOG_DIR="$SANDBOX/logs" STENCIL_LOG=info
	export BOARD_IO_REPORT="$REPORT"
	unset DISPLAY WAYLAND_DISPLAY
	python3 "$LAUNCH" "$PID" "$TERN_BIN" serve --control "$CTL" --out "$SANDBOX/shots" "$SANDBOX/demo" \
		</dev/null >"$SANDBOX/out" 2>&1
) &

ready=0
for _ in $(seq 1 200); do
	if "$TERN_BIN" ctl --control "$CTL" ready >/dev/null 2>&1; then
		ready=1
		break
	fi
	sleep 0.1
done
if [ "$ready" != "1" ]; then
	echo "board-io: tern serve not ready" >&2
	tail -n 40 "$SANDBOX/out" 2>/dev/null || true
	exit 1
fi

"$TERN_BIN" ctl --control "$CTL" plugins load "$PLUGIN_ROOT" >/dev/null
timeout 15 "$TERN_BIN" ctl --control "$CTL" plugins run plugin.board-io-check.open >/dev/null 2>&1 || true

for _ in $(seq 1 100); do
	[ -f "$REPORT/done.txt" ] && break
	sleep 0.1
done

if [ ! -f "$REPORT/done.txt" ]; then
	echo "board-io: no done.txt" >&2
	tail -n 80 "$SANDBOX/out" 2>/dev/null || true
	ls -la "$REPORT" >&2 || true
	exit 1
fi
fails=$(tr -d '[:space:]' <"$REPORT/done.txt" || echo '?')
echo "=== board-io report (fails=$fails) ==="
cat "$REPORT/report.txt" 2>/dev/null || true
[ "$fails" = "0" ]
