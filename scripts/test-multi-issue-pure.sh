#!/usr/bin/env bash
# Pure multi-issue state, preflight, and issue selection checks (no e2e groups).
set -euo pipefail
export TERN_GLAB_DISABLE_OMP_SWARM_INSTALL=1

REPO_ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
TERN_BIN=${TERN_BIN:-tern}
LAUNCH="$REPO_ROOT/tests/launch_detached.py"

SANDBOX=$(mktemp -d "${TMPDIR:-/tmp}/multi-issue-pure.XXXXXX")
REPORT="$SANDBOX/report"
PLUGIN_SRC="$REPO_ROOT/tests/multi_issue_pure_check"
PLUGIN_ROOT="$SANDBOX/plugin-root"
mkdir -p "$REPORT" "$PLUGIN_ROOT/plugin/lib" \
	"$SANDBOX"/{home,tmp,cfg,logs,xdg-config,xdg-cache,xdg-data,xdg-state,xdg-runtime,demo,shots}

cp "$REPO_ROOT/plugin/lib/issue_marks.luau" "$PLUGIN_ROOT/plugin/lib/issue_marks.luau"
cp "$REPO_ROOT/plugin/lib/state.luau" "$PLUGIN_ROOT/plugin/lib/state.luau"
cp "$REPO_ROOT/plugin/lib/glab_cli_docs.luau" "$PLUGIN_ROOT/plugin/lib/glab_cli_docs.luau"
cp "$REPO_ROOT/plugin/lib/shell_argv.luau" "$PLUGIN_ROOT/plugin/lib/shell_argv.luau"
cp "$REPO_ROOT/plugin/lib/diff.luau" "$PLUGIN_ROOT/plugin/lib/diff.luau"
cp "$REPO_ROOT/plugin/lib/url.luau" "$PLUGIN_ROOT/plugin/lib/url.luau"
cp "$REPO_ROOT/plugin/lib/utf16.luau" "$PLUGIN_ROOT/plugin/lib/utf16.luau"
cp "$REPO_ROOT/plugin/lib/swarm_preflight.luau" "$PLUGIN_ROOT/plugin/lib/swarm_preflight.luau"
cp "$REPO_ROOT/plugin/lib/swarm_state.luau" "$PLUGIN_ROOT/plugin/lib/swarm_state.luau"
cp "$REPO_ROOT/plugin/lib/utf8_text.luau" "$PLUGIN_ROOT/plugin/lib/utf8_text.luau"
cp "$REPO_ROOT/plugin/lib/view_issues.luau" "$PLUGIN_ROOT/plugin/lib/view_issues.luau"
cp "$REPO_ROOT/plugin/lib/view_overlays.luau" "$PLUGIN_ROOT/plugin/lib/view_overlays.luau"
cp "$REPO_ROOT/plugin/lib/view_list.luau" "$PLUGIN_ROOT/plugin/lib/view_list.luau"
cp "$REPO_ROOT/plugin/lib/view_detail.luau" "$PLUGIN_ROOT/plugin/lib/view_detail.luau"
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
	export MULTI_ISSUE_PURE_REPORT="$REPORT"
	unset DISPLAY WAYLAND_DISPLAY
	python3 "$LAUNCH" "$PID" "$TERN_BIN" serve --control "$CTL" --out "$SANDBOX/shots" "$SANDBOX/demo" \
		</dev/null >"$SANDBOX/out" 2>&1
) &

ready=0
for _ in $(seq 1 80); do
	if "$TERN_BIN" ctl --control "$CTL" ready >/dev/null 2>&1; then
		ready=1
		break
	fi
	sleep 0.1
done
if [ "$ready" != "1" ]; then
	echo "test-multi-issue-pure: tern serve not ready" >&2
	tail -n 40 "$SANDBOX/out" 2>/dev/null || true
	exit 1
fi

"$TERN_BIN" ctl --control "$CTL" plugins load "$PLUGIN_ROOT" >/dev/null
timeout 15 "$TERN_BIN" ctl --control "$CTL" plugins run plugin.multi-issue-pure-check.open >/dev/null 2>&1 || true

for _ in $(seq 1 50); do
	[ -f "$REPORT/done.txt" ] && break
	sleep 0.1
done

if [ ! -f "$REPORT/done.txt" ]; then
	echo "test-multi-issue-pure: no done.txt" >&2
	tail -n 80 "$SANDBOX/out" 2>/dev/null || true
	ls -la "$REPORT" >&2 || true
	exit 1
fi
fails=$(tr -d '[:space:]' <"$REPORT/done.txt" || echo '?')
echo "=== multi-issue pure report (fails=$fails) ==="
cat "$REPORT/report.txt" 2>/dev/null || true
[ "$fails" = "0" ]
