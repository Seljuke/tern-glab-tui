#!/usr/bin/env bash
# DEV-first worktree core (issue_worktree.ensure_dev / ensure_verify_only)
# against real git fixtures in a Tern sandbox. No network: remotes are
# local bare repos reached via url.<bare>.insteadOf.
set -euo pipefail
export TERN_GLAB_DISABLE_OMP_SWARM_INSTALL=1

REPO_ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
TERN_BIN=${TERN_BIN:-tern}
LAUNCH="$REPO_ROOT/tests/launch_detached.py"

# mise resolves python3 through the user's global toolchain (slow first
# install, can stall on network). Prefer the system python3 so the
# sandbox's `python3 "$LAUNCH"` is fast and deterministic; the pure
# harness resolves the same way in this environment.
export PATH="/usr/bin:/bin:/usr/local/bin:$PATH"
SANDBOX=$(mktemp -d "${TMPDIR:-/tmp}/issue-worktree-dev.XXXXXX")
REPORT="$SANDBOX/report"
FIXTURES="$SANDBOX/fixtures"
PLUGIN_SRC="$REPO_ROOT/tests/issue_worktree_dev_check"
PLUGIN_ROOT="$SANDBOX/plugin-root"
mkdir -p "$REPORT" "$FIXTURES/hooks" "$PLUGIN_ROOT/plugin/lib" \
	"$SANDBOX"/{home,tmp,cfg,logs,xdg-config,xdg-cache,xdg-data,xdg-state,xdg-runtime,demo,shots}

# In the opt-in fetch fixture, the tracking ref's creation changes
# the checkout before the plugin's fetch callback resumes.
cat >"$FIXTURES/hooks/reference-transaction" <<'EOF'
#!/bin/sh
[ "$1" = committed ] || exit 0
while read -r old new ref; do
	[ "$ref" = refs/remotes/origin/dev ] || continue
	unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR
	wt="${0%/hooks/reference-transaction}/case-d-fetch-switch.worktrees/issue-174"
	git -C "$wt" -c core.hooksPath=/dev/null symbolic-ref HEAD refs/heads/prd || exit 1
done
EOF

# A real worktree add runs this hook only in the opt-in fixture.
cat >"$FIXTURES/hooks/post-checkout" <<'EOF'
#!/bin/sh
case "$(git symbolic-ref HEAD)" in
	refs/heads/issue/175)
		git -c core.hooksPath=/dev/null update-ref HEAD refs/remotes/origin/prd
		;;
	refs/heads/issue/176)
		git config branch.issue/176.remote origin &&
			git config branch.issue/176.merge refs/heads/prd
		;;
esac
EOF
chmod +x "$FIXTURES/hooks/"{reference-transaction,post-checkout}

# Simulate a checkout write error without filling a disk. Only this
# fixture's add is intercepted. As with a failed add -b, leave the new
# local branch available for the next real lookup and attachment attempt.
mkdir -p "$SANDBOX/bin"
export ISSUE_WORKTREE_DEV_GIT="$(command -v git)"
cat >"$SANDBOX/bin/git" <<'EOF'
#!/bin/sh
if [ "$1" = -C ] && [ "$2" = "$ISSUE_WORKTREE_DEV_FIXTURES/case-add-write" ] &&
	[ "$3" = worktree ] && [ "$4" = add ]; then
	if [ "$5" = -b ]; then
		"$ISSUE_WORKTREE_DEV_GIT" -C "$2" branch --no-track "$6" "$8" || exit 1
	fi
	printf 'Preparing worktree\nerror: unable to wr' >&2
	printf 'ite file private/PLANTED_CHECKOUT_SECRET\nfatal: could not reset index\n' >&2
	exit 128
fi
exec "$ISSUE_WORKTREE_DEV_GIT" "$@"
EOF
chmod +x "$SANDBOX/bin/git"
cat >"$SANDBOX/bin/bash" <<EOF
#!/bin/sh
export HOME='$SANDBOX/home'
export PATH='$SANDBOX/bin:/usr/bin:/bin:/usr/local/bin'
exec /bin/bash "\$@"
EOF
chmod +x "$SANDBOX/bin/bash"

cp "$REPO_ROOT/plugin/lib/issue_worktree.luau" "$PLUGIN_ROOT/plugin/lib/issue_worktree.luau"
cp "$REPO_ROOT/plugin/lib/state.luau" "$PLUGIN_ROOT/plugin/lib/state.luau"
cp "$REPO_ROOT/plugin/lib/glab_cli_docs.luau" "$PLUGIN_ROOT/plugin/lib/glab_cli_docs.luau"
cp "$REPO_ROOT/plugin/lib/shell_argv.luau" "$PLUGIN_ROOT/plugin/lib/shell_argv.luau"
cp "$REPO_ROOT/plugin/lib/diff.luau" "$PLUGIN_ROOT/plugin/lib/diff.luau"
cp "$REPO_ROOT/plugin/lib/url.luau" "$PLUGIN_ROOT/plugin/lib/url.luau"
cp "$REPO_ROOT/plugin/lib/utf16.luau" "$PLUGIN_ROOT/plugin/lib/utf16.luau"
cp "$REPO_ROOT/plugin/lib/git_argv.luau" "$PLUGIN_ROOT/plugin/lib/git_argv.luau"
cp "$REPO_ROOT/plugin/lib/issue_marks.luau" "$PLUGIN_ROOT/plugin/lib/issue_marks.luau"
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
	export ISSUE_WORKTREE_DEV_REPORT="$REPORT"
	export ISSUE_WORKTREE_DEV_FIXTURES="$FIXTURES"
	export PATH="$SANDBOX/bin:$PATH"
	export SHELL="$SANDBOX/bin/bash"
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
	echo "test-issue-worktree-dev: tern serve not ready" >&2
	tail -n 40 "$SANDBOX/out" 2>/dev/null || true
	exit 1
fi

"$TERN_BIN" ctl --control "$CTL" plugins load "$PLUGIN_ROOT" >/dev/null
timeout 15 "$TERN_BIN" ctl --control "$CTL" plugins run plugin.issue-worktree-dev-check.open >/dev/null 2>&1 || true

for _ in $(seq 1 300); do
	[ -f "$REPORT/done.txt" ] && break
	sleep 0.1
done

if [ ! -f "$REPORT/done.txt" ]; then
	echo "test-issue-worktree-dev: no done.txt" >&2
	tail -n 80 "$SANDBOX/out" 2>/dev/null || true
	ls -la "$REPORT" >&2 || true
	exit 1
fi
fails=$(tr -d '[:space:]' <"$REPORT/done.txt" || echo '?')
echo "=== issue-worktree-dev report (fails=$fails) ==="
cat "$REPORT/report.txt" 2>/dev/null || true
[ "$fails" = "0" ]
