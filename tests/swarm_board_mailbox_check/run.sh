#!/usr/bin/env bash
# Pure mailbox parse/confirm fixtures (swarm_board_mailbox.luau).
# No network, no I/O: drives the real module in a Tern sandbox.
set -euo pipefail
export TERN_GLAB_DISABLE_OMP_SWARM_INSTALL=1

export PATH="/usr/bin:/bin:/usr/local/bin:$PATH"
REPO_ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
TERN_BIN=${TERN_BIN:-tern}
LAUNCH="$REPO_ROOT/tests/launch_detached.py"

SANDBOX=$(mktemp -d "${TMPDIR:-/tmp}/swarm-board-mailbox.XXXXXX")
REPORT="$SANDBOX/report"
PLUGIN_SRC="$REPO_ROOT/tests/swarm_board_mailbox_check"
PLUGIN_ROOT="$SANDBOX/plugin-root"
mkdir -p "$REPORT" "$PLUGIN_ROOT/plugin/lib" \
	"$SANDBOX"/{home,tmp,cfg,logs,xdg-config,xdg-cache,xdg-data,xdg-state,xdg-runtime,demo,shots}

cp "$REPO_ROOT/plugin/lib/swarm_board_mailbox.luau" "$PLUGIN_ROOT/plugin/lib/swarm_board_mailbox.luau"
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
	export SWARM_BOARD_MAILBOX_REPORT="$REPORT"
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
	echo "swarm-board-mailbox: tern serve not ready" >&2
	tail -n 40 "$SANDBOX/out" 2>/dev/null || true
	exit 1
fi

"$TERN_BIN" ctl --control "$CTL" plugins load "$PLUGIN_ROOT" >/dev/null
timeout 15 "$TERN_BIN" ctl --control "$CTL" plugins run plugin.swarm-board-mailbox-check.open >/dev/null 2>&1 || true

for _ in $(seq 1 100); do
	[ -f "$REPORT/done.txt" ] && break
	sleep 0.1
done

if [ ! -f "$REPORT/done.txt" ]; then
	echo "swarm-board-mailbox: no done.txt" >&2
	tail -n 80 "$SANDBOX/out" 2>/dev/null || true
	ls -la "$REPORT" >&2 || true
	exit 1
fi
fails=$(tr -d '[:space:]' <"$REPORT/done.txt" || echo '?')
echo "=== swarm-board-mailbox report (fails=$fails) ==="
cat "$REPORT/report.txt" 2>/dev/null || true
[ "$fails" = "0" ]
