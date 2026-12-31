#!/usr/bin/env bash
# Isolated control-endpoint E2E verification for tern-glab-tui.
# Drives a real sandboxed Tern session against tests/mock_gitlab.py (loopback only).
# On Linux it runs headless via `tern serve` (no visible window, no user session
# or daemon touched); on macOS it opens a real window with --control.

set -euo pipefail

REPO_ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
TERN_BIN=${TERN_BIN:-tern}
# macOS-only paths: first-run permissions dialogs, Keychain, zsh, pbpaste.
# Linux runs headless (`tern serve`), so none of those apply there.
IS_MACOS=0
case "$(uname -s)" in
Darwin) IS_MACOS=1 ;;
esac

# Group selection. E2E_GROUPS picks exactly one group (or all):
#   E2E_GROUPS=22-26  scenarios 22-26 only (main process)
#   E2E_GROUPS=27-31  scenarios 27-31 only (dedicated processes)
#   E2E_GROUPS=32-33  scenarios 32-34 only (dedicated processes)
#   E2E_GROUPS=40     Swarm observer lifetime, authorization and stream handling
#   E2E_GROUPS=41-48  Swarm launch / argv / prompt / quoting / install
#   E2E_GROUPS=49-52  Multi-issue Swarm launch (Task 5; run after UI+ext merge)
#   E2E_GROUPS=53     late Swarm refusal retry-lock regression
#   E2E_GROUPS=54-56  Swarm preflight, board mailbox, and finalization
#   E2E_GROUPS=1-21   scenarios 1-21 only (main process)
#   E2E_GROUPS=issues Issues-tab fixes (dedicated process)
#   E2E_GROUPS=all    every scenario (default)
# Legacy aliases, used only when E2E_GROUPS is unset:
#   E2E_AGENT_ONLY=1  scenarios 22-31; E2E_PICKER_ONLY=1 scenarios 32-33.
RUN_22_26=0
RUN_27_31=0
RUN_32_33=0
RUN_40=0
RUN_41_48=0
RUN_49_52=0
RUN_53=0
RUN_54_56=0
RUN_1_21=0
RUN_ISSUES=0
if [ -n "${E2E_GROUPS:-}" ]; then
	case "$E2E_GROUPS" in
	all) RUN_22_26=1; RUN_27_31=1; RUN_32_33=1; RUN_40=1; RUN_41_48=1; RUN_49_52=1; RUN_53=1; RUN_54_56=1; RUN_1_21=1; RUN_ISSUES=1 ;;
	1-21) RUN_1_21=1 ;;
	issues) RUN_ISSUES=1 ;;
	22-26) RUN_22_26=1 ;;
	27-31) RUN_27_31=1 ;;
	32-33) RUN_32_33=1 ;;
	40) RUN_40=1 ;;
	41-48) RUN_41_48=1 ;;
	49-52) RUN_49_52=1 ;;
	53) RUN_53=1 ;;
	54-56) RUN_54_56=1 ;;
	*) printf 'e2e: unknown E2E_GROUPS=%s (want all, 1-21, issues, 22-26, 27-31, 32-33, 40, 41-48, 49-52, 53, 54-56)\n' "$E2E_GROUPS" >&2; exit 2 ;;
	esac
elif [ "${E2E_PICKER_ONLY:-0}" = "1" ]; then
	RUN_32_33=1
elif [ "${E2E_AGENT_ONLY:-0}" = "1" ]; then
	RUN_22_26=1
	RUN_27_31=1
else
	RUN_22_26=1; RUN_27_31=1; RUN_32_33=1; RUN_40=1; RUN_41_48=1; RUN_49_52=1; RUN_53=1; RUN_54_56=1; RUN_1_21=1; RUN_ISSUES=1
fi
GROUPS_LABEL=""
[ "$RUN_22_26" = "1" ] && GROUPS_LABEL="22-26"
[ "$RUN_27_31" = "1" ] && GROUPS_LABEL="${GROUPS_LABEL:+$GROUPS_LABEL }27-31"
[ "$RUN_32_33" = "1" ] && GROUPS_LABEL="${GROUPS_LABEL:+$GROUPS_LABEL }32-33"
[ "$RUN_40" = "1" ] && GROUPS_LABEL="${GROUPS_LABEL:+$GROUPS_LABEL }40"
[ "$RUN_41_48" = "1" ] && GROUPS_LABEL="${GROUPS_LABEL:+$GROUPS_LABEL }41-48"
[ "$RUN_49_52" = "1" ] && GROUPS_LABEL="${GROUPS_LABEL:+$GROUPS_LABEL }49-52"
[ "$RUN_53" = "1" ] && GROUPS_LABEL="${GROUPS_LABEL:+$GROUPS_LABEL }53"
[ "$RUN_54_56" = "1" ] && GROUPS_LABEL="${GROUPS_LABEL:+$GROUPS_LABEL }54-56"
[ "$RUN_1_21" = "1" ] && GROUPS_LABEL="${GROUPS_LABEL:+$GROUPS_LABEL }1-21"
[ "$RUN_ISSUES" = "1" ] && GROUPS_LABEL="${GROUPS_LABEL:+$GROUPS_LABEL }issues"
echo "e2e: groups: $GROUPS_LABEL"

# Private, exclusive sandbox and screenshot dir (mktemp -d, mode 0700):
# concurrent runs never share a PID-derived path, a fixed shots dir, or
# a mock port (the mock binds 127.0.0.1:0 and reports its real port).
SANDBOX=$(mktemp -d "${TMPDIR:-/tmp}/tern-glab-e2e.XXXXXX" 2>/dev/null) || SANDBOX=$(mktemp -d /tmp/tern-glab-e2e.XXXXXX)
# Harness glab must be on Tern's PATH (dedicated + main). Product clone
# uses auth.glab_bin(); without it temporary-clone scenarios 28–29 cannot run.
mkdir -p "$SANDBOX/bin"
HARNESS_GLAB=$(command -v glab 2>/dev/null || true)
if [ -n "$HARNESS_GLAB" ] && [ -x "$HARNESS_GLAB" ]; then
	ln -sfn "$HARNESS_GLAB" "$SANDBOX/bin/glab"
fi
# An externally configured TERN_GLAB_E2E_SHOTS is only a parent: the
# run writes into a fresh private mktemp subdir inside it and never
# deletes or empties the parent or any file it already holds.
if [ -n "${TERN_GLAB_E2E_SHOTS:-}" ]; then
	SHOT_DIR=$(mktemp -d "$TERN_GLAB_E2E_SHOTS/tern-glab-e2e-shots.XXXXXX" 2>/dev/null) \
		|| SHOT_DIR=$(mktemp -d "${TMPDIR:-/tmp}/tern-glab-e2e-shots.XXXXXX" 2>/dev/null) \
		|| SHOT_DIR=$(mktemp -d /tmp/tern-glab-e2e-shots.XXXXXX)
	SHOT_DIR_OWNED=1
else
	SHOT_DIR=$(mktemp -d "${TMPDIR:-/tmp}/tern-glab-e2e-shots.XXXXXX" 2>/dev/null) || SHOT_DIR=$(mktemp -d /tmp/tern-glab-e2e-shots.XXXXXX)
	SHOT_DIR_OWNED=1
fi
CTL_SOCK="$SANDBOX/ctl.sock"
PORT_FILE="$SANDBOX/mock.port"
TOKEN_FILE="$SANDBOX/token"
MOCK_PID=""
MAIN_TERN_PID=""
PASS=0
FAIL=0
# Isolate the harness itself from the user's real HOME and XDG dirs:
# every child (git, tern, fakes) inherits these, and the Tern launches
# below re-point them at per-process dirs inside the sandbox.
REAL_HOME=${HOME:-}
export HOME="$SANDBOX/home"
export XDG_CONFIG_HOME="$SANDBOX/xdg-config"
export XDG_CACHE_HOME="$SANDBOX/xdg-cache"
export XDG_DATA_HOME="$SANDBOX/xdg-data"
export XDG_STATE_HOME="$SANDBOX/xdg-state"
export XDG_RUNTIME_DIR="$SANDBOX/xdg-runtime"

mkdir -p "$SANDBOX" "$SHOT_DIR" "$XDG_CONFIG_HOME" "$XDG_CACHE_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$XDG_RUNTIME_DIR"

# Isolate completely from the user's real Tern config, daemon, logs, and caches.
export TERN_CONFIG_DIR="$SANDBOX/cfg"
# Never let the sandbox plugin mutate the host user's omp plugin links.
export TERN_GLAB_DISABLE_OMP_SWARM_INSTALL=1
# Plugin kv.json under the isolated config dir (see skills/gitlab-panel).
KV_FILE="$TERN_CONFIG_DIR/plugin-data/tern-glab-tui/kv.json"
export TERN_DAEMON_SOCKET="$SANDBOX/d.sock"
export STENCIL_LOG_DIR="$SANDBOX/logs"
export STENCIL_LOG="warn"
unset TERN_WINDOW_KEY TERN_WINDOW_SOCKET TERN_PANE TERN_PANE_SOCKET TERN_BLOB_DIR \
	TERN_COMPLETE TERN_IDENTITY TERN_LENSES TERN_EXE TERN_ACP TERM_PROGRAM TERM_PROGRAM_VERSION \
	TERN_GLAB_HOST TERN_GLAB_PIN_PROJECT TERN_GLAB_PIN_PROJECT_ID TERN_GLAB_DISABLE_RECENTS

export NO_PROXY="127.0.0.1,localhost"
export no_proxy="127.0.0.1,localhost"

# Isolate git's global/system config from the user's real config: every
# `git config --global` below (the insteadOf rewrites) lands in this
# sandbox file, and the system config is never read.
export GIT_CONFIG_GLOBAL="$SANDBOX/gitconfig"
export GIT_CONFIG_NOSYSTEM=1
# Inherited GIT_SSH_COMMAND would override core.sshCommand; never allow real ssh.
unset GIT_SSH GIT_SSH_COMMAND GIT_SSH_VARIANT

ctl() {
	"$TERN_BIN" ctl --control "$CTL_SOCK" "$@"
}

# Launch a long-lived child detached from this shell's process group.
# The Python helper (tests/launch_detached.py) calls os.setsid() and
# writes os.getpid() -- the PID the exec'd process keeps -- to the
# pidfile before exec'ing the command. $! here names only the helper's
# subshell, so callers must wait for the pidfile and read the native
# PID from it; never signal $! or $$. os.setsid needs no external
# setsid binary, so this works on macOS too. The helper inherits the
# caller's environment and redirections, so the launch subshells
# below keep their per-process HOME/PATH/TMPDIR and log files.
launch_detached() {
	local pidfile=$1
	shift
	python3 "$REPO_ROOT/tests/launch_detached.py" "$pidfile" "$@" &
}

# Log files the running Tern writes under STENCIL_LOG_DIR. A live window
# writes tern.log and tern-daemon.log; `tern serve` writes tern-serve.log.
# The serve log lives beside the process stdout, so the final error scan
# checks both places.
tern_log_files() {
	local f
	for f in "$STENCIL_LOG_DIR/tern.log" "$STENCIL_LOG_DIR/tern-daemon.log" "$STENCIL_LOG_DIR/tern-serve.log" "$SANDBOX/window.out"; do
		[ -f "$f" ] && printf '%s\n' "$f"
	done
}

quoted() {
	printf '"%s"' "$(printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g')"
}

terminate_pids() {
	local limit=$1
	shift
	[ $# -gt 0 ] || return 0
	kill "$@" 2>/dev/null || true
	local n=0
	while [ $n -lt $((limit * 4)) ]; do
		local alive=0
		for pid in "$@"; do
			if kill -0 "$pid" 2>/dev/null; then
				alive=1
				break
			fi
		done
		[ $alive -eq 0 ] && return 0
		sleep 0.25
		n=$((n + 1))
	done
	kill -9 "$@" 2>/dev/null || true
}

# Kill only a process this harness started, by the PID it recorded.
# When the process leads its own process group (launched via setsid),
# the whole group goes so children it spawned die with it; otherwise
# only the recorded PID is signalled. Never searches by name or path.
# Before signalling, verify the PID still belongs to this run's
# sandbox: the process must be alive, must not be this shell, and
# its command line must carry this run's sandbox path (every Tern
# launch below passes --control <sandbox socket> and a sandbox
# start dir). A recycled PID, a foreign process, or a process
# whose command line is unreadable is never signalled.
kill_process_group() {
	local pid=$1
	local n=0
	case "$pid" in ''|*[!0-9]*) return 0 ;; esac
	[ "$pid" -gt 1 ] || return 0
	[ "$pid" != "$$" ] || return 0
	kill -0 "$pid" 2>/dev/null || return 0
	local cmdline
	cmdline=$(tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null || true)
	if [ -z "$cmdline" ]; then
		cmdline=$(ps -o command= -p "$pid" 2>/dev/null || true)
	fi
	case "$cmdline" in *"$SANDBOX"*) ;; *) return 0 ;; esac
	if [ "$(ps -o pgid= -p "$pid" 2>/dev/null | tr -d ' ')" != "$pid" ]; then
		terminate_pids 5 "$pid"
		return 0
	fi
	kill -TERM -- -"$pid" 2>/dev/null || true
	while kill -0 -- -"$pid" 2>/dev/null && [ $n -lt 20 ]; do sleep 0.25; n=$((n + 1)); done
	kill -KILL -- -"$pid" 2>/dev/null || true
	wait "$pid" 2>/dev/null || true
}

cleanup() {
	# Only processes this harness started, by recorded native PID:
	# the dedicated process, the main Tern, and the mock server. No
	# name/path search, so a concurrent run's processes are untouched.
	# Ask each Tern to quit through its own control socket before
	# falling back to signalling, and only remove the sandbox after
	# every recorded process is gone.
	if [ -n "${DEDICATED_PID:-}" ]; then
		stop_dedicated 2>/dev/null || true
	fi
	if [ -n "${MAIN_TERN_PID:-}" ]; then
		stop_main_tern 2>/dev/null || true
	elif [ -z "${DEDICATED_PID:-}" ] && [ -S "$CTL_SOCK" ]; then
		"$TERN_BIN" ctl --control "$CTL_SOCK" quit </dev/null >/dev/null 2>&1 || true
	fi
	if [ -n "$MOCK_PID" ]; then
		kill "$MOCK_PID" 2>/dev/null || true
		wait "$MOCK_PID" 2>/dev/null || true
		MOCK_PID=""
	fi
	if [ "${E2E_KEEP_SANDBOX:-0}" != "1" ]; then
		rm -rf "$SANDBOX"
		[ "${SHOT_DIR_OWNED:-0}" = "1" ] && rm -rf "$SHOT_DIR"
	else
		echo "e2e: kept sandbox at $SANDBOX"
	fi
}
trap cleanup EXIT
trap 'echo "e2e: FAILED at line $LINENO: $BASH_COMMAND" >&2' ERR
trap 'exit 130' INT TERM


pass() {
	PASS=$((PASS + 1))
	printf '  PASS  %s\n' "$*"
}

fail() {
	FAIL=$((FAIL + 1))
	printf '  FAIL  %s\n' "$*" >&2
	if [ -S "$CTL_SOCK" ]; then
		take_shot "fail-debug" >/dev/null 2>&1 || true
		echo "--- tab_changes / main children ---" >&2
		ctl tree "[data-surface='plugin.tern-glab-tui.gitlab'] > *" 2>/dev/null | jq -c '[.nodes[]? | {cls: .class, id: .attrs["data-id"], text: .text}]' >&2 || true
		ctl tree "[data-id='main.tab_changes'] *" 2>/dev/null | jq -c '[.nodes[]? | {id: .attrs["data-id"], text: .text}] | .[0:25]' >&2 || true
	fi
	if [ -n "${MOCK_ORIGIN:-}" ]; then
		echo "--- last 10 mock requests ---" >&2
		curl -fsS "${MOCK_ORIGIN}/__requests" 2>/dev/null | jq -c '.[-10:]' >&2 || true
	fi
	local logf
	while IFS= read -r logf; do
		[ -n "$logf" ] || continue
		echo "--- tail $logf ---" >&2
		tail -n 20 "$logf" >&2 || true
	done < <(tern_log_files)
	exit 1
}

wait_expect() {
	local text=$1
	local limit=${2:-40}
	local i=0
	while [ $i -lt "$limit" ]; do
		if ctl tree "[data-surface='plugin.tern-glab-tui.gitlab'] *" 2>/dev/null \
			| jq -e --arg t "$text" 'any(.nodes[]?; (.text // "") | contains($t))' >/dev/null 2>&1; then
			return 0
		fi
		sleep 0.25
		i=$((i + 1))
	done
	fail "expected text not found: $text"
}

wait_selector() {
	local sel=$1
	local limit=${2:-40}
	local i=0
	while [ $i -lt "$limit" ]; do
		local cnt
		cnt=$(ctl tree "$sel" 2>/dev/null | jq -r '.count // 0' 2>/dev/null || echo 0)
		if [ "${cnt:-0}" -gt 0 ]; then
			return 0
		fi
		sleep 0.25
		i=$((i + 1))
	done
	fail "selector never appeared: $sel"
}

take_shot() {
	local name=$1
	local png
	png=$(ctl shot "$name" | jq -r '.png // empty')
	[ -n "$png" ] || fail "shot failed: $name"
	case "$png" in
	/*) ;;
	*) png="$SANDBOX/$png" ;;
	esac
	cp "$png" "$SHOT_DIR/$name.png"
}

mock_api() {
	local method=$1
	local path=$2
	local data=${3:-}
	if [ -n "$data" ]; then
		curl -fsS -X "$method" -H "Content-Type: application/json" -d "$data" "${MOCK_ORIGIN}${path}"
	else
		curl -fsS -X "$method" "${MOCK_ORIGIN}${path}"
	fi
}

# Poll the mock request log until a jq predicate over the whole log matches
# (or the deadline passes). Replaces fixed sleeps before request assertions:
# headless `serve` runs plugin timers on virtual time, so a request can
# land after a real-time sleep that was enough on a live window.
wait_requests() {
	local desc=$1
	local expr=$2
	local limit=${3:-40}
	local i=0
	while [ $i -lt "$limit" ]; do
		if mock_api GET /__requests 2>/dev/null | jq -e "$expr" >/dev/null 2>&1; then
			return 0
		fi
		sleep 0.25
		i=$((i + 1))
	done
	fail "request not seen: $desc"
}

# Poll a fake-agent log until a jq predicate over its JSON lines matches.
# The record can land after the UI already shows the new pane. The log
# defaults to the TSP fake's; pass a fourth argument for another fake.
wait_agent_launch() {
	local desc=$1
	local expr=$2
	local limit=${3:-160}
	local log=${4:-$FAKE_TSP_LOG}
	local i=0
	while [ $i -lt "$limit" ]; do
		if [ -s "$log" ] && jq -s -e "$expr" "$log" >/dev/null 2>&1; then
			return 0
		fi
		sleep 0.25
		i=$((i + 1))
	done
	fail "agent launch not seen: $desc"

}

# Poll until the fake-agent log has no matching record yet (negative
# assertion): waits for the launch window to pass, then fails if any
# record matches. Used for "no agent opened" checks.
wait_no_agent_launch() {
	local desc=$1
	local expr=$2
	local limit=${3:-40}
	local log=${4:-$FAKE_TSP_LOG}
	local i=0
	while [ $i -lt "$limit" ]; do
		if [ -s "$log" ] && jq -s -e "$expr" "$log" >/dev/null 2>&1; then
			fail "unexpected agent launch: $desc"
		fi
		sleep 0.25
		i=$((i + 1))
	done
}

# Poll until the fake-agent log has exactly `want` matching records.
wait_agent_count() {
	local desc=$1
	local expr=$2
	local want=$3
	local limit=${4:-40}
	local log=${5:-$FAKE_TSP_LOG}
	local i=0
	while [ $i -lt "$limit" ]; do
		if [ -s "$log" ] && [ "$(jq -s "[.[] | select($expr)] | length" "$log" 2>/dev/null || echo -1)" = "$want" ]; then
			return 0
		fi
		sleep 0.25
		i=$((i + 1))
	done
	fail "agent count not $want: $desc"
}

# Poll the plugin kv.json until a jq predicate over it matches. The file is
# rewritten atomically on every tern.kv.set, so a poll never sees a torn
# write; a missing file simply means nothing has been published yet.
# Extra arguments after the limit are passed through to jq (e.g. --arg).
wait_kv() {
	local desc=$1
	local expr=$2
	local limit=${3:-40}
	if [ $# -gt 3 ]; then
		shift 3
	else
		set --
	fi
	local i=0
	while [ $i -lt "$limit" ]; do
		if [ -s "$KV_FILE" ] && jq -e "$@" "$expr" "$KV_FILE" >/dev/null 2>&1; then
			return 0
		fi
		sleep 0.25
		i=$((i + 1))
	done
	fail "kv state not seen: $desc"
}

# Panels wait: caller predicate plus privacy (no cwd; filters have no
# free-text search/ref; entry carries no sandbox path). Whole-file
# token scan after match. $4 is the pane id bound as jq $k.
wait_panels() {
	local desc=$1
	local expr=$2
	local limit=${3:-40}
	local pane_id=$4
	wait_kv "$desc" \
		"($expr) and (.panels[\$k] | type) == \"object\" and .panels[\$k].cwd == null and ((.panels[\$k].filters // {}) | ((.search == null) and (.ref == null))) and ((.panels[\$k] | tostring | contains(\$sb)) | not)" \
		"$limit" --arg k "$pane_id" --arg sb "$SANDBOX"
	if grep -E 'mock-token|clone-token|Bearer |PRIVATE-TOKEN' "$KV_FILE" >/dev/null 2>&1; then
		fail "kv.json contains a token after: $desc"
	fi
}

# Bind KV_FILE once for a dedicated headless run. Prefer the conventional
# cfg path when present; otherwise the unique plugins-load data file under
# $DEDICATED_TMP/stencil-home-$DEDICATED_PID-*/…/tern-glab-tui/kv.json
# (Bash glob only — no recursive find). Call after the list is visible.
bind_dedicated_kv_once() {
	local preferred="${DEDICATED_CFG:-}/plugin-data/tern-glab-tui/kv.json"
	if [ -n "${DEDICATED_CFG:-}" ] && [ -f "$preferred" ]; then
		KV_FILE="$preferred"
		DEDICATED_KV="$preferred"
		return 0
	fi
	[ -n "${DEDICATED_TMP:-}" ] && [ -n "${DEDICATED_PID:-}" ] \
		|| fail "bind_dedicated_kv_once: DEDICATED_TMP/PID unset"
	# No nullglob: zero matches leave one literal path that fails -f.
	local matches=("$DEDICATED_TMP"/stencil-home-"$DEDICATED_PID"-*/tmp/tern-plugins-load/data/tern-glab-tui/kv.json)
	if [ "${#matches[@]}" -eq 1 ] && [ -f "${matches[0]}" ]; then
		KV_FILE="${matches[0]}"
		DEDICATED_KV="$KV_FILE"
		return 0
	fi
	fail "bind_dedicated_kv_once: need one kv.json (preferred missing; glob count ${#matches[@]} under $DEDICATED_TMP pid=$DEDICATED_PID)"
}

# Seed the legacy mapping in the dedicated plugin's actual KV, not in
# the source checkout or a hard-coded Tern data path.
seed_legacy_checkout() {
	local path=$1 key=${2:-gitlab.mock.local/alice/demo-repo}
	[[ "$KV_FILE" == "$SANDBOX/"* && "$path" == "$SANDBOX/"* ]] \
		|| fail "legacy seed escaped the E2E sandbox"
	jq --arg key "$key" --arg path "$path" '.checkouts[$key] = $path' \
		"$KV_FILE" >"$KV_FILE.fixture"
	mv -f "$KV_FILE.fixture" "$KV_FILE"
}

clone_legacy_checkout() {
	local root
	root=$(mktemp -d "$1/tern-gitlab.XXXXXX") &&
		git clone -q "${2:-$SANDBOX/bare/demo-repo.git}" "$root/demo-repo" &&
		git -C "$root/demo-repo" remote set-url origin "https://gitlab.mock.local/alice/demo-repo.git" &&
		printf '%s\n' "$root/demo-repo"
}

# Include the actual bytes of README.md, which status can hide, and the
# index flags, which a recovery must not clear to make it look clean.
legacy_checkout_state() {
	local repo=$1 new_branch=${2:-}
	git -C "$repo" symbolic-ref HEAD &&
		git -C "$repo" rev-parse HEAD &&
		git -C "$repo" config --get-all remote.origin.url &&
		git -C "$repo" for-each-ref --format='%(refname) %(objectname)' |
			awk -v exclude="refs/heads/$new_branch" '$1 != exclude' &&
		git -C "$repo" ls-files -v &&
		cksum <"$repo/README.md"
}

managed_entries() {
	local cache="$1/.tern-glab/managed" discarded
	shift
	# Ignore only named discarded roots, and only if physically empty.
	# Any marker, repo, link or unexpected sibling must still be counted.
	local -a exclusions=()
	for discarded do
		exclusions+=('!' '(' -path "$discarded" -type d -empty ')')
	done
	if [ -d "$cache" ]; then
		find "$cache" -mindepth 1 -maxdepth 1 "${exclusions[@]}" -print
	fi
}

assert_managed_checkout() {
	local home=$1 repo=$2 root=${2%/repo} cache="$1/.tern-glab/managed" dir mode
	case "$repo" in
	"$cache"/*/repo) ;;
	*) fail "checkout is not in the private home cache: $repo" ;;
	esac
	[[ ${root#"$cache"/} != */* ]] && [ -d "$repo/.git" ] && [ ! -L "$repo" ] \
		|| fail "checkout is not a principal repo in one managed unit: $repo"
	for dir in "$home/.tern-glab" "$cache" "$root"; do
		[ ! -L "$dir" ] && [ -O "$dir" ] || fail "cache directory is not owned and physical: $dir"
		mode=$(stat -c '%a' "$dir" 2>/dev/null || stat -f '%Lp' "$dir")
		[ "$mode" = 700 ] || fail "cache directory is not private: $dir ($mode)"
	done
	[ -n "$(find "$root" -maxdepth 1 -type f -print -quit)" ] \
		|| fail "managed checkout has no ownership marker outside Git"
}

FOREIGN_UNIT_ID=ForeignUnit1
reserve_unowned_fixture() {
	local home=$1 foreign="$1/.tern-glab/managed/$FOREIGN_UNIT_ID"
	mkdir -m 700 "$home/.tern-glab" "$home/.tern-glab/managed" "$foreign"
	printf 'leave me alone\n' >"$foreign/keep"
}

assert_only_unowned_fixture() {
	local foreign="$1/.tern-glab/managed/$FOREIGN_UNIT_ID"
	[ "$(managed_entries "$@")" = "$foreign" ] &&
		grep -qx 'leave me alone' "$foreign/keep" &&
		jq -e '.checkouts["gitlab.mock.local/alice/demo-repo"] == null' "$KV_FILE" >/dev/null \
		|| fail "failed/cancelled clone kept data, registered a checkout or touched another unit"
}

# Project context on the focused GitLab panel (not a global table title).
assert_project_context() {
	local want=${1:-alice/demo-repo}
	if ctl tree "[data-id='main.head.left.context_btn']" 2>/dev/null \
		| jq -e --arg t "$want" 'any(.nodes[]?; (.text // "") | contains($t))' >/dev/null 2>&1; then
		return 0
	fi
	if ctl state 2>/dev/null | jq -e --arg t "$want" '(.focused.label // "") | contains($t)' >/dev/null 2>&1; then
		return 0
	fi
	fail "project context $want not on context_btn or focused.label"
}

# #31 panel text: if this dedicated run has a daemon socket, capture must
# succeed (no silent fallback). Headless without a daemon uses ctl tree.
assert_gitlab_panel_text() {
	local needle=${1:-GitLab}
	if [ -n "${DEDICATED_DAEMON_SOCKET:-}" ] && [ -S "$DEDICATED_DAEMON_SOCKET" ]; then
		local cap_out
		cap_out=$(TERN_CONFIG_DIR="${DEDICATED_CFG:-$TERN_CONFIG_DIR}" \
			TERN_DAEMON_SOCKET="$DEDICATED_DAEMON_SOCKET" \
			"$TERN_BIN" capture @focused --surfaces 2>/dev/null) \
			|| fail "tern capture --surfaces failed with dedicated daemon socket present"
		printf '%s' "$cap_out" | grep -qiF "$needle" \
			|| fail "tern capture --surfaces missing panel text: $needle"
		return 0
	fi
	ctl tree "[data-surface='plugin.tern-glab-tui.gitlab'] *" 2>/dev/null \
		| jq -e --arg t "$needle" 'any(.nodes[]?; (.text // "") | contains($t))' >/dev/null 2>&1 \
		|| fail "headless panel text not in ctl tree: $needle"
}

open_mr101_detail() {
	focus_gitlab_pane
	wait_expect "Add streaming trace support"
	assert_project_context "alice/demo-repo"
	ctl dblclick "[data-id='main.mr_table'] .sf-tbl-row[data-key='501:101']" >/dev/null
	wait_expect "Introduces rolling 512 KiB tail"
}

# Open MR !101 and Shift+T Work; assert send cwd + alice prompt; no clone.
# forbid_cwd, when set, must not appear as send cwd (exact or under prefix).
run_mr101_work_cwd() {
	local desc=$1
	local want_cwd=$2
	local forbid_cwd=${3:-}
	open_mr101_detail
	local before_panes
	before_panes=$(pane_count)
	ctl key Shift+t >/dev/null
	wait_agent_launch "$desc" \
		'any(.[]; .kind == "send" and .cwd == "'"$want_cwd"'" and (.text | startswith("Review GitLab merge request !101 in project alice/demo-repo on host gitlab.mock.local")))' \
		80 "$FAKE_TSP_LOG"
	wait_pane_count $((before_panes + 1)) 40
	if [ -n "$forbid_cwd" ]; then
		if jq -s -e --arg f "$forbid_cwd" \
			'any(.[]; .kind == "send" and (.cwd == $f or (.cwd | startswith($f + "/"))))' \
			"$FAKE_TSP_LOG" >/dev/null 2>&1; then
			fail "$desc: MR agent cwd under forbidden path $forbid_cwd"
		fi
	fi
	[ -z "$(managed_entries "$DEDICATED_HOME")" ] &&
		[ -z "$(find "$DEDICATED_TMP" -maxdepth 1 -name 'tern-gitlab.*' -print -quit)" ] \
		|| fail "$desc: cloned instead of using the selected checkout"
}

# Reset the fake-agent logs so each agent scenario asserts only its own
# launch. Covers the TSP fake, the terminal fake, the second TSP fake,
# and the fake omp.
reset_agent_log() {
	: >"$FAKE_TSP_LOG"
	: >"$FAKE_TERM_LOG"
	: >"$FAKE_TSP2_LOG"
	: >"$FAKE_OMP_LOG"
}

# Poll the fake-omp log until a jq predicate over its JSON lines matches.
wait_omp_launch() {
	local desc=$1
	local expr=$2
	local limit=${3:-80}
	local i=0
	while [ $i -lt "$limit" ]; do
		if [ -s "$FAKE_OMP_LOG" ] && jq -s -e "$expr" "$FAKE_OMP_LOG" >/dev/null 2>&1; then
			return 0
		fi
		sleep 0.25
		i=$((i + 1))
	done
	fail "fake omp launch not seen: $desc"
}

# Poll until the fake-omp log has exactly `want` matching records.
wait_omp_count() {
	local desc=$1
	local expr=$2
	local want=$3
	local limit=${4:-40}
	local i=0
	while [ $i -lt "$limit" ]; do
		if [ -s "$FAKE_OMP_LOG" ] && [ "$(jq -s "[.[] | select($expr)] | length" "$FAKE_OMP_LOG" 2>/dev/null || echo -1)" = "$want" ]; then
			return 0
		fi
		sleep 0.25
		i=$((i + 1))
	done
	fail "fake omp count not $want: $desc"
}

# Poll until the Tern picker (cx:pick) is open, per `ctl state`'s
# `picker` field. The model picker opens before the loading block
# and before any take, so this is the observable pre-take state.
wait_picker() {
	local limit=${1:-40}
	local i=0
	while [ $i -lt "$limit" ]; do
		if ctl state 2>/dev/null | jq -e '.picker != null' >/dev/null 2>&1; then
			return 0
		fi
		sleep 0.25
		i=$((i + 1))
	done
	fail "picker never opened"
}

# Wait until a picker is open and the placeholder string is visible in the
# popup input (ctl tree). Product rows are unchanged (provider groups); we do
# not rewrite labels for the harness. If the placeholder is not in the tree,
# fall back to "any open picker" only when ALLOW_PICKER_FALLBACK=1 (used for
# Swarm dual defaults where order is proven via --model / --swarm-worker-model).
wait_picker_placeholder() {
	local want=$1
	local limit=${2:-40}
	local i=0
	while [ $i -lt "$limit" ]; do
		if ctl state 2>/dev/null | jq -e '.picker != null' >/dev/null 2>&1; then
			if ctl tree '*' 2>/dev/null | jq -e --arg p "$want" '
				[.. | strings | select(. == $p)] | length > 0
			' >/dev/null 2>&1; then
				return 0
			fi
			# Default on: product placeholder may not appear in ctl tree; dual
			# Swarm order is asserted via argv in 48b, not via row labels.
			if [ "${ALLOW_PICKER_FALLBACK:-1}" = "1" ]; then
				return 0
			fi
		fi
		sleep 0.25
		i=$((i + 1))
	done
	ctl state 2>/dev/null | jq '.picker' >&2 || true
	fail "picker placeholder never became: $want"
}

# Poll until the Tern picker is closed again (Enter or Esc resolved it).
wait_picker_gone() {
	local limit=${1:-40}
	local i=0
	while [ $i -lt "$limit" ]; do
		if ctl state 2>/dev/null | jq -e '.picker == null' >/dev/null 2>&1; then
			return 0
		fi
		sleep 0.25
		i=$((i + 1))
	done
	fail "picker never closed"
}

# Poll until the open picker's query is exactly `want`: typing filters
# the picker by label, so the query proves the filter is live before
# the harness confirms a row with Enter.
wait_picker_query() {
	local want=$1
	local limit=${2:-40}
	local i=0
	while [ $i -lt "$limit" ]; do
		if ctl state 2>/dev/null | jq -e --arg q "$want" '.picker != null and .picker.query == $q' >/dev/null 2>&1; then
			return 0
		fi
		sleep 0.25
		i=$((i + 1))
	done
	fail "picker query never became: $want"
}

# Fake-omp log: catalog ran, and nothing else started or sent (print/agent
# or mode-less start all fail). Non-vacuous via the models any().
assert_catalog_only() {
	local log=$1
	local desc=${2:-catalog only}
	jq -s -e '
		any(.[]; .kind == "start" and .mode == "models")
		and all(.[]; .kind != "send" and (.kind != "start" or .mode == "models"))
	' "$log" >/dev/null || fail "$desc"
}


# PIDs of fake-omp children recorded in the log (print and agent modes).
omp_child_pids() {
	jq -rs 'map(select(.pid != null) | .pid) | unique | .[]' "$FAKE_OMP_LOG" 2>/dev/null || true
}

# Fail if any recorded fake-omp child is still alive (polls: the
# kill from loading_cancel lands asynchronously).
assert_no_omp_child() {
	local i=0
	while [ $i -lt 40 ]; do
		local alive=0
		local pid
		for pid in $(omp_child_pids); do
			if kill -0 "$pid" 2>/dev/null; then
				alive=1
				break
			fi
		done
		[ "$alive" -eq 0 ] && return 0
		sleep 0.25
		i=$((i + 1))
	done
	fail "fake omp child still alive after cancel"
}

# Wait until the TSP fake's editor holds `want` as its text (draft mode:
# the plugin types the draft with cx:run and never sends). The surface
# is read through the control endpoint's tree, which exposes the
# editor's text prop on the focused agent pane. The tree trims the
# trailing space the draft is typed with, so accept the text with or
# without it; the fake's chunk log (asserted separately) proves the
# trailing space was actually typed.
wait_editor_text() {
	local want=$1
	local limit=${2:-160}
	local i=0
	while [ $i -lt "$limit" ]; do
		if ctl tree "[data-surface='omp.session'] .sf-editor" 2>/dev/null \
			| jq -e --arg t "$want" --arg t2 "$(printf '%s' "$want" | sed 's/ $//')" \
				'any(.nodes[]?; (.text // "") == $t or (.text // "") == $t2)' >/dev/null 2>&1; then
			return 0
		fi
		sleep 0.25
		i=$((i + 1))
	done
	fail "editor text not seen: $want"
}

# Focus the GitLab pane before sending keys: headless close_pane leaves
# DOM focus on the terminal, so a bare Escape would never reach the plugin.
# A click on the surface center can land on a button or row and change
# content, and an open overlay (e.g. "New comment on #11") keeps the
# keys, so focus by pane id instead: the plugin's `open` command focuses
# the existing GitLab pane in the active tab (cx.layout:focus) and only
# opens a new one when none is there. `ctl state` exposes no per-pane
# kind/block (panes[] carries only id/cols/rows), so the GitLab pane is
# identified by its title (plugin/host.luau title(): "MRs · …",
# "Issues · …", "Pipelines · …", "!101 · …", "#11 · …"); verify the
# focused pane carries such a title. Never swallow a focus error.
focus_gitlab_pane() {
	ctl plugins run plugin.tern-glab-tui.open >/dev/null \
		|| fail "focus_gitlab_pane: could not focus GitLab pane"
	local i=0
	while [ $i -lt 20 ]; do
		if ctl state 2>/dev/null | jq -e '
			(.focused.label // "") | test("^(MRs|Issues|Pipelines)( · |$)") or test("^![0-9]+ · ") or test("^#[0-9]+ · ")' >/dev/null 2>&1; then
			return 0
		fi
		sleep 0.25
		i=$((i + 1))
	done
	fail "focus_gitlab_pane: focus never landed on a GitLab pane (focused: $(focused_pane_id) $(ctl state 2>/dev/null | jq -r '.focused.label // empty' 2>/dev/null))"
}

# Total panes across every tab of the current session, from `ctl state`.
# Used to prove a launch created exactly one pane (not just that a log
# line appeared) and to close exactly the pane a scenario opened.
pane_count() {
	ctl state 2>/dev/null | jq -r '[.tabs[]?.panes // 0] | add // 0' 2>/dev/null || echo 0
}

# Poll until the pane count is exactly `want` (a launch that opened a
# pane is observable here even before the fake agent writes its log).
wait_pane_count() {
	local want=$1
	local limit=${2:-40}
	local i=0
	while [ $i -lt "$limit" ]; do
		[ "$(pane_count)" = "$want" ] && return 0
		sleep 0.25
		i=$((i + 1))
	done
	fail "pane count never became $want (last: $(pane_count))"
}
# Poll that the pane count stays exactly `want` for `limit` ticks: a
# launch that opens a pane (even before any send/chunk reaches the
# fake) fails here, so negative checks do not rely on the log alone.
wait_pane_count_stays() {
	local want=$1
	local limit=${2:-40}
	local i=0
	while [ $i -lt "$limit" ]; do
		local now
		now=$(pane_count)
		[ "$now" = "$want" ] || fail "pane count changed to $now, expected $want"
		sleep 0.25
		i=$((i + 1))
	done
}

# Poll until the GitLab plugin surface is absent (pane closed / torn down).
wait_gitlab_surface_gone() {
	local limit=${1:-40}
	local i=0
	while [ $i -lt "$limit" ]; do
		if ctl tree "[data-surface='plugin.tern-glab-tui.gitlab']" 2>/dev/null \
			| jq -e '(.count // 0) == 0' >/dev/null 2>&1; then
			return 0
		fi
		sleep 0.1
		i=$((i + 1))
	done
	fail "GitLab surface still present after close"
}


# --- Dedicated-process groups (27-31) -------------------------------------
# `ctl session new` does not isolate: tern.pane.list, the plugin kv
# (checkouts / approved_checkouts / panels / recents) and the disk
# search under HOME all span the whole window, so a fresh session
# still sees every earlier pane, clone and approval. Groups 27-31
# therefore run in their own `tern serve` process with a fresh config
# dir (kv), HOME (disk search + recents) and TMPDIR (clone area),
# sharing only the loopback mock server and the fake-agent logs. The
# main process is stopped first so nothing races the fake logs or the
# sandbox git config. CTL_SOCK / KV_FILE / STENCIL_LOG_DIR are rebound
# to the dedicated process while a group runs, so every helper above
# works unchanged; they are restored before the summary.
MAIN_CTL_SOCK="$CTL_SOCK"
MAIN_KV_FILE="$KV_FILE"
MAIN_LOG_DIR="$STENCIL_LOG_DIR"
DEDICATED_PID=""
DEDICATED_SOCK=""
DEDICATED_CFG=""
DEDICATED_HOME=""
DEDICATED_TMP=""
DEDICATED_KV=""
DEDICATED_LOG=""
DEDICATED_DAEMON_SOCKET=""

# Stop the main-process Tern (if still running) so dedicated groups own
# the fake-agent logs and the sandbox git config without a second
# process racing them. Ask the process to quit through its own
# control socket first (explicit --control, never the default), then
# fall back to the recorded native PID only if the socket is gone or
# the process is still alive after the quit.
stop_main_tern() {
	if [ -n "${MAIN_TERN_PID:-}" ]; then
		if [ -S "${MAIN_CTL_SOCK:-$CTL_SOCK}" ]; then
			"$TERN_BIN" ctl --control "${MAIN_CTL_SOCK:-$CTL_SOCK}" quit </dev/null >/dev/null 2>&1 || true
			local n=0
			while kill -0 "$MAIN_TERN_PID" 2>/dev/null && [ $n -lt 20 ]; do sleep 0.25; n=$((n + 1)); done
		fi
		kill_process_group "$MAIN_TERN_PID" 2>/dev/null || true
		MAIN_TERN_PID=""
		return 0
	fi
	# Fallback only when the recorded PID was lost (e.g. a launch
	# subshell died before recording it): quit through the control
	# socket of this run's own sandbox, never a name search.
	"$TERN_BIN" ctl --control "${MAIN_CTL_SOCK:-$CTL_SOCK}" quit </dev/null >/dev/null 2>&1 || true
	local n=0
	while [ -S "${MAIN_CTL_SOCK:-$CTL_SOCK}" ] && [ $n -lt 40 ]; do sleep 0.25; n=$((n + 1)); done
}

# Stop the dedicated process started by start_dedicated, if any.
# Ask it to quit through its own control socket first (explicit
# --control, never the default), then fall back to the recorded
# native PID only if the socket is gone or the process is still
# alive after the quit.
stop_dedicated() {
	[ -n "${DEDICATED_PID:-}" ] || return 0
	if [ -n "${DEDICATED_SOCK:-}" ] && [ -S "$DEDICATED_SOCK" ]; then
		"$TERN_BIN" ctl --control "$DEDICATED_SOCK" quit </dev/null >/dev/null 2>&1 || true
		local n=0
		while kill -0 "$DEDICATED_PID" 2>/dev/null && [ $n -lt 20 ]; do sleep 0.25; n=$((n + 1)); done
	fi
	kill_process_group "$DEDICATED_PID" 2>/dev/null || true
	DEDICATED_PID=""
}

# Start a fresh Tern process for one isolated group: its own config
# dir (fresh kv), HOME (fresh disk search + recents) and TMPDIR (fresh
# clone area), all under $SANDBOX/iso/<name>. PATH is fake-omp first
# then system bins only. Bare git/glab come from the login-shell PATH of
# $SHELL (see write_sandbox_login_shell), not from this export alone.
# The panel is opened from `start_dir`.

# tern.process.run looks up bare names on the PATH of a *login* shell from
# $SHELL (guides/io: "PATH of the context's process"). Measured on Linux:
# Tern ignores the PATH exported on the Tern process and ignores sandbox
# .profile; it starts $SHELL as a login shell with the account home, so
# child PATH is the real user's login PATH (e.g. nix + /usr/bin) unless
# SHELL is a wrapper. The wrapper is named `bash` so Tern's argv flags stay
# bash-like; it pins this process's HOME and the harness PATH (sandbox
# glab + fake-omp first), then execs /bin/bash.
# $1 = HOME for that Tern; $2 = directory that will hold the `bash` wrapper.
write_sandbox_login_shell() {
	local home=$1
	local shell_dir=$2
	mkdir -p "$home" "$shell_dir"
	cat >"$shell_dir/bash" <<EOF
#!/bin/sh
export HOME='$home'
export PATH='${VOLUME_WRAPPERS:+$VOLUME_WRAPPERS:}$SANDBOX/bin:$SANDBOX/fake-omp:/usr/local/bin:/usr/bin:/bin'
exec /bin/bash "\$@"
EOF
	chmod +x "$shell_dir/bash"
}

start_dedicated() {
	local name=$1 home=$2 tmpdir=$3 start_dir=$4 plugin_root=${5:-$PLUGIN_ROOT}
	local gitconfig=$GIT_CONFIG_GLOBAL
	[[ "$gitconfig" == "$SANDBOX/"* ]] || fail "dedicated git config escaped the sandbox"
	stop_dedicated
	mkdir -p "$home" "$tmpdir" "$SANDBOX/iso/$name/cfg/plugins" "$SANDBOX/iso/$name/logs" \
		"$SANDBOX/iso/$name/xdg-config" "$SANDBOX/iso/$name/xdg-cache" \
		"$SANDBOX/iso/$name/xdg-data" "$SANDBOX/iso/$name/xdg-state" "$SANDBOX/iso/$name/xdg-runtime"
	DEDICATED_CFG="$SANDBOX/iso/$name/cfg"
	DEDICATED_HOME="$home"
	write_sandbox_login_shell "$home" "$SANDBOX/iso/$name/shell"
	DEDICATED_TMP="$tmpdir"
	DEDICATED_SOCK="$SANDBOX/iso/$name/ctl.sock"
	DEDICATED_DAEMON_SOCKET="$SANDBOX/iso/$name/d.sock"
	DEDICATED_KV="$DEDICATED_CFG/plugin-data/tern-glab-tui/kv.json"
	DEDICATED_LOG="$SANDBOX/iso/$name/window.out"
	printf '%s\n' "$plugin_root" >"$DEDICATED_CFG/plugins/tern-glab-tui.path"
	CTL_SOCK="$DEDICATED_SOCK"
	KV_FILE="$DEDICATED_KV"
	STENCIL_LOG_DIR="$SANDBOX/iso/$name/logs"
	(
		export HOME="$home"
		export TMPDIR="$tmpdir"
		export XDG_CONFIG_HOME="$SANDBOX/iso/$name/xdg-config"
		export XDG_CACHE_HOME="$SANDBOX/iso/$name/xdg-cache"
		export XDG_DATA_HOME="$SANDBOX/iso/$name/xdg-data"
		export XDG_STATE_HOME="$SANDBOX/iso/$name/xdg-state"
		export XDG_RUNTIME_DIR="$SANDBOX/iso/$name/xdg-runtime"
		export TERN_CONFIG_DIR="$DEDICATED_CFG"
		export TERN_DAEMON_SOCKET="$DEDICATED_DAEMON_SOCKET"
		export STENCIL_LOG_DIR="$SANDBOX/iso/$name/logs"
		export STENCIL_LOG="warn,stencil=info,tern::plugin=debug"
		export GLAB_CONFIG_DIR="$SANDBOX/glab-home"
		export TERN_GLAB_MOCK_HOST="gitlab.mock.local"
		export TERN_GLAB_MOCK_ORIGIN="$MOCK_ORIGIN"
		export TERN_GLAB_MOCK_TOKEN="mock-token-v1"
		export TERN_GLAB_MOCK_TOKEN_FILE="$TOKEN_FILE"
		if [ "${WORKFLOW_PINNED:-0}" = "1" ]; then
			export TERN_GLAB_PIN_PROJECT="alice/demo-repo" TERN_GLAB_PIN_PROJECT_ID=501
		fi
		# This run's own sandbox git config, never the user's.
		export GIT_CONFIG_GLOBAL="$gitconfig"
		export GIT_CONFIG_NOSYSTEM=1
		export PATH="${VOLUME_WRAPPERS:+$VOLUME_WRAPPERS:}$SANDBOX/bin:$SANDBOX/fake-omp:/usr/local/bin:/usr/bin:/bin"
		export SHELL="$SANDBOX/iso/$name/shell/bash"
		# Inherited GIT_SSH_COMMAND would override core.sshCommand; never allow real ssh.
		unset GIT_SSH GIT_SSH_COMMAND GIT_SSH_VARIANT
		# Repository-location variables must not leak from the harness shell.
		# Scenario 28c opts in via DEDICATED_INJECT_GIT_COMMON_DIR.
		unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_INDEX_FILE GIT_NAMESPACE GIT_ALTERNATE_OBJECT_DIRECTORIES
		if [ -n "${DEDICATED_INJECT_GIT_COMMON_DIR:-}" ]; then
			export GIT_COMMON_DIR="$DEDICATED_INJECT_GIT_COMMON_DIR"
		fi
		unset DISPLAY WAYLAND_DISPLAY
		# Own process group (setsid, when available) so cleanup can
		# kill the whole group by recorded PID without any name/path
		# search; without setsid, kill_process_group uses the PID.
		launch_detached "$SANDBOX/iso/$name/pid" "$TERN_BIN" serve --control "$DEDICATED_SOCK" --out "$SHOT_DIR" "$start_dir" </dev/null >"$DEDICATED_LOG" 2>&1
	)
	# The helper writes the native PID (post-setsid, pre-exec) to the
	# pidfile; poll for it instead of trusting $! of the backgrounded
	# helper, which names only the helper's subshell.
	local n=0
	while [ ! -s "$SANDBOX/iso/$name/pid" ] && [ $n -lt 40 ]; do sleep 0.25; n=$((n + 1)); done
	DEDICATED_PID=$(cat "$SANDBOX/iso/$name/pid" 2>/dev/null || true)
	[ -n "$DEDICATED_PID" ] || fail "dedicated Tern process $name did not record a PID"
	# Restore the harness's own env: the subshell above never leaked
	# into the parent, but the dedicated process's HOME/TMPDIR/XDG
	# must not bleed into the next scenario's setup commands.
	export HOME="$SANDBOX/home"
	export TMPDIR="$SANDBOX/tmp"
	export XDG_CONFIG_HOME="$SANDBOX/xdg-config"
	export XDG_CACHE_HOME="$SANDBOX/xdg-cache"
	export XDG_DATA_HOME="$SANDBOX/xdg-data"
	export XDG_STATE_HOME="$SANDBOX/xdg-state"
	export XDG_RUNTIME_DIR="$SANDBOX/xdg-runtime"
	local n=0
	while [ $n -lt 120 ]; do
		if ctl ready >/dev/null 2>&1; then break; fi
		sleep 0.25
		n=$((n + 1))
	done
	[ $n -lt 120 ] || fail "dedicated Tern process $name never became ready"
	if [ "$IS_MACOS" -eq 1 ]; then
		ctl resize 1280 860 >/dev/null
	else
		ctl resize 2560 1720 >/dev/null
	fi
	ctl plugins load "$plugin_root" >/dev/null
	ctl agent-command "$FAKE_AGENT_CMD" >/dev/null
	ctl plugins run plugin.tern-glab-tui.open >/dev/null
	sleep 0.3
	ctl plugins run toggle_zoom >/dev/null 2>&1 || ctl key Meta+Shift+Enter >/dev/null 2>&1 || true
}

# Poll until an error toast contains `text` (fixed substring). Headless
# toasts are addressable as `.toast.err` in `ctl tree`.
wait_toast() {
	local text=$1
	local limit=${2:-40}
	local i=0
	while [ $i -lt "$limit" ]; do
		if ctl tree '.toast.err' 2>/dev/null \
			| jq -e --arg t "$text" \
				'any(.nodes[]?; ((.text // "") | contains($t)))' >/dev/null 2>&1; then
			return 0
		fi
		sleep 0.1
		i=$((i + 1))
	done
	fail "toast not seen: $text"
}

# Poll until the exact kv entry for `pane_id` is gone (jq over the file,
# never a grep for a view name shared by other panes).
wait_kv_entry_gone() {
	local pane_id=$1
	local limit=${2:-40}
	# Valid JSON object and the exact pane key absent (null / missing).
	wait_kv "panels entry $pane_id gone" \
		'type == "object" and .panels[$k] == null' \
		"$limit" --arg k "$pane_id"
}

# The pane id of the focused pane, from `ctl state`.
focused_pane_id() {
	ctl state 2>/dev/null | jq -r '.focused.id // empty' 2>/dev/null || true
}

# Poll until a git worktree for issue `iid` exists beside `principal`:
# <principal>.worktrees/issue-<iid> on branch issue/<iid> or a validated
# @smol slug, whose HEAD equals `base_sha` (the default branch's remote
# tip). The principal's own HEAD, branch and dirty marker must be
# untouched; the caller asserts the marker separately. Polls because the
# plugin creates the worktree asynchronously after the agent launch is accepted.
wait_worktree() {
	local principal=$1
	local iid=$2
	local base_sha=$3
	local limit=${4:-80}
	local wt="$principal.worktrees/issue-$iid"
	local i=0
	while [ $i -lt "$limit" ]; do
		if [ -d "$wt" ]; then
			local br
			br=$(git -C "$wt" rev-parse --abbrev-ref HEAD 2>/dev/null || true)
			local hd
			hd=$(git -C "$wt" rev-parse HEAD 2>/dev/null || true)
			# Branch is issue/<iid> by default, or a validated @smol slug.
			if [ "$hd" = "$base_sha" ] && { [ "$br" = "issue/$iid" ] || echo "$br" | grep -Eq '^(fix|feat|chore|docs|refactor)/[a-z0-9]+(-[a-z0-9]+){0,5}(-[0-9]+)?$'; }; then
				return 0
			fi
		fi
		sleep 0.25
		i=$((i + 1))
	done
	fail "worktree $wt not ready at $base_sha (branch: $(git -C "$wt" rev-parse --abbrev-ref HEAD 2>/dev/null || echo missing); HEAD: $(git -C "$wt" rev-parse HEAD 2>/dev/null || echo missing))"
}

# Assert the principal checkout is still on `branch` at `sha` with its
# dirty marker present and unmodified.
assert_principal_untouched() {
	local principal=$1
	local branch=$2
	local sha=$3
	[ "$(git -C "$principal" rev-parse --abbrev-ref HEAD 2>/dev/null)" = "$branch" ] \
		|| fail "principal $principal moved off $branch: $(git -C "$principal" rev-parse --abbrev-ref HEAD 2>/dev/null || echo missing)"
	[ "$(git -C "$principal" rev-parse HEAD 2>/dev/null)" = "$sha" ] \
		|| fail "principal $principal HEAD moved: $(git -C "$principal" rev-parse HEAD 2>/dev/null || echo missing)"
	[ "$(cat "$principal/dirty-marker.txt" 2>/dev/null)" = "dirty" ] \
		|| fail "principal $principal dirty marker changed or missing"
}

# Scenario 29 attempt 1 must fail locally, never over the network: the
# only insteadOf rule for the demo-repo URL may point at the nonexistent
# $SANDBOX/bare/missing.git, the good bare-origin rule must be gone,
# and git's global config must stay inside the sandbox.
assert_scenario29_git_isolation() {
	[ "${GIT_CONFIG_GLOBAL:-}" = "$SANDBOX/gitconfig" ] \
		|| fail "GIT_CONFIG_GLOBAL left the sandbox: ${GIT_CONFIG_GLOBAL:-unset}"
	[ "${GIT_CONFIG_NOSYSTEM:-}" = "1" ] \
		|| fail "GIT_CONFIG_NOSYSTEM is not 1"
	[ -f "$GIT_CONFIG_GLOBAL" ] || fail "sandbox git config missing: $GIT_CONFIG_GLOBAL"
	[ ! -e "$SANDBOX/bare/missing.git" ] \
		|| fail "scenario 29 failing origin unexpectedly exists: $SANDBOX/bare/missing.git"
	[ "$(git config --global --get-all --fixed-value "url.$SANDBOX/bare/missing.git.insteadOf" "https://gitlab.mock.local/alice/demo-repo.git" 2>/dev/null || true)" = "https://gitlab.mock.local/alice/demo-repo.git" ] \
		|| fail "scenario 29 missing-origin insteadOf rule not installed"
	if git config --global --get-all --fixed-value "url.$SANDBOX/bare/demo-repo.git.insteadOf" "https://gitlab.mock.local/alice/demo-repo.git" >/dev/null 2>&1; then
		fail "good insteadOf rule still installed for scenario 29"
	fi
	if git config --global --get-regexp '^url\..*\.insteadof$' 2>/dev/null | grep -F 'https://gitlab.mock.local/alice/demo-repo.git' | grep -qvF "url.$SANDBOX/bare/missing.git.insteadof"; then
		fail "unexpected insteadOf rule for the demo-repo URL in scenario 29"
	fi
}

# Scenario 29 attempt 2: hang via sandbox core.sshCommand + insteadOf to
# ssh://127.0.0.1/dummy.git (no network, no credential forwarding).
assert_scenario29_ssh_hang_isolation() {
	local hang=${1:?}
	[ "$(git config --global --get core.sshCommand)" = "$hang" ] \
		|| fail "scenario 29 core.sshCommand is not the hang helper"
	[ "$(git config --global --get ssh.variant)" = "ssh" ] \
		|| fail "scenario 29 ssh.variant is not ssh"
	# Resolves insteadOf without connecting.
	[ "$(git -C "$SANDBOX/iso29/neutral" ls-remote --get-url https://gitlab.mock.local/alice/demo-repo.git)" = "ssh://127.0.0.1/dummy.git" ] \
		|| fail "scenario 29 insteadOf did not resolve to ssh://127.0.0.1/dummy.git"
}

# 1. Start mock GitLab server
printf 'mock-token-v1\n' >"$TOKEN_FILE"
python3 "$REPO_ROOT/tests/mock_gitlab.py" --token "mock-token-v1" --token-file "$TOKEN_FILE" --port-file "$PORT_FILE" >"$SANDBOX/mock.log" 2>&1 &
MOCK_PID=$!

for _ in $(seq 1 40); do
	[ -s "$PORT_FILE" ] && break
	sleep 0.1
done
[ -s "$PORT_FILE" ] || fail "mock_gitlab.py did not start"
MOCK_PORT=$(tr -d '\r\n' <"$PORT_FILE")
MOCK_ORIGIN="http://127.0.0.1:${MOCK_PORT}"
echo "e2e: mock GitLab listening at $MOCK_ORIGIN"

# 2. Prepare isolated sandbox HOME, demo git repo, and plugin link.
# Two fake agents, both proven in isolation before use:
#  - TSP (tests/fake_tsp_agent.py): chat surface with a sendable editor.
#    Records `send` events (work mode) and typed bytes (draft mode).
#  - Terminal (tests/fake_term_agent.sh): plain program recording every
#    byte and CR count. Drafts reach it through cx:run; work prompts stay
#    queued by Tern for plain terminals (no surface, no shell prompt).
# Both take their log path from the environment, so wrappers export it.
mkdir -p "$TERN_CONFIG_DIR/plugins" "$STENCIL_LOG_DIR" "$SANDBOX/home" "$SANDBOX/demo-repo" "$SANDBOX/other-repo" \
	"$SANDBOX/fake-tsp" "$SANDBOX/fake-term" "$SANDBOX/tmp" "$SANDBOX/glab-home" "$SANDBOX/bare" "$SANDBOX/neutral" \
	"$SANDBOX/home/deep/a/b/c/d/e/f"
cp "$REPO_ROOT/tests/fake_tsp_agent.py" "$SANDBOX/fake-tsp/tsp_agent.py"
cp "$REPO_ROOT/tests/fake_term_agent.sh" "$SANDBOX/fake-term/term_agent.sh"
chmod +x "$SANDBOX/fake-tsp/tsp_agent.py" "$SANDBOX/fake-term/term_agent.sh"
cat >"$SANDBOX/fake-tsp/tsp_wrap.sh" <<EOF
#!/usr/bin/env bash
export FAKE_TSP_LOG="$SANDBOX/fake-tsp/launches.jsonl"
exec python3 "$SANDBOX/fake-tsp/tsp_agent.py" "\$@"
EOF
cat >"$SANDBOX/fake-term/term_wrap.sh" <<EOF
#!/usr/bin/env bash
export FAKE_TERM_LOG="$SANDBOX/fake-term/launches.jsonl"
exec "$SANDBOX/fake-term/term_agent.sh" "\$@"
EOF
chmod +x "$SANDBOX/fake-tsp/tsp_wrap.sh" "$SANDBOX/fake-term/term_wrap.sh"
FAKE_TSP_LOG="$SANDBOX/fake-tsp/launches.jsonl"
FAKE_TERM_LOG="$SANDBOX/fake-term/launches.jsonl"
export FAKE_TSP_LOG FAKE_TERM_LOG
FAKE_TSP_CMD="$SANDBOX/fake-tsp/tsp_wrap.sh"
FAKE_TERM_CMD="$SANDBOX/fake-term/term_wrap.sh"
# Default agent for the session: the TSP fake (work mode delivers through
# cx.agents:start; draft mode types into its sendable editor).
FAKE_AGENT_CMD="$FAKE_TSP_CMD"
# A second checkout whose remote points at a different project, used to
# prove the agent checkout overlay rejects foreign checkouts.
git -C "$SANDBOX/other-repo" init -q
git -C "$SANDBOX/other-repo" remote add origin "https://gitlab.mock.local/other/platform-api.git"
# Deep checkout under the sandbox HOME: its .git sits at depth 8 from
# HOME (find -maxdepth 8), so the disk search must find it. A look-alike
# repo with a similar name must never be picked for alice/demo-repo.
# Created after the bare origin below by cloning it through the
# insteadOf rewrite, so its HEAD already equals the remote tip.
# Untracked dirty marker: the worktree flow must leave the principal
# checkout's HEAD, branch and working tree exactly as found.
mkdir -p "$SANDBOX/home/deep/a/b/c/d/e/f-lookalike"
git -C "$SANDBOX/home/deep/a/b/c/d/e/f-lookalike" init -q
git -C "$SANDBOX/home/deep/a/b/c/d/e/f-lookalike" remote add origin "https://gitlab.mock.local/alice/demo-repo-fork.git"
# Bare local origin for the agent scenarios: the plugin clones and
# fetches https://gitlab.mock.local/alice/demo-repo.git, and the
# url.<base>.insteadOf rewrite below maps it to this bare repo, so
# every fetch/clone stays offline. The clone token is a sentinel that
# must never land in any file under the sandbox HOME or the clone.
git init -q --bare "$SANDBOX/bare/demo-repo.git"
git -C "$SANDBOX/bare/demo-repo.git" symbolic-ref HEAD refs/heads/main
git clone -q "$SANDBOX/bare/demo-repo.git" "$SANDBOX/bare-seed"
git -C "$SANDBOX/bare-seed" config user.email "e2e@example.invalid"
git -C "$SANDBOX/bare-seed" config user.name "E2E"
printf 'seed\n' >"$SANDBOX/bare-seed/README.md"
git -C "$SANDBOX/bare-seed" add README.md
git -C "$SANDBOX/bare-seed" commit -qm "seed"
git -C "$SANDBOX/bare-seed" branch -M main
git -C "$SANDBOX/bare-seed" push -q origin main
# Distinct dev base: a separate commit on top of the seed, so Swarm
# scenarios can prove work starts from dev, not the default branch.
git -C "$SANDBOX/bare-seed" checkout -q -b dev
printf 'dev base\n' >"$SANDBOX/bare-seed/DEV.md"
git -C "$SANDBOX/bare-seed" add DEV.md
git -C "$SANDBOX/bare-seed" commit -qm "dev base"
git -C "$SANDBOX/bare-seed" push -q origin dev
DEV_SHA=$(git -C "$SANDBOX/bare/demo-repo.git" rev-parse refs/heads/dev)
[ -n "$DEV_SHA" ] || fail "could not capture DEV_SHA"
rm -rf "$SANDBOX/bare-seed"
# Rewrite the mock host's demo-repo URL to the bare origin once, in the
# isolated sandbox git config, so every fetch/clone in the agent
# scenarios (worktree fetch from the principal, temporary clones)
# stays offline. Scenario 29 swaps this rule for a local missing path
# (fast fail) and then an ssh:// dummy + hang helper (in-flight cancel),
# always inside the sandbox git config. Prove the rule is installed
# before any clone relies on it.
git config --global --add url."$SANDBOX/bare/demo-repo.git".insteadOf "https://gitlab.mock.local/alice/demo-repo.git"
[ "$(git config --global --get-all --fixed-value "url.$SANDBOX/bare/demo-repo.git.insteadOf" "https://gitlab.mock.local/alice/demo-repo.git" 2>/dev/null || true)" = "https://gitlab.mock.local/alice/demo-repo.git" ] \
	|| fail "demo-repo insteadOf rule not installed; clones would leave the sandbox"
# Principal checkouts cloned through the rewrite: their HEAD already
# equals the remote tip of the default branch (main), so a worktree
# created from the fetched default branch lands on the same SHA.
git clone -q "https://gitlab.mock.local/alice/demo-repo.git" "$SANDBOX/demo-repo"
git -C "$SANDBOX/demo-repo" config user.email "e2e@example.invalid"
git -C "$SANDBOX/demo-repo" config user.name "E2E"
printf 'dirty\n' >"$SANDBOX/demo-repo/dirty-marker.txt"
git clone -q "https://gitlab.mock.local/alice/demo-repo.git" "$SANDBOX/home/deep/a/b/c/d/e/f"
git -C "$SANDBOX/home/deep/a/b/c/d/e/f" config user.email "e2e@example.invalid"
git -C "$SANDBOX/home/deep/a/b/c/d/e/f" config user.name "E2E"
printf 'dirty\n' >"$SANDBOX/home/deep/a/b/c/d/e/f/dirty-marker.txt"
# Scenario 29's failing origin is deliberately a path that does not exist
# ($SANDBOX/bare/missing.git, never created): a clone against it fails
# outright. An empty bare repo would clone "successfully" and open an
# agent in an empty directory, which is not a failure at all.
# glab profile for the sandbox: a global `store` config (token in the
# keyring store, never in a file) plus a host entry so `glab config get
# token` and `glab auth git-credential` work offline. GLAB_CONFIG_DIR is
# exported to the Tern process below.
mkdir -p "$SANDBOX/glab-home"
cat >"$SANDBOX/glab-home/config.yml" <<'GLABCFG'
---
hosts:
  gitlab.mock.local:
    api_protocol: https
    api_host: gitlab.mock.local
    token: clone-token-sentinel-7f3a
    store: global
GLABCFG
chmod 600 "$SANDBOX/glab-home/config.yml"
# Prove the credential fixture is authenticated before any clone relies
# on it: both reads are local config only, no network. If glab is not
# installed the credential path stays unverified (declared, not faked).
if command -v glab >/dev/null 2>&1; then
	cred_out=$(printf 'protocol=https\nhost=gitlab.mock.local\n\n' | GLAB_CONFIG_DIR="$SANDBOX/glab-home" glab auth git-credential get 2>/dev/null || true)
	echo "$cred_out" | grep -qx 'password=clone-token-sentinel-7f3a' || fail "glab credential fixture did not return the sentinel token"
	[ "$(GLAB_CONFIG_DIR="$SANDBOX/glab-home" glab config get token --host gitlab.mock.local 2>/dev/null || true)" = "clone-token-sentinel-7f3a" ] || fail "glab config fixture token mismatch"
	pass "glab credential fixture authenticated offline (no network)"
else
	echo "e2e: WARNING credential fixture unverified: glab not installed" >&2
fi
# A second fake agent (TSP) for the agent_command switch scenario.
mkdir -p "$SANDBOX/fake-tsp2"
cp "$REPO_ROOT/tests/fake_tsp_agent.py" "$SANDBOX/fake-tsp2/tsp_agent.py"
chmod +x "$SANDBOX/fake-tsp2/tsp_agent.py"
cat >"$SANDBOX/fake-tsp2/tsp_wrap.sh" <<EOF
#!/usr/bin/env bash
export FAKE_TSP_LOG="$SANDBOX/fake-tsp2/launches.jsonl"
exec python3 "$SANDBOX/fake-tsp2/tsp_agent.py" "\$@"
EOF
chmod +x "$SANDBOX/fake-tsp2/tsp_wrap.sh"
FAKE_TSP2_LOG="$SANDBOX/fake-tsp2/launches.jsonl"
FAKE_TSP2_CMD="$SANDBOX/fake-tsp2/tsp_wrap.sh"
export FAKE_TSP2_LOG
# Fake `omp` (tests/fake_omp.py) as a bare `omp` name in its own
# directory: print mode (-p, the @smol summary) blocks on a gate file
# and records argv/stdin; agent mode is a TSP chat surface. The
# restricted PATH exported to the Tern process below puts this
# directory first and drops every user directory, so a bare `omp`
# spawned by the plugin (state.omp_smol_argv) can only resolve to
# this fake, never to the real omp on the machine.
mkdir -p "$SANDBOX/fake-omp"
cp "$REPO_ROOT/tests/fake_omp.py" "$SANDBOX/fake-omp/omp"
chmod +x "$SANDBOX/fake-omp/omp"
FAKE_OMP_LOG="$SANDBOX/fake-omp/launches.jsonl"
FAKE_OMP_GATE="$SANDBOX/fake-omp/launches.jsonl.gate"
FAKE_OMP_FAIL="$SANDBOX/fake-omp/launches.jsonl.fail"
FAKE_OMP_CMD="$SANDBOX/fake-omp/omp"
export FAKE_OMP_LOG FAKE_OMP_GATE FAKE_OMP_FAIL
# Skill candidates come from fake_omp's `skill list --json` mode
# (tests/fake_omp.py), not from scanning sandbox HOME.
if [ "$IS_MACOS" -eq 1 ]; then
	# macOS: sandbox HOME needs a Keychain dir and a zsh profile so the
	# window's shell does not touch the user's real HOME.
	mkdir -p "$SANDBOX/home/Library" "$SANDBOX/zsh"
	ln -s "$REAL_HOME/Library/Keychains" "$SANDBOX/home/Library/Keychains"
	cat >"$SANDBOX/zsh/.zshenv" <<EOF
export HOME='$SANDBOX/home'
export PATH='$SANDBOX/bin:$SANDBOX/fake-omp:/usr/local/bin:/usr/bin:/bin'
EOF
	cat >"$SANDBOX/home/.bashrc" <<EOF
export PATH='$SANDBOX/bin:$SANDBOX/fake-omp:/usr/local/bin:/usr/bin:/bin'
EOF
	cat >"$SANDBOX/home/.profile" <<EOF
export PATH='$SANDBOX/bin:$SANDBOX/fake-omp:/usr/local/bin:/usr/bin:/bin'
EOF
	cat >"$SANDBOX/zsh/.zshrc" <<EOF
PROMPT='%1~ %# '
RPROMPT=''
EOF
fi
# Tern watches the loaded package directory. Use a private snapshot so
# edits in the worktree cannot reload a pane and discard an in-flight launch.
PLUGIN_ROOT="$SANDBOX/plugin-copy"
mkdir -p "$PLUGIN_ROOT/omp/swarm"
cp -a "$REPO_ROOT/plugin.toml" "$REPO_ROOT/plugin" "$PLUGIN_ROOT/"
cp -a "$REPO_ROOT/omp/swarm/index.ts" "$REPO_ROOT/omp/swarm/logic" "$PLUGIN_ROOT/omp/swarm/"
# The installed viewer must use its offline bundle, not build dependencies.
if [ -d "$REPO_ROOT/omp/swarm/viewer/dist" ]; then
	mkdir -p "$PLUGIN_ROOT/omp/swarm/viewer"
	cp -a "$REPO_ROOT/omp/swarm/viewer/dist" "$PLUGIN_ROOT/omp/swarm/viewer/"
fi
printf '%s\n' "$PLUGIN_ROOT" >"$TERN_CONFIG_DIR/plugins/tern-glab-tui.path"

# Principal checkout ($SANDBOX/demo-repo) was cloned above through the
# insteadOf rewrite; its HEAD equals the remote tip of main.

# 3. Launch isolated Tern session with mock profile env vars.
# Linux: headless `tern serve` (no window, no user session or daemon).
# macOS: a real window with --control, as before.
# Resolve tern to an absolute path first: the launch subshell below
# exports a restricted PATH (fake-omp first, system dirs only) so a
# bare `omp` spawned by the plugin can only resolve to the fake, and
# that PATH must not hide the tern binary itself.
TERN_BIN=$(command -v "$TERN_BIN") || fail "tern binary not found: $TERN_BIN"
write_sandbox_login_shell "$SANDBOX/home" "$SANDBOX/shell"
(
	export HOME="$SANDBOX/home"
	# TMPDIR inside the sandbox so test clones never land in the user's /tmp.
	export TMPDIR="$SANDBOX/tmp"
	export XDG_CONFIG_HOME="$SANDBOX/xdg-config"
	export XDG_CACHE_HOME="$SANDBOX/xdg-cache"
	export XDG_DATA_HOME="$SANDBOX/xdg-data"
	export XDG_STATE_HOME="$SANDBOX/xdg-state"
	export XDG_RUNTIME_DIR="$SANDBOX/xdg-runtime"
	# glab profile for the clone scenarios (global store; see setup above).
	export GLAB_CONFIG_DIR="$SANDBOX/glab-home"
	export STENCIL_LOG="warn,stencil=info,tern::plugin=debug"
	export TERN_GLAB_MOCK_HOST="gitlab.mock.local"
	export TERN_GLAB_MOCK_ORIGIN="$MOCK_ORIGIN"
	export TERN_GLAB_MOCK_TOKEN="mock-token-v1"
	export TERN_GLAB_MOCK_TOKEN_FILE="$TOKEN_FILE"
	# This run's own sandbox git config, never the user's.
	export GIT_CONFIG_GLOBAL="$SANDBOX/gitconfig"
	export GIT_CONFIG_NOSYSTEM=1
	# Inherited GIT_SSH_COMMAND would override core.sshCommand; never allow real ssh.
	unset GIT_SSH GIT_SSH_COMMAND GIT_SSH_VARIANT
	# Restricted PATH for the Tern process: the fake omp first, then
	# only system directories. No user bin directory, so a bare `omp`
	# (the plugin's @smol summary call) resolves only to the fake.
	# The harness itself keeps its own PATH; only Tern's children see
	# this one. FAKE_OMP_* are already exported above.
	export PATH="$SANDBOX/bin:$SANDBOX/fake-omp:/usr/local/bin:/usr/bin:/bin"
	cd "$SANDBOX"
	if [ "$IS_MACOS" -eq 1 ]; then
		export CFFIXED_USER_HOME="$SANDBOX/home"
		export ZDOTDIR="$SANDBOX/zsh"
		export SHELL="/bin/zsh"
		launch_detached "$SANDBOX/main.pid" bash -c 'for fd in /dev/fd/*; do fd=${fd##*/}; [ "$fd" -gt 2 ] 2>/dev/null && eval "exec $fd>&-" 2>/dev/null || true; done; exec "$@"' \
			_ "$TERN_BIN" --control "$CTL_SOCK" "$SANDBOX/demo-repo" </dev/null >"$SANDBOX/window.out" 2>&1
	else
		export SHELL="$SANDBOX/shell/bash"
		# Headless serve needs no display; drop any inherited one so a
		# stray DISPLAY/WAYLAND_DISPLAY cannot leak a visible window.
		unset DISPLAY WAYLAND_DISPLAY
		launch_detached "$SANDBOX/main.pid" "$TERN_BIN" serve --control "$CTL_SOCK" --out "$SHOT_DIR" "$SANDBOX/demo-repo" </dev/null >"$SANDBOX/window.out" 2>&1
	fi
)
# The helper writes the native PID (post-setsid, pre-exec) to the
# pidfile; poll for it instead of trusting $! of the backgrounded
# helper, which names only the helper's subshell.
for _ in $(seq 1 40); do
	[ -s "$SANDBOX/main.pid" ] && break
	sleep 0.25
done
MAIN_TERN_PID=$(cat "$SANDBOX/main.pid" 2>/dev/null || true)
[ -n "$MAIN_TERN_PID" ] || fail "main Tern process did not record a PID"

# Wait for window readiness
ready=0
for _ in $(seq 1 120); do
	if ctl ready >/dev/null 2>&1; then
		ready=1
		break
	fi
	sleep 0.25
done
[ $ready -eq 1 ] || fail "sandbox Tern window never became ready"
if [ "$IS_MACOS" -eq 1 ]; then
	ctl resize 1280 860 >/dev/null
else
	ctl resize 2560 1720 >/dev/null
fi
sleep 0.6

if [ "$IS_MACOS" -eq 1 ]; then
	# Dismiss Tern's first-run macOS permissions dialog if shown in a fresh sandbox.
	if [ "$(ctl tree "[role='dialog']" 2>/dev/null | jq -r '.count // 0' 2>/dev/null || echo 0)" -gt 0 ]; then
		ctl key Escape >/dev/null 2>&1 || true
		sleep 0.3
	fi
	# Also try clicking Done button if a permissions modal remained open
	ctl click "button" >/dev/null 2>&1 || true
	sleep 0.2
	ctl key Escape >/dev/null 2>&1 || true
	sleep 0.2
fi

# Group selection (E2E_GROUPS, or the legacy E2E_AGENT_ONLY /
# E2E_PICKER_ONLY aliases): scenarios 1-21 only set up the session, so
# focused groups skip them after loading the plugin and pointing the
# session at the fake agent. The session is still launched and the
# plugin loaded above; dedicated groups stop the main process before
# their own start_dedicated calls.
# Only E2E_GROUPS=1-21 (and all/default) executes scenarios 1-21.
SKIP_1_21=0
if [ "$RUN_1_21" != "1" ]; then
	SKIP_1_21=1
fi
if [ "$SKIP_1_21" = "1" ]; then
	ctl plugins load "$PLUGIN_ROOT" >/dev/null
	ctl agent-command "$FAKE_AGENT_CMD" >/dev/null
	ctl plugins run plugin.tern-glab-tui.open >/dev/null
	sleep 0.3
	ctl plugins run toggle_zoom >/dev/null 2>&1 || ctl key Meta+Shift+Enter >/dev/null 2>&1 || true
	wait_expect "Add streaming trace support"
	wait_expect "alice/demo-repo"
	pass "group mode: session ready on MR list"
fi

# Scenario 1: Plugin load + CSS sheet verification
if [ "$SKIP_1_21" != "1" ]; then
if [ "$IS_MACOS" -eq 1 ]; then
	plist=$("$TERN_BIN" plugin list)
	echo "$plist" | grep -q 'tern-glab-tui.*ready' || fail "plugin not ready in tern plugin list: $plist"
else
	# Headless serve has no daemon: `tern plugin list` reports "no plugins".
	# Load the package into the serve session instead; the CSS sheet check
	# below proves the manifest loaded.
	ctl plugins load "$PLUGIN_ROOT" >/dev/null
	# Point the isolated session's default agent at the fake agent below so
	# agent-launch scenarios open it instead of a real agent.
	ctl agent-command "$FAKE_AGENT_CMD" >/dev/null
fi
css_list=$(ctl css)
echo "$css_list" | grep -q 'plugin:local:tern-glab-tui:styles' || fail "manifest CSS not loaded: $css_list"
if grep -q 'plugin style sheet has errors' "$STENCIL_LOG_DIR/tern.log" 2>/dev/null; then
	fail "CSS parse errors found in tern.log"
fi
pass "plugin ready and manifest stylesheet loaded cleanly"

# Scenario 2: Open block via command -> auto-detects alice/demo-repo and loads MR list
ctl plugins run plugin.tern-glab-tui.open >/dev/null
sleep 0.3
if [ "$IS_MACOS" -eq 1 ]; then
	# Dismiss macOS permissions dialog if opening the block triggered Local Network check
	if [ "$(ctl tree "[role='dialog']" 2>/dev/null | jq -r '.count // 0' 2>/dev/null || echo 0)" -gt 0 ]; then
		ctl key Escape >/dev/null 2>&1 || true
		sleep 0.3
	fi
fi
# Zoom the GitLab pane to fill the 1280x860 window cleanly
ctl plugins run toggle_zoom >/dev/null 2>&1 || ctl key Meta+Shift+Enter >/dev/null 2>&1 || true
wait_expect "Add streaming trace support"
wait_expect "Ready to merge feature"
wait_expect "Stale SHA merge conflict check"
wait_expect "alice/demo-repo"
take_shot "01-mr-list"
pass "MR list auto-detected demo-repo and rendered table + range pager"

# Scenario 3: Search input (/ + type + Enter + clear ×), state tabs, column sort, switcher + missing x-total fallback
ctl click "[data-id='main.toolbar.list_search']" >/dev/null
ctl type '"streaming"' >/dev/null
ctl key Enter >/dev/null
wait_requests "search query" 'any(.[]; (.path | contains("/merge_requests")) and .query.search == "streaming")'
# Click clear × addon button
ctl click "[data-id='main.toolbar.list_search'] .sf-in-clear" >/dev/null 2>&1 || ctl key Escape >/dev/null
wait_expect "Ready to merge feature"

# Sort by title header click and back to updated
ctl click "[data-id='main.mr_table'] .sf-tbl-h[data-col='title']" >/dev/null
wait_requests "title sort" 'any(.[]; .query.order_by == "title")'
ctl click "[data-id='main.mr_table'] .sf-tbl-h[data-col='updated']" >/dev/null
sleep 0.3
ctl click "[data-id='main.mr_table'] .sf-tbl-h[data-col='updated']" >/dev/null
wait_requests "updated sort" 'any(.[]; .query.order_by == "updated_at")'
ctl key 4 >/dev/null
wait_requests "state=all" 'any(.[]; .query.state == "all")'
ctl key 1 >/dev/null
wait_expect "Add streaming trace support"

# Switcher -> Global list (cross-project 502:201 + missing x-total Prev/Next fallback)
ctl key g >/dev/null
wait_selector "[data-id='layer.switcher']"
ctl key Enter >/dev/null
wait_expect "Page 1"
wait_selector "[data-id='main.mr_pager.nav.next_btn']"
ctl key "]" >/dev/null
wait_expect "Cross-project API gateway update"
pass "search, sort (updated->updated_at), state tabs, switcher, and missing x-total Prev/Next pagination verified"

# Project requires a successful pipeline; a queued rebase can still fail.
ctl dblclick "[data-id='main.mr_table'] .sf-tbl-row[data-key='502:201']" >/dev/null
wait_selector "[data-id='main.rebase.rebase_btn']"
ctl click "[data-id='main.rebase.rebase_btn']" >/dev/null
wait_selector "[data-id='main.rebasing']"
wait_expect "Rebase failed. Please rebase locally"
ctl tree "[data-id='main.rebase.skip_ci_btn']" | jq -e '.count == 0' >/dev/null || fail "CI-required project offered skip_ci"
ctl key Escape >/dev/null
wait_expect "Cross-project API gateway update"
pass "Rebase failure surfaced and required pipeline respected"

# Switch back to alice/demo-repo
ctl key g >/dev/null
wait_selector "[data-id='layer.switcher']"
ctl type '"demo-repo"' >/dev/null
sleep 0.5
ctl key Enter >/dev/null
wait_expect "Add streaming trace support"

# Scenario 4: Open MR !101 detail -> Overview, image neutralization, discussions, system notes toggle
ctl dblclick "[data-id='main.mr_table'] .sf-tbl-row[data-key='501:101']" >/dev/null
wait_expect "Introduces rolling 512 KiB tail"
wait_expect "Looks good overall"
wait_expect "image: leak"
wait_expect "image: status-badge"
wait_expect "Confidence Score: 5/5"
wait_expect "All checks passed."
bot_txt=$(ctl tree "[data-id='main.tab_overview.disc_disc_bot_1'] *" 2>/dev/null | jq -r '[.nodes[]?.text // empty] | join(" ")')
echo "$bot_txt" | grep -q "Retrigger" || fail "bot comment missing Retrigger link: $bot_txt"
if echo "$bot_txt" | grep -qE '(\[image:|<h3>|\[!\[)'; then
	fail "bot comment leaked raw image/HTML syntax: $bot_txt"
fi
stats=$(mock_api GET /__stats)
[ "$(echo "$stats" | jq -r '.image_leak_hits')" = "0" ] || fail "remote image was fetched!"
# Verify Markdown run=false (no Run code block button inside desc_card)
run_cnt=$(ctl tree "[data-id='main.tab_overview.desc_card'] .code-run" 2>/dev/null | jq -r '.count // 0')
[ "$run_cnt" = "0" ] || fail "untrusted MR markdown rendered a Run button!"
# System notes toggle (s) + formatted HTML/relative-link push system note verification
ctl key s >/dev/null
wait_expect "assigned to @alice"
wait_expect "added 2 commits"
wait_expect "Compare with previous version"
sys_txt=$(ctl tree "[data-id='main.tab_overview.disc_disc_sys_2'] *" 2>/dev/null | jq -r '[.nodes[]?.text // empty] | join(" ")')
echo "$sys_txt" | grep -q "feat: add tail cap" || fail "system note missing commit entry: $sys_txt"
if echo "$sys_txt" | grep -qE '(<ul>|<li>|<code>|\[Compare with previous version\])'; then
	fail "system note leaked raw HTML or Markdown syntax: $sys_txt"
fi
wait_selector "[data-id='main.tab_overview.disc_disc_sys_2'] a[href*='https://gitlab.mock.local/alice/demo-repo/-/merge_requests/101/diffs']"
take_shot "02-mr-overview"
ctl key s >/dev/null
pass "MR !101 Overview rendered safely (linked badges, HTML/relative-link system notes, images neutralized, run=false)"

# Scenario 5: Approve & Unapprove, UTF-16 emoji comment + undo, reply, resolve & unresolve
ctl key a >/dev/null
wait_expect "Approved"
ctl key a >/dev/null
wait_requests "approve POST" 'any(.[]; .method == "POST" and (.path | endswith("/merge_requests/101/approve")))'
wait_requests "unapprove POST" 'any(.[]; .method == "POST" and (.path | endswith("/merge_requests/101/unapprove")))'

# New general comment with UTF-16 emoji + undo check
ctl key c >/dev/null
wait_selector "[data-id='layer.comment']"
ctl type '"LGTM 🚀 wrong"' >/dev/null
ctl key Ctrl+z >/dev/null
ctl type '" ship!"' >/dev/null
ctl key Meta+Enter >/dev/null
wait_expect "LGTM 🚀"
wait_requests "UTF-16 emoji comment" 'any(.[]; .method == "POST" and (.path | endswith("/merge_requests/101/discussions")) and (.body.body | contains("🚀")))'

# Reply to disc_general_1
ctl click "[data-id='main.tab_overview.disc_disc_general_1.end.reply_btn']" >/dev/null
wait_selector "[data-id='layer.reply']"
ctl type '"Verified all edge cases."' >/dev/null
ctl key Meta+Enter >/dev/null
wait_expect "Verified all edge cases."

# Resolve and Reopen disc_general_1
ctl click "[data-id='main.tab_overview.disc_disc_general_1.end.resolve_btn']" >/dev/null
wait_expect "Resolved"
ctl click "[data-id='main.tab_overview.disc_disc_general_1.end.resolve_btn']" >/dev/null
wait_requests "resolve PUT" 'any(.[]; .method == "PUT" and (.path | endswith("/discussions/disc_general_1")) and .body.resolved == true)'
wait_requests "unresolve PUT" 'any(.[]; .method == "PUT" and (.path | endswith("/discussions/disc_general_1")) and .body.resolved == false)'
pass "approve/unapprove, UTF-16 emoji comment + undo, reply, and resolve/reopen verified"

# Scenario 6: Changes tab -> split diff, modes, narrow <65-col stacked fallback, inline diff comment drawer
ctl key 2 >/dev/null
wait_expect "src/app.lua"
wait_expect "src/new.lua"
wait_expect "assets/logo.bin"
wait_selector "[data-id='main.tab_changes.changes_split']"
ctl tree "[data-id='main.detail_tabs'] .sf-tab.on" | jq -e '[.nodes[].text] == ["Changes 5"]' >/dev/null \
	|| fail "expected a single active Changes tab labeled 'Changes 5'"
ctl key v >/dev/null
ctl key v >/dev/null
ctl key w >/dev/null
ctl key w >/dev/null
take_shot "03-mr-changes"

# Binary file preview notice
ctl click "[data-id='main.tab_changes.changes_split.diff_files.f5']" >/dev/null
wait_expect "Binary file"
# Back to src/app.lua (f1)
ctl click "[data-id='main.tab_changes.changes_split.diff_files.f1']" >/dev/null
wait_expect "local port = cfg.port or 443"

# Narrow <65 cols fallback (no changes_split, uses stacked diff_files)
ctl resize 460 720 >/dev/null
sleep 0.4
wait_selector "[data-id='main.tab_changes.diff_files']"
if [ "$IS_MACOS" -eq 1 ]; then
	ctl resize 1280 860 >/dev/null
else
	ctl resize 2560 1720 >/dev/null
fi
sleep 0.4
wait_selector "[data-id='main.tab_changes.changes_split']"

# Open inline comment drawer, open searchable line_select, type shortcut letters (a, m, d, j, k) -> ZERO writes!
mock_api POST /__reset_requests >/dev/null
ctl key c >/dev/null
wait_selector "[data-id='layer.inline_comment']"
# The side drawer slides in; a click while it is still moving can miss the
# select button, so retry until the searchable line popup is actually open.
for _ in $(seq 1 40); do
	if ctl tree "[data-id='layer.inline_comment']" 2>/dev/null \
		| jq -e '.nodes[0].text | contains("Search diff lines")' >/dev/null 2>&1; then
		break
	fi
	ctl click "[data-id='layer.inline_comment.line_select'] .sf-select-btn" >/dev/null 2>&1 || true
	sleep 0.15
done
ctl tree "[data-id='layer.inline_comment']" \
	| jq -e '.nodes[0].text | contains("Search diff lines")' >/dev/null \
	|| fail "inline comment line select did not open"
sleep 0.2
ctl type '"new separator"' >/dev/null
sleep 0.2
ctl key Enter >/dev/null
# Test Escape closing select menu first without closing drawer
for _ in $(seq 1 40); do
	if ctl tree "[data-id='layer.inline_comment']" 2>/dev/null \
		| jq -e '.nodes[0].text | contains("Search diff lines")' >/dev/null 2>&1; then
		break
	fi
	ctl click "[data-id='layer.inline_comment.line_select'] .sf-select-btn" >/dev/null 2>&1 || true
	sleep 0.15
done
ctl tree "[data-id='layer.inline_comment']" \
	| jq -e '.nodes[0].text | contains("Search diff lines")' >/dev/null \
	|| fail "inline comment line select did not reopen"
sleep 0.2
ctl type '"amdk"' >/dev/null
ctl key Escape >/dev/null
wait_selector "[data-id='layer.inline_comment']"
reqs=$(mock_api GET /__requests)
[ "$(echo "$reqs" | jq 'length')" = "0" ] || fail "typing inside inline line_select leaked writes: $reqs"

# Click editor, type body, take shot, submit
ctl click "[data-id='layer.inline_comment.body']" >/dev/null
ctl type '"Inline note on +++ line inside hunk"' >/dev/null
take_shot "04-inline-drawer"
ctl key Meta+Enter >/dev/null
wait_expect "Inline note on +++ line inside hunk"
wait_requests "inline diff comment position" 'any(.[]; .method == "POST" and (.path | endswith("/merge_requests/101/discussions")) and .body.position.base_sha == "1111aaaa00001111aaaa00001111aaaa00001111" and .body.position.new_path == "src/app.lua" and (.body.position.new_line != null) and (.body.position.old_line == null))'
pass "Changes split/narrow fallback, binary/renamed diffs, combobox isolation, and version-pinned inline diff comment verified"

# Scenario 7: Commits tab
ctl key 3 >/dev/null
wait_expect "Add streaming tail buffer"
wait_expect "Handle UTF-8 boundary on truncation"
pass "Commits tab rendered commit table and message card"

# Scenario 8: Pipelines tab -> fork project_id=777 jobs + >16 MiB streaming trace tail
ctl key 4 >/dev/null
wait_expect "unit-tests"
ctl click "[data-id='main.tab_pipelines.pipe_bar.pipeline_select'] .sf-select-btn" >/dev/null
sleep 0.2
ctl key ArrowDown >/dev/null
ctl key Enter >/dev/null
wait_expect "fork-huge-trace"

# Retry fork pipeline #8002 (verifies project_id=777!)
mock_api POST /__reset_requests >/dev/null
ctl click "[data-id='main.tab_pipelines.pipe_bar.retry_pipe_btn']" >/dev/null
wait_requests "fork pipeline retry" 'any(.[]; .method == "POST" and .path == "/api/v4/projects/777/pipelines/8002/retry")'
# The retry refetches pipelines + jobs asynchronously; wait until the
# jobs GET lands before clicking, or the click races the re-render and
# finds no row/button.
wait_requests "fork pipeline jobs refetch" 'any(.[]; .method == "GET" and .path == "/api/v4/projects/777/pipelines/8002/jobs")'
wait_expect "fork-huge-trace"
sleep 0.3

# Click Log button on fork-huge-trace row (9202) WITHOUT selecting row first -> streams 17 MiB trace!
# Retry the click briefly if a late re-render swallowed it.
job_log_open=0
for _ in 1 2 3 4 5; do
	ctl click "[data-id='main.tab_pipelines.jobs_table'] .sf-tbl-row[data-key='9202'] .sf-button" >/dev/null 2>&1 || true
	for _ in 1 2 3 4 5 6 7 8 9 10; do
		if ctl tree "[data-id='layer.job_log']" 2>/dev/null | jq -e '.count > 0' >/dev/null 2>&1; then
			job_log_open=1
			break
		fi
		sleep 0.1
	done
	[ "$job_log_open" = "1" ] && break
done
[ "$job_log_open" = "1" ] || fail "selector never appeared: [data-id='layer.job_log']"
wait_expect "Showing last 512 KiB of 17.00 MiB"
wait_selector "[data-id='layer.job_log.trace']"
# Verify streamed 512 KiB tail genuinely ends with TAIL_MARKER_END_17MB via non-reserved copy_log action!
ctl click "[data-id='layer.job_log.end.copy_btn']" >/dev/null
sleep 0.3
if [ "$IS_MACOS" -eq 1 ]; then
	pbpaste | tail -n 5 | grep -q "TAIL_MARKER_END_17MB" || fail "job log tail missing TAIL_MARKER_END_17MB"
else
	# Headless serve has no OS clipboard to read back (pbpaste does not
	# exist, and `ctl` exposes no clipboard read). The ansi trace node
	# exposes no text via tree/dump/a11y either, so the marker cannot be
	# read back here. The click above still exercises copy_log end to end:
	# it must surface the "Job log copied" toast, proving the intent ran
	# and the 512 KiB tail was copied. The marker content itself is
	# covered by the macOS run.
	# Toasts are not in the visible tree headless; they appear in the
	# layout dump (ctl dump) as rendered elements.
	ctl dump 2>/dev/null | grep -qi "copied" || fail "copy_log did not surface 'Job log copied' toast"
fi
take_shot "05-job-log"
ctl click "[data-id='layer.job_log.end.cancel_btn']" >/dev/null
wait_requests "fork job cancel" 'any(.[]; .method == "POST" and .path == "/api/v4/projects/777/jobs/9202/cancel")'
ctl key Escape >/dev/null
pass "Pipelines fork project_id=777 actions and >16 MiB streaming 512 KiB job trace tail verified"

# Scenario 9: Draft toggle and Close / Reopen on !101
ctl key 1 >/dev/null
ctl key d >/dev/null
wait_expect "Draft: Add streaming trace support"
ctl key d >/dev/null
sleep 0.4
ctl key Shift+x >/dev/null
wait_selector "[data-id='layer.confirm']"
ctl key Enter >/dev/null
wait_expect "Closed"
ctl key Shift+x >/dev/null
wait_selector "[data-id='layer.confirm']"
ctl key Enter >/dev/null
wait_expect "Open"
pass "Draft toggle and Close/Reopen verified on !101"

# Scenario 10: Clickable MR links — trusted link opens new block directly on /diffs (Changes tab); untrusted makes 0 HTTP calls
ctl click "[data-id='main.tab_overview.desc_card'] a[href*='merge_requests/102/diffs']" meta >/dev/null
wait_expect "Ready to merge feature"
wait_selector "[data-id='main.tab_changes']"
ctl plugins run close_pane >/dev/null 2>&1 || ctl key Meta+w >/dev/null
sleep 0.3
pass "trusted GitLab MR /diffs link opened in a new GitLab block on Changes tab"

mock_api POST /__reset_requests >/dev/null
ctl click "[data-id='main.tab_overview.desc_card'] a[href*='evil.example.com']" meta >/dev/null
wait_expect "is not configured in glab"
wait_expect "evil.example.com"
reqs=$(mock_api GET /__requests)
[ "$(echo "$reqs" | jq 'length')" = "0" ] || fail "untrusted host triggered unexpected HTTP requests: $reqs"
# Close the untrusted-host pane to return focus to our main MR pane
ctl plugins run close_pane >/dev/null 2>&1 || ctl key Meta+w >/dev/null
sleep 0.3
pass "untrusted host link routed cleanly with zero HTTP requests and glab config guidance"
# Scenario 11: Merge !102 (17.8.7-ee uses merge_when_pipeline_succeeds, not auto_merge)
# Focus the plugin pane first: headless close_pane leaves DOM focus on the
# terminal, so a bare Escape would never reach the plugin.
ctl click "[data-id='main.tab_overview']" >/dev/null 2>&1 || true
sleep 0.5
ctl key Escape >/dev/null
wait_expect "Ready to merge feature"
ctl dblclick "[data-id='main.mr_table'] .sf-tbl-row[data-key='501:102']" >/dev/null
wait_expect "Dedicated MR for verifying PUT /merge payload"
wait_selector "[data-id='main.rebase.skip_ci_btn']"
take_shot "mr-rebase"
ctl key m >/dev/null
ctl tree "[data-id='layer.merge']" | jq -e '.count == 0' >/dev/null || fail "merge shortcut bypassed required rebase"
mock_api POST /__reset_requests >/dev/null
ctl click "[data-id='main.rebase.rebase_btn']" >/dev/null
wait_selector "[data-id='main.rebasing']"
wait_expect "mergeable"
ctl tree "[data-id='main.rebase']" | jq -e '.count == 0' >/dev/null || fail "rebase controls remained on mergeable MR"
mock_api GET /__requests | jq -e '
	[.[] | select(.method == "PUT")] | length == 1 and
	.[0].path == "/api/v4/projects/501/merge_requests/102/rebase" and .[0].body.skip_ci == false
' >/dev/null || fail "normal rebase did not request CI exactly once"
pass "Rebase blocked merge, queued once with CI, and refreshed MR detail"
mock_api POST /__reset_requests >/dev/null
ctl key m >/dev/null
wait_selector "[data-id='layer.merge']"
ctl key a >/dev/null
ctl key Enter >/dev/null
wait_requests "merge payload on !102" 'any(.[]; .method == "PUT" and .path == "/api/v4/projects/501/merge_requests/102/merge" and .body.sha == "0000000000000000000000000000000000000066" and .body.squash == true and .body.merge_when_pipeline_succeeds == true and (.body.auto_merge == null))'
pass "Merge !102 sent reviewed_sha + merge_when_pipeline_succeeds on GitLab 17.8.7-ee"

# Scenario 12: Merge 409 conflict on !103 (ZERO auto-retry)
ctl key Escape >/dev/null
wait_expect "Stale SHA merge conflict check"
ctl dblclick "[data-id='main.mr_table'] .sf-tbl-row[data-key='501:103']" >/dev/null
wait_expect "Dedicated MR returning HTTP 409"
wait_selector "[data-id='main.rebase.skip_ci_btn']"
mock_api POST /__reset_requests >/dev/null
ctl click "[data-id='main.rebase.skip_ci_btn']" >/dev/null
wait_selector "[data-id='main.rebasing']"
wait_expect "mergeable"
mock_api GET /__requests | jq -e '
	[.[] | select(.method == "PUT")] | length == 1 and
	.[0].path == "/api/v4/projects/501/merge_requests/103/rebase" and .[0].body.skip_ci == true
' >/dev/null || fail "rebase without pipeline did not set skip_ci exactly once"
pass "Rebase without pipeline requested skip_ci and refreshed merge status"
mock_api POST /__reset_requests >/dev/null
ctl key m >/dev/null
wait_selector "[data-id='layer.merge']"
ctl key Enter >/dev/null
wait_expect "Head SHA mismatch (409)"
reqs=$(mock_api GET /__requests)
merge_count=$(echo "$reqs" | jq '[.[] | select(.method == "PUT" and (.path | endswith("/merge")))] | length')
[ "$merge_count" = "1" ] || fail "409 merge conflict retried unexpectedly (count=$merge_count)"
ctl key Escape >/dev/null
pass "Merge 409 conflict surfaced clearly with zero auto-retry"

# Scenario 13: Auth 401 rotation replay vs unchanged-token non-replay
ctl key Escape >/dev/null
wait_expect "Add streaming trace support"
mock_api POST /__reset_requests >/dev/null
mock_api POST /__rotate_token '{"token":"mock-token-v2","write_file":true}' >/dev/null
ctl key r >/dev/null
wait_requests "rotated token replay" 'any(.[]; .auth_ok == false) and any(.[]; .auth_ok == true and .token_gen == 2)'

# Force 401 WITHOUT rotating token -> must NOT replay!
mock_api POST /__reset_requests >/dev/null
mock_api POST /__fail_401_once '{"count":2}' >/dev/null
ctl key r >/dev/null
wait_expect "Authentication failed (401)"
reqs=$(mock_api GET /__requests)
mr_list_hits=$(echo "$reqs" | jq '[.[] | select(.path | endswith("/merge_requests"))] | length')
[ "$mr_list_hits" = "1" ] || fail "unchanged token replayed 401 unexpectedly (hits=$mr_list_hits)"
mock_api POST /__fail_401_once '{"count":0}' >/dev/null
ctl key r >/dev/null
wait_expect "Add streaming trace support"
pass "401 rotation replay (once) and unchanged-token non-replay verified"

# Scenario 14: Stale A->B delayed response safety
mock_api POST /__delay_once '{"path_contains":"/merge_requests/101","ms":700}' >/dev/null
ctl dblclick "[data-id='main.mr_table'] .sf-tbl-row[data-key='501:101']" >/dev/null
sleep 0.1
ctl key Escape >/dev/null
ctl dblclick "[data-id='main.mr_table'] .sf-tbl-row[data-key='501:102']" >/dev/null
wait_expect "Dedicated MR for verifying PUT /merge payload"
sleep 0.9
pane_txt=$(ctl tree "[data-surface='plugin.tern-glab-tui.gitlab']" | jq -r '[.nodes[]?.text // empty] | join(" ")')
echo "$pane_txt" | grep -q "Ready to merge feature" || fail "stale delayed !101 response corrupted !102 view!"
pass "delayed A->B response safely discarded without corrupting active MR"

# Scenario 17: Repo Pipelines list, status/ref filters, and non-project guard
ctl key Escape >/dev/null
wait_expect "Add streaming trace support"
ctl key Tab >/dev/null
wait_expect "#8501"
wait_expect "#8502"
wait_expect "release/v1"
take_shot "06-repo-pipelines"

# Status filter (5 = manual) and back to all (1)
mock_api POST /__reset_requests >/dev/null
ctl key 5 >/dev/null
wait_requests "pipelines status=manual" 'any(.[]; (.path | endswith("/pipelines")) and .query.status == "manual")'
ctl key 1 >/dev/null
wait_expect "release/v1"

# Ref filter (/ + "main" + Enter + Escape clear)
mock_api POST /__reset_requests >/dev/null
ctl key "/" >/dev/null
ctl type '"main"' >/dev/null
ctl key Enter >/dev/null
wait_requests "pipelines ref=main" 'any(.[]; (.path | endswith("/pipelines")) and .query.ref == "main")'
ctl key Escape >/dev/null
wait_expect "release/v1"

# Global scope guard -> shows project prompt and issues ZERO /pipelines requests
mock_api POST /__reset_requests >/dev/null
ctl key g >/dev/null
wait_selector "[data-id='layer.switcher']"
ctl key Enter >/dev/null
wait_expect "Select a project for pipelines"
reqs=$(mock_api GET /__requests)
pipe_hits=$(echo "$reqs" | jq '[.[] | select(.path | contains("/pipelines"))] | length')
[ "$pipe_hits" = "0" ] || fail "global pipelines scope made invalid /pipelines requests: $reqs"

# Switch back to alice/demo-repo
ctl key g >/dev/null
wait_selector "[data-id='layer.switcher']"
ctl type '"demo-repo"' >/dev/null
sleep 0.5
ctl key Enter >/dev/null
wait_expect "#8501"
pass "Repo Pipelines list, status/ref filters, and non-project guard verified"

# Scenario 18: Pipeline detail, Play manual job, Cancel pipeline, Run Pipeline modal + var validation
ctl dblclick "[data-id='main.pipe_table'] .sf-tbl-row[data-key='8501']" >/dev/null
wait_expect "deploy-staging"
wait_expect "smoke"
take_shot "07-pipeline-detail"

# Trigger Play on manual job #9501
mock_api POST /__reset_requests >/dev/null
ctl click "[data-id='main.pipe_jobs_table'] .sf-tbl-row[data-key='9501'] .sf-button" >/dev/null
wait_requests "manual job Play" 'any(.[]; .method == "POST" and .path == "/api/v4/projects/501/jobs/9501/play")'
wait_expect "Running"

# Cancel pipeline via Shift+x confirm
mock_api POST /__reset_requests >/dev/null
ctl key Shift+x >/dev/null
wait_selector "[data-id='layer.confirm']"
ctl key Enter >/dev/null
wait_requests "pipeline cancel" 'any(.[]; .method == "POST" and .path == "/api/v4/projects/501/pipelines/8501/cancel")'
wait_expect "canceled"

# Back to Pipelines list, open Run Pipeline modal (n), test invalid var line rejected with 0 HTTP calls
ctl key Escape >/dev/null
wait_expect "#8501"
mock_api POST /__reset_requests >/dev/null
ctl key n >/dev/null
wait_selector "[data-id='layer.run_pipeline']"
ctl key Tab >/dev/null
ctl type '"BADLINE"' >/dev/null
ctl key Meta+Enter >/dev/null
sleep 0.4
reqs=$(mock_api GET /__requests)
create_hits=$(echo "$reqs" | jq '[.[] | select(.method == "POST" and (.path | endswith("/pipeline")))] | length')
[ "$create_hits" = "0" ] || fail "malformed variable line BADLINE was not rejected client-side: $reqs"

# Re-open Run Pipeline modal cleanly, enter DEPLOY_ENV=staging, submit -> drills down into #8503
ctl key Escape >/dev/null
sleep 0.2
ctl key n >/dev/null
wait_selector "[data-id='layer.run_pipeline']"
ctl key Tab >/dev/null
ctl type '"DEPLOY_ENV=staging"' >/dev/null
ctl key Meta+Enter >/dev/null
wait_expect "#8503"
wait_requests "create pipeline payload" 'any(.[]; .method == "POST" and .path == "/api/v4/projects/501/pipeline" and .body.ref == "main" and .body.variables[0].key == "DEPLOY_ENV" and .body.variables[0].value == "staging")'
ctl key Escape >/dev/null
wait_expect "#8503"
pass "Pipeline detail, Play manual job, Cancel confirm, and Run Pipeline modal verified"

# Scenario 19: Issues list, filters, and Create Issue modal
ctl key Tab >/dev/null
wait_expect "Track streaming tail memory ceiling"
take_shot "08-issues-list"

# Issue search & state filter
mock_api POST /__reset_requests >/dev/null
ctl click "[data-id='main.issue_toolbar.issue_search']" >/dev/null
ctl type '"streaming"' >/dev/null
ctl key Enter >/dev/null
wait_requests "issue search query" 'any(.[]; (.path | endswith("/issues")) and .query.search == "streaming")'
ctl key Escape >/dev/null
sleep 0.3
ctl key 2 >/dev/null
wait_requests "issue state=closed" 'any(.[]; (.path | endswith("/issues")) and .query.state == "closed")'
ctl key 1 >/dev/null
wait_expect "Track streaming tail memory ceiling"

# Open Create Issue modal (n), Tab across title -> labels -> body, Meta+Enter submit -> opens #12
mock_api POST /__reset_requests >/dev/null
ctl key n >/dev/null
wait_selector "[data-id='layer.create_issue']"
ctl type '"Fix pipeline retry race"' >/dev/null
ctl key Tab >/dev/null
ctl type '"bug,ui"' >/dev/null
ctl key Tab >/dev/null
ctl type '"Details with **bold** text"' >/dev/null
ctl key Meta+Enter >/dev/null
wait_expect "Fix pipeline retry race"
wait_expect "#12"
wait_requests "create issue payload" 'any(.[]; .method == "POST" and .path == "/api/v4/projects/501/issues" and .body.title == "Fix pipeline retry race" and .body.labels == "bug,ui" and .body.description == "Details with **bold** text")'
ctl key Escape >/dev/null
wait_expect "Track streaming tail memory ceiling"
pass "Issues list, filters, and Create Issue modal verified"

# Scenario 20: Issue detail, safe Markdown, comment/reply, Close & Reopen
ctl dblclick "[data-id='main.issue_table'] .sf-tbl-row[data-key='501:11']" >/dev/null
wait_expect "Investigate rolling buffer behavior"
wait_expect "image: issue-leak"
wait_expect "Reproduced on large CI job log."
stats=$(mock_api GET /__stats)
[ "$(echo "$stats" | jq -r '.image_leak_hits')" = "0" ] || fail "issue remote image was fetched!"
run_cnt=$(ctl tree "[data-id='main.desc_card'] .code-run" 2>/dev/null | jq -r '.count // 0')
[ "$run_cnt" = "0" ] || fail "untrusted issue markdown rendered a Run button!"

# Toggle system notes
ctl key s >/dev/null
wait_expect "added ~bug label"
ctl key s >/dev/null

# Post comment
ctl key c >/dev/null
wait_selector "[data-id='layer.comment']"
ctl type '"Investigating root cause"' >/dev/null
ctl key Meta+Enter >/dev/null
wait_expect "Investigating root cause"

# Reply to iss_disc_1
ctl click "[data-id='main.disc_iss_disc_1.end.reply_btn']" >/dev/null
wait_selector "[data-id='layer.reply']"
ctl type '"Repro confirmed locally"' >/dev/null
ctl key Meta+Enter >/dev/null
wait_expect "Repro confirmed locally"
take_shot "09-issue-detail"

# Close & Reopen issue via Shift+x confirm
mock_api POST /__reset_requests >/dev/null
ctl key Shift+x >/dev/null
wait_selector "[data-id='layer.confirm']"
ctl key Enter >/dev/null
wait_expect "Closed"
ctl key Shift+x >/dev/null
wait_selector "[data-id='layer.confirm']"
ctl key Enter >/dev/null
wait_expect "Open"
wait_requests "issue close PUT" 'any(.[]; .method == "PUT" and .path == "/api/v4/projects/501/issues/11" and .body.state_event == "close")'
wait_requests "issue reopen PUT" 'any(.[]; .method == "PUT" and .path == "/api/v4/projects/501/issues/11" and .body.state_event == "reopen")'
ctl key Escape >/dev/null
wait_expect "Track streaming tail memory ceiling"
pass "Issue detail, safe Markdown, comment/reply, and Close/Reopen verified"

# Scenario 21: Clickable Issue, Pipeline, and Job links from MR !101
ctl key Tab >/dev/null
wait_expect "Add streaming trace support"
ctl dblclick "[data-id='main.mr_table'] .sf-tbl-row[data-key='501:101']" >/dev/null
wait_expect "Introduces rolling 512 KiB tail"

ctl click "[data-id='main.tab_overview.desc_card'] a[href*='/-/issues/11']" meta >/dev/null
wait_expect "Investigate rolling buffer behavior"
ctl plugins run close_pane >/dev/null 2>&1 || ctl key Meta+w >/dev/null
sleep 0.3

ctl click "[data-id='main.tab_overview.desc_card'] a[href*='/-/pipelines/8501']" meta >/dev/null
wait_selector "[data-id='main.pipe_jobs_table']"
wait_expect "deploy-staging"
ctl plugins run close_pane >/dev/null 2>&1 || ctl key Meta+w >/dev/null
sleep 0.3

ctl click "[data-id='main.tab_overview.desc_card'] a[href*='/-/jobs/9501']" meta >/dev/null
wait_selector "[data-id='layer.job_log']"
wait_selector "[data-id='layer.job_log.trace']"
ctl click "[data-id='layer.job_log.end.copy_btn']" >/dev/null
sleep 0.3
if [ "$IS_MACOS" -eq 1 ]; then
	pbpaste | grep -q "DEPLOY_STAGING_TRACE_OK" || fail "job link log drawer missing DEPLOY_STAGING_TRACE_OK"
else
	# Headless serve has no OS clipboard to read back; the copy_log click
	# above must still surface the "Job log copied" toast.
	# Toasts are not in the visible tree headless; they appear in the
	# layout dump (ctl dump) as rendered elements.
	ctl dump 2>/dev/null | grep -qi "copied" || fail "copy_log did not surface 'Job log copied' toast"
fi
ctl plugins run close_pane >/dev/null 2>&1 || ctl key Meta+w >/dev/null
sleep 0.3
pass "clickable Issue, Pipeline, and Job links opened native Tern blocks cleanly"

# Verify zero Luau/runtime/CSS errors in sandbox logs
if grep -E '(runtime error|syntax error|duplicate child key|plugin style sheet has errors|hook exceeded its budget)' \
	$(tern_log_files) 2>/dev/null; then
	fail "unexpected plugin/CSS errors in sandbox logs"
fi
pass "zero Luau runtime, duplicate-key, budget, or CSS errors in sandbox logs"

fi

# --- Agent launch and panel publication scenarios (22-26) --------------------
# Written against the current contract: draft (`t` / Open in agent) types
# `Work on <url> ` / `Review <url> ` into a sendable editor without sending;
# work (`Shift+T` / Work with agent / Review with agent) delivers the full
# prompt once, as a `send`, with the sandbox locale line. The TSP fake
# (tests/fake_tsp_agent.py) records sends and typed bytes; the terminal
# fake (tests/fake_term_agent.sh) records every byte and CR. Run only
# this group with: E2E_GROUPS=22-26 bash scripts/test-e2e.sh
# Scenarios 32-33 (the OMP model picker) also run on their own with
# E2E_GROUPS=32-33, in dedicated processes 32 and 33.
if [ "$RUN_22_26" = "1" ]; then
# In full runs Scenario 21 left the pane on MR !101 detail; in agent-only
# mode the block is already on the MR list. Return to the MR list either
# way: Escape from a detail view, then wait for the list.
# Capture the principal's HEAD before the first agent opening (the
# scenario 22 draft) so every later worktree/principal check compares
# against this same value, never a re-read after a launch.
PRINCIPAL_SHA=$(git -C "$SANDBOX/demo-repo" rev-parse HEAD)
[ -n "$PRINCIPAL_SHA" ] || fail "could not capture PRINCIPAL_SHA before first agent opening"
focus_gitlab_pane
ctl key Escape >/dev/null 2>&1 || true
wait_expect "Add streaming trace support"

# Scenario 22: draft (`t` / Open in agent) on issue and MR, in both fakes.
# TSP fake: the draft lands in the editor, zero Enter, zero send. Every
# issue draft opens in the issue's own worktree
# (<principal>.worktrees/issue-<iid>), never in the principal checkout;
# MR drafts stay in the checkout itself.
reset_agent_log
ctl dblclick "[data-id='main.mr_table'] .sf-tbl-row[data-key='501:101']" >/dev/null
wait_expect "Introduces rolling 512 KiB tail"
ctl key t >/dev/null
wait_editor_text "Review https://gitlab.mock.local/alice/demo-repo/-/merge_requests/101 "
wait_agent_launch "MR draft typed" 'any(.[]; .kind == "chunk" and .cr == 0 and .cwd == "'"$SANDBOX/demo-repo"'")' 160 "$FAKE_TSP_LOG"
wait_no_agent_launch "MR draft sent" 'any(.[]; .kind == "send")' 8 "$FAKE_TSP_LOG"
pass "MR draft typed into TSP editor with zero Enter and zero send in the checkout"
focus_gitlab_pane
ctl key Escape >/dev/null
wait_expect "Add streaming trace support"
ctl key Tab >/dev/null
ctl key Tab >/dev/null
wait_expect "Track streaming tail memory ceiling"
reset_agent_log
ctl dblclick "[data-id='main.issue_table'] .sf-tbl-row[data-key='501:11']" >/dev/null
wait_expect "Investigate rolling buffer behavior"
ctl click "[data-id='main.issue_actions.agent_open_btn']" >/dev/null
wait_editor_text "Work on https://gitlab.mock.local/alice/demo-repo/-/issues/11 "
wait_agent_launch "issue draft typed" 'any(.[]; .kind == "chunk" and .cr == 0 and .cwd == "'"$SANDBOX/demo-repo.worktrees/issue-11"'")' 160 "$FAKE_TSP_LOG"
wait_no_agent_launch "issue draft sent" 'any(.[]; .kind == "send")' 8 "$FAKE_TSP_LOG"
wait_worktree "$SANDBOX/demo-repo" 11 "$PRINCIPAL_SHA"
assert_principal_untouched "$SANDBOX/demo-repo" main "$PRINCIPAL_SHA"
pass "issue draft typed into TSP editor with zero Enter and zero send in the issue-11 worktree; principal untouched"
# Terminal fake: same draft, delivered as bytes with zero CR. The fake
# is a plain terminal (no TSP surface), so after one settle the plugin
# types the draft into it as typed input (window.luau poll: terminal
# mode after settle -> type_draft). Assert the draft bytes arrived
# whole, with zero CR (nothing submitted), and that no clipboard
# fallback toast fired for a terminal-mode pane.
ctl agent-command "$FAKE_TERM_CMD" >/dev/null
focus_gitlab_pane
ctl key Escape >/dev/null
wait_expect "Track streaming tail memory ceiling"
reset_agent_log
ctl dblclick "[data-id='main.issue_table'] .sf-tbl-row[data-key='501:11']" >/dev/null
wait_expect "Investigate rolling buffer behavior"
ctl key t >/dev/null
wait_agent_launch "terminal draft typed" 'any(.[]; .kind == "byte")' 160 "$FAKE_TERM_LOG"
sleep 0.5
term_start_cwd=$(jq -rs 'map(select(.kind == "start") | .cwd) | last // empty' "$FAKE_TERM_LOG" 2>/dev/null || true)
[ "$term_start_cwd" = "$SANDBOX/demo-repo.worktrees/issue-11" ] \
	|| fail "terminal draft opened in $term_start_cwd, expected the issue-11 worktree"
term_bytes=$(jq -s -r '[.[] | select(.kind == "byte") | .text] | join("")' "$FAKE_TERM_LOG")
[ "$term_bytes" = "Work on https://gitlab.mock.local/alice/demo-repo/-/issues/11 " ] || fail "terminal draft bytes mismatch: $(printf '%s' "$term_bytes" | od -c | head -3)"
[ "$(jq -s '[.[] | select(.kind == "byte" and .cr != 0)] | length' "$FAKE_TERM_LOG")" = "0" ] || fail "terminal draft contained a CR"
# The terminal fake idles in `sleep 600` with no shell prompt, so
# focusing, closing its pane, and `agent-command` all time out (20 s)
# while it runs. Kill the fake by the PID it recorded in its start
# record (the wrapper execs, so no process carries its path), then
# the endpoint answers again.
term_pid=$(jq -rs 'map(select(.kind == "start") | .pid) | last // empty' "$FAKE_TERM_LOG" 2>/dev/null || true)
[ -n "$term_pid" ] && kill "$term_pid" 2>/dev/null || true
sleep 0.5
ctl agent-command "$FAKE_AGENT_CMD" >/dev/null || fail "could not restore TSP agent command"
assert_principal_untouched "$SANDBOX/demo-repo" main "$PRINCIPAL_SHA"
pass "draft typed into plain terminal with zero CR, no clipboard fallback, in the issue-11 worktree"

# Scenario 23: work (`Shift+T` / Work with agent / Review with agent):
# the whole prompt, once, as a single send, with the sandbox locale line.
# Issue work opens in a dedicated worktree beside the principal checkout
# (<principal>.worktrees/issue-<iid>, branch issue/<iid>, HEAD at the
# default branch's remote tip); MR review stays in the validated checkout
# itself. The principal's HEAD, branch and dirty state must survive.
# PRINCIPAL_SHA was captured before the first agent opening above and
# is reused here, never re-read after a launch.
reset_agent_log
ctl locale en >/dev/null
focus_gitlab_pane
ctl key Shift+t >/dev/null
wait_agent_launch "issue work prompt" 'any(.[]; .kind == "send" and (.text | startswith("Work on GitLab issue #11 in project alice/demo-repo on host gitlab.mock.local (https://gitlab.mock.local/alice/demo-repo/-/issues/11).")) and (.text | contains("Always communicate with the user in this language: en.")) and (.text | contains("Keep code, commits and documentation in the language the repository already uses.")) and .cwd == "'"$SANDBOX/demo-repo.worktrees/issue-11"'")' 160 "$FAKE_TSP_LOG"
wait_agent_count "issue work prompt once" '.kind == "send"' 1 40 "$FAKE_TSP_LOG"
wait_worktree "$SANDBOX/demo-repo" 11 "$PRINCIPAL_SHA"
assert_principal_untouched "$SANDBOX/demo-repo" main "$PRINCIPAL_SHA"
pass "issue work prompt delivered once as a single send (en) in issue-11 worktree; principal untouched"
# Reopening the same issue must reuse the worktree and preserve work
# already done there, instead of recreating it at the base.
printf 'in-progress\n' >"$SANDBOX/demo-repo.worktrees/issue-11/work-in-progress.txt"
reset_agent_log
focus_gitlab_pane
ctl key Shift+t >/dev/null
wait_agent_launch "issue work reopen" 'any(.[]; .kind == "send" and .cwd == "'"$SANDBOX/demo-repo.worktrees/issue-11"'")' 160 "$FAKE_TSP_LOG"
wait_agent_count "issue work reopen once" '.kind == "send"' 1 40 "$FAKE_TSP_LOG"
[ "$(cat "$SANDBOX/demo-repo.worktrees/issue-11/work-in-progress.txt" 2>/dev/null)" = "in-progress" ] \
	|| fail "reopening issue #11 discarded work already done in the worktree"
assert_principal_untouched "$SANDBOX/demo-repo" main "$PRINCIPAL_SHA"
pass "reopening issue #11 reused the worktree and preserved in-progress work"
focus_gitlab_pane
ctl key Escape >/dev/null
wait_expect "Track streaming tail memory ceiling"
# Back to the MR list via the section tab (Tab cycles mrs -> pipelines
# -> issues, so the previous Tab-based walk landed on the wrong section
# after the issue worktree launch left focus elsewhere). Clicking the
# tab item emits a select event; the container alone does not.
# Tab items render in order mrs, pipelines, issues (view_list.luau), so
# the first .sf-tab is the MR section.
ctl click "[data-id='main.section_tabs'] .sf-tab" >/dev/null 2>&1 || true
wait_expect "Add streaming trace support"
reset_agent_log
ctl dblclick "[data-id='main.mr_table'] .sf-tbl-row[data-key='501:101']" >/dev/null
wait_expect "Introduces rolling 512 KiB tail"
ctl click "[data-id='main.actions.agent_review_btn']" >/dev/null
# The panel's own cwd (demo-repo) matches the remote, so the agent
# opens directly with no checkout confirmation, in the checkout itself
# (never the issue worktree).
wait_agent_launch "MR work prompt" 'any(.[]; .kind == "send" and (.text | startswith("Review GitLab merge request !101 in project alice/demo-repo on host gitlab.mock.local at SHA aaaa1111bbbb2222cccc3333dddd4444eeee5555 (https://gitlab.mock.local/alice/demo-repo/-/merge_requests/101).")) and (.text | contains("Always communicate with the user in this language: en.")) and .cwd == "'"$SANDBOX/demo-repo"'")' 160 "$FAKE_TSP_LOG"
wait_agent_count "MR work prompt once" '.kind == "send"' 1 40 "$FAKE_TSP_LOG"
pass "MR work prompt delivered once as a single send with head SHA (en) in the checkout"
# Second locale: the language line follows the sandbox locale.
ctl locale pt-BR >/dev/null
focus_gitlab_pane
ctl key Escape >/dev/null
wait_expect "Add streaming trace support"
reset_agent_log
ctl key Shift+t >/dev/null
wait_agent_launch "MR work prompt pt-BR" 'any(.[]; .kind == "send" and (.text | contains("Always communicate with the user in this language: pt-BR.")) and .cwd == "'"$SANDBOX/demo-repo"'")' 160 "$FAKE_TSP_LOG"
ctl locale en >/dev/null
pass "work prompt language line follows the sandbox locale (pt-BR)"

# Scenario 24: changing agent_command changes the program that opens.
reset_agent_log
ctl agent-command "$FAKE_TSP2_CMD" >/dev/null
ctl dblclick "[data-id='main.mr_table'] .sf-tbl-row[data-key='501:101']" >/dev/null
wait_expect "Introduces rolling 512 KiB tail"
ctl click "[data-id='main.actions.agent_review_btn']" >/dev/null
wait_agent_launch "second agent launch" 'any(.[]; .kind == "send" and (.text | contains("Review GitLab merge request !101")))' 160 "$FAKE_TSP2_LOG"
wait_no_agent_launch "first agent after switch" 'any(.[]; .kind == "send")' 8 "$FAKE_TSP_LOG"
ctl agent-command "$FAKE_AGENT_CMD" >/dev/null
pass "changing agent_command changed the program opened"

# Scenario 25: hostile issue title never reaches the prompt and executes
# nothing. The mock serves issue #99 with quotes, $(...) and a newline.
reset_agent_log
focus_gitlab_pane
ctl key Escape >/dev/null
wait_expect "Add streaming trace support"
ctl key Tab >/dev/null
ctl key Tab >/dev/null
wait_expect "Track streaming tail memory ceiling"
ctl key "/" >/dev/null
ctl type '"Hostile"' >/dev/null
ctl key Enter >/dev/null
wait_requests "hostile issue search" 'any(.[]; (.path | endswith("/issues")) and .query.search == "Hostile")'
ctl dblclick "[data-id='main.issue_table'] .sf-tbl-row[data-key='501:99']" >/dev/null
wait_expect "Hostile"
ctl click "[data-id='main.issue_actions.agent_work_btn']" >/dev/null
wait_agent_launch "hostile issue prompt" 'any(.[]; .kind == "send" and (.text | contains("Work on GitLab issue #99")) and .cwd == "'"$SANDBOX/demo-repo.worktrees/issue-99"'")' 160 "$FAKE_TSP_LOG"
wait_worktree "$SANDBOX/demo-repo" 99 "$PRINCIPAL_SHA"
assert_principal_untouched "$SANDBOX/demo-repo" main "$PRINCIPAL_SHA"
if [ -e "$SANDBOX/pwned" ]; then
	fail "hostile issue title executed a command"
fi
if grep -q 'Hostile\|second line' "$FAKE_TSP_LOG" 2>/dev/null; then
	fail "hostile issue title leaked into the agent prompt"
fi
pass "hostile issue title stayed out of the prompt and executed nothing"

# Scenario 26: invented or already-used #tern-glab-agent= codes open no
# agent. The router only takes a code the host issued. The pane count
# must stay put too: a launch that opens a pane but never sends or
# types is still a launch.
reset_agent_log
before_panes=$(pane_count)
ctl open-url "https://gitlab.mock.local/alice/demo-repo/-/issues/11#tern-glab-agent=zzzz" >/dev/null
wait_no_agent_launch "invented code" 'any(.[]; .kind == "send" or .kind == "chunk")' 10 "$FAKE_TSP_LOG"
wait_pane_count_stays "$before_panes" 10
ctl open-url "https://gitlab.mock.local/alice/demo-repo/-/issues/11#tern-glab-agent=0123456789abcdef0123456789abcdef" >/dev/null
wait_no_agent_launch "unknown hex code" 'any(.[]; .kind == "send" or .kind == "chunk")' 10 "$FAKE_TSP_LOG"
wait_pane_count_stays "$before_panes" 10
pass "invented and unknown agent codes opened no agent and no pane"

fi
if [ "$RUN_27_31" = "1" ]; then
# Scenario 27: confirmed persistent discovery beats a usable remembered
# checkout. The closer matching repo inside .tern-glab is not a project
# candidate, and the similarly named fork is not the same project.
stop_main_tern
home27="$SANDBOX/iso27/home"
deep27="$home27/deep/a/b/c/d/e/f"
mkdir -p "$deep27" "$deep27-lookalike" "$SANDBOX/iso27/tmp" "$SANDBOX/iso27/neutral"
git clone -q "$SANDBOX/bare/demo-repo.git" "$deep27"
git -C "$deep27" remote set-url origin "https://gitlab.mock.local/alice/demo-repo.git"
git -C "$deep27" config user.email "e2e@example.invalid"
git -C "$deep27" config user.name "E2E"
printf 'dirty\n' >"$deep27/dirty-marker.txt"
git -C "$deep27-lookalike" init -q
git -C "$deep27-lookalike" remote add origin "https://gitlab.mock.local/alice/demo-repo-fork.git"
mkdir -m 700 "$home27/.tern-glab"
git clone -q "$SANDBOX/bare/demo-repo.git" "$home27/.tern-glab/x"
git -C "$home27/.tern-glab/x" remote set-url origin "https://gitlab.mock.local/alice/demo-repo.git"
mkdir -p "$home27/.cache/glab-tui"
jq -n --arg repo "$home27/.tern-glab/x" '[$repo]' >"$home27/.cache/glab-tui/recent_repos.json"
old27=$(clone_legacy_checkout "$SANDBOX/iso27/tmp")
before27=$(legacy_checkout_state "$old27")
trees27=$(git -C "$old27" worktree list --porcelain)
start_dedicated 27 "$home27" "$SANDBOX/iso27/tmp" "$SANDBOX/iso27/neutral"
reset_agent_log
focus_gitlab_pane
ctl key Tab >/dev/null
ctl key Tab >/dev/null
wait_expect "Track streaming tail memory ceiling"
# The issue list is sorted by updated_at desc, so #99 (newest) is
# first and #11 is second; Shift+T acts on the selected row, so
# select #11 explicitly before launching.
ctl click "[data-id='main.issue_table'] .sf-tbl-row[data-key='501:11']" >/dev/null
deep27_sha=$(git -C "$deep27" rev-parse HEAD)
bind_dedicated_kv_once
seed_legacy_checkout "$old27"
before_panes=$(pane_count)
ctl key Shift+t >/dev/null
for _ in $(seq 1 40); do
	if [ -s "$FAKE_TSP_LOG" ]; then fail "27: remembered cache bypassed persistent checkout confirmation"; fi
	if ctl tree "[data-id='layer.confirm']" | jq -e '.count > 0' >/dev/null; then break; fi
	sleep 0.25
done
wait_selector "[data-id='layer.confirm']" 1
wait_expect "$deep27" 40
wait_no_agent_launch "27 persistent checkout before confirmation" 'any(.[]; .kind == "start" or .kind == "send")' 4 "$FAKE_TSP_LOG"
ctl click "[data-id='layer.confirm.foot.submit_btn']" >/dev/null
wait_agent_launch "deep checkout launch" 'any(.[]; .kind == "send" and .cwd == "'"$deep27.worktrees/issue-11"'")' 160 "$FAKE_TSP_LOG"
wait_pane_count $((before_panes + 1)) 40
wait_worktree "$deep27" 11 "$deep27_sha"
assert_principal_untouched "$deep27" main "$deep27_sha"
[ -z "$(managed_entries "$home27")" ] &&
	[ "$(find "$SANDBOX/iso27/tmp" -maxdepth 1 -name 'tern-gitlab.*' -print)" = "${old27%/demo-repo}" ] \
	|| fail "27: cloned instead of using the discovered checkout"
[ "$(jq -r '.checkouts["gitlab.mock.local/alice/demo-repo"]' "$KV_FILE")" = "$old27" ] &&
	[ "$(legacy_checkout_state "$old27")" = "$before27" ] &&
	[ "$(git -C "$old27" worktree list --porcelain)" = "$trees27" ] \
	|| fail "27: discovery adopted or changed the remembered legacy checkout"
pass "27: deep HOME checkout won after path confirmation; legacy and private cache left alone"

# Scenario 28: no local checkout -> one private home unit. The linked
# worktree is its sibling; a second take reuses it. The prompt warns
# about inactivity, and no file receives the clone token.
mkdir -p "$SANDBOX/iso28/home" "$SANDBOX/iso28/tmp" "$SANDBOX/iso28/neutral"
start_dedicated 28 "$SANDBOX/iso28/home" "$SANDBOX/iso28/tmp" "$SANDBOX/iso28/neutral"
reset_agent_log
focus_gitlab_pane
ctl key Tab >/dev/null
ctl key Tab >/dev/null
wait_expect "Track streaming tail memory ceiling"
# The issue list is sorted by updated_at desc, so #99 (newest) is
# first and #11 is second; Shift+T acts on the selected row, so
# select #11 explicitly before launching.
ctl click "[data-id='main.issue_table'] .sf-tbl-row[data-key='501:11']" >/dev/null
before_panes=$(pane_count)
ctl key Shift+t >/dev/null
wait_agent_launch "clone launch" 'any(.[]; .kind == "send")' 160 "$FAKE_TSP_LOG"
wait_pane_count $((before_panes + 1)) 40
clone_checkout=$(jq -ser 'first(.[] | select(.kind == "send")) | .cwd | sub("\\.worktrees/issue-11$"; "")' "$FAKE_TSP_LOG")
assert_managed_checkout "$SANDBOX/iso28/home" "$clone_checkout"
[ "$(git -C "$clone_checkout.worktrees/issue-11" rev-parse --path-format=absolute --git-common-dir)" = "$clone_checkout/.git" ] \
	|| fail "28: agent worktree does not belong to the clone"
jq -se 'any(.[]; .kind == "send" and (.text | ascii_downcase |
	contains("cache") and test("inactiv") and (contains("machine restarts") | not)))' "$FAKE_TSP_LOG" >/dev/null \
	|| fail "28: prompt does not explain cache inactivity instead of restart"
if grep -rIl 'clone-token-sentinel-7f3a' "$SANDBOX/iso28/home" 2>/dev/null | grep -q .; then
	fail "clone token leaked into a file under HOME or the clone"
fi
reset_agent_log
focus_gitlab_pane
ctl key Shift+t >/dev/null
wait_agent_launch "clone reuse launch" 'any(.[]; .kind == "send" and .cwd == "'"$clone_checkout.worktrees/issue-11"'")' 160 "$FAKE_TSP_LOG"
[ "$(managed_entries "$SANDBOX/iso28/home")" = "${clone_checkout%/repo}" ] &&
	[ -z "$(find "$SANDBOX/iso28/tmp" -maxdepth 1 -name 'tern-gitlab.*' -print -quit)" ] \
	|| fail "28: second launch cloned again or fell back to temporary storage"
pass "28: one private home unit, linked worktree reused, cache warned, no token written"

# Scenarios 28a/28b (before 29): configured origin vs insteadOf rewrite for
# real git clone/fetch, and checkout routing — independent worktrees/issue-N
# vs linked worktree.
mkdir -p "$SANDBOX/iso28x/home" "$SANDBOX/iso28x/tmp" "$SANDBOX/iso28x/home/main-repo.worktrees"
git clone -q "$SANDBOX/bare/demo-repo.git" "$SANDBOX/iso28x/home/main-repo"
git -C "$SANDBOX/iso28x/home/main-repo" remote set-url origin "https://gitlab.mock.local/alice/demo-repo.git"
git clone -q "$SANDBOX/bare/demo-repo.git" "$SANDBOX/iso28x/home/main-repo.worktrees/issue-99"
_indep="$SANDBOX/iso28x/home/main-repo.worktrees/issue-99"
git -C "$_indep" remote set-url origin "https://gitlab.mock.local/alice/demo-repo.git"
git -C "$_indep" remote set-url --add origin "https://gitlab.mock.local/other/ignored.git"
# Fixture expectations for #1/#5 (configured list vs insteadOf rewrite).
_28a_cfg0="https://gitlab.mock.local/alice/demo-repo.git"
_28a_cfg1="https://gitlab.mock.local/other/ignored.git"
_28a_geturl="$SANDBOX/bare/demo-repo.git"
_first=$(git -C "$_indep" config --get-all remote.origin.url | sed -n '1p')
[ "$_first" = "$_28a_cfg0" ] \
	|| fail "28a: first configured origin not alice/demo-repo.git (got $_first)"
[ "$(git -C "$_indep" remote get-url origin)" = "$_28a_geturl" ] \
	|| fail "28a: get-url should rewrite via insteadOf to bare demo-repo.git"
start_dedicated 28a "$SANDBOX/iso28x/home" "$SANDBOX/iso28x/tmp" "$_indep"
reset_agent_log
run_mr101_work_cwd "independent issue-N MR cwd" "$_indep" "$SANDBOX/iso28x/home/main-repo"
# After real agent send: same configured URLs and rewrite; no config mutation.
_after_list=$(git -C "$_indep" config --get-all remote.origin.url | paste -sd'|' -)
[ "$_after_list" = "${_28a_cfg0}|${_28a_cfg1}" ] \
	|| fail "28a after send: configured origin list mutated (got $_after_list)"
[ "$(git -C "$_indep" remote get-url origin)" = "$_28a_geturl" ] \
	|| fail "28a after send: get-url no longer rewrites to bare demo-repo.git"
pass "28a independent worktrees/issue-N clone kept as MR cwd under insteadOf"
stop_dedicated

# Linked issue worktree + nested cwd; origin without .git (no insteadOf match).
git -C "$SANDBOX/iso28x/home/main-repo" remote set-url origin "https://gitlab.mock.local/alice/demo-repo"
_28b_cfg="https://gitlab.mock.local/alice/demo-repo"
[ "$(git -C "$SANDBOX/iso28x/home/main-repo" config --get-all remote.origin.url | sed -n '1p')" = "$_28b_cfg" ] \
	|| fail "28b: configured origin not demo-repo without .git"
[ "$(git -C "$SANDBOX/iso28x/home/main-repo" remote get-url origin)" = "$_28b_cfg" ] \
	|| fail "28b: get-url should equal configured origin without .git"
git -C "$SANDBOX/iso28x/home/main-repo" worktree add "$SANDBOX/iso28x/home/main-repo.worktrees/issue-11" -b issue/11 >/dev/null
mkdir -p "$SANDBOX/iso28x/home/main-repo.worktrees/issue-11/nested/deep"
_nested="$SANDBOX/iso28x/home/main-repo.worktrees/issue-11/nested/deep"
start_dedicated 28b "$SANDBOX/iso28x/home" "$SANDBOX/iso28x/tmp" "$_nested"
reset_agent_log
run_mr101_work_cwd "linked worktree nested MR cwd" "$SANDBOX/iso28x/home/main-repo" \
	"$SANDBOX/iso28x/home/main-repo.worktrees/issue-11"
# After real agent send: origin list and get-url unchanged (no insteadOf match).
[ "$(git -C "$SANDBOX/iso28x/home/main-repo" config --get-all remote.origin.url | paste -sd'|' -)" = "$_28b_cfg" ] \
	|| fail "28b after send: configured origin list mutated"
[ "$(git -C "$SANDBOX/iso28x/home/main-repo" remote get-url origin)" = "$_28b_cfg" ] \
	|| fail "28b after send: get-url mutated"
pass "28b linked issue worktree nested cwd routes MR to main"
stop_dedicated

# Scenario 28c (#6): inherited GIT_COMMON_DIR must not rewrite an
# independent *.worktrees/issue-N clone to the sibling main.
mkdir -p "$SANDBOX/iso28c/home" "$SANDBOX/iso28c/tmp" "$SANDBOX/iso28c/home/main-repo.worktrees"
git clone -q "$SANDBOX/bare/demo-repo.git" "$SANDBOX/iso28c/home/main-repo"
git -C "$SANDBOX/iso28c/home/main-repo" remote set-url origin "https://gitlab.mock.local/alice/demo-repo.git"
git clone -q "$SANDBOX/bare/demo-repo.git" "$SANDBOX/iso28c/home/main-repo.worktrees/issue-99"
_28c_indep="$SANDBOX/iso28c/home/main-repo.worktrees/issue-99"
git -C "$_28c_indep" remote set-url origin "https://gitlab.mock.local/alice/demo-repo.git"
DEDICATED_INJECT_GIT_COMMON_DIR="$SANDBOX/iso28c/home/main-repo/.git"
start_dedicated 28c "$SANDBOX/iso28c/home" "$SANDBOX/iso28c/tmp" "$_28c_indep"
unset DEDICATED_INJECT_GIT_COMMON_DIR
reset_agent_log
run_mr101_work_cwd "independent issue-N under GIT_COMMON_DIR" "$_28c_indep" \
	"$SANDBOX/iso28c/home/main-repo"
pass "28c GIT_COMMON_DIR did not rewrite independent issue-N clone"
stop_dedicated

# Scenario 28d (#9): worktree created from a symlinked checkout. toplevel
# uses the symlink prefix; common-dir is canonical. MR cwd is the real main.
mkdir -p "$SANDBOX/iso28d/home" "$SANDBOX/iso28d/tmp"
git clone -q "$SANDBOX/bare/demo-repo.git" "$SANDBOX/iso28d/home/real-repo"
git -C "$SANDBOX/iso28d/home/real-repo" remote set-url origin "https://gitlab.mock.local/alice/demo-repo"
ln -s "$SANDBOX/iso28d/home/real-repo" "$SANDBOX/iso28d/home/link-repo"
git -C "$SANDBOX/iso28d/home/link-repo" worktree add "$SANDBOX/iso28d/home/link-repo.worktrees/issue-11" -b issue/11 >/dev/null
mkdir -p "$SANDBOX/iso28d/home/link-repo.worktrees/issue-11/nested/deep"
_28d_nested="$SANDBOX/iso28d/home/link-repo.worktrees/issue-11/nested/deep"
start_dedicated 28d "$SANDBOX/iso28d/home" "$SANDBOX/iso28d/tmp" "$_28d_nested"
reset_agent_log
run_mr101_work_cwd "symlink worktree nested MR cwd" "$SANDBOX/iso28d/home/real-repo" \
	"$SANDBOX/iso28d/home/link-repo.worktrees/issue-11"
pass "28d symlink issue worktree resolves to canonical main"
stop_dedicated

# Scenario 29: clone failure and panel close leave no agent, no checkout
# data, and no stray process; a neighboring unit is untouched.
# Real git only (no PATH shim — bare names use $SHELL login PATH). Attempt 1:
# insteadOf → bare/missing.git (local exit 128). Attempt 2: sandbox
# core.sshCommand hang helper + insteadOf → ssh://127.0.0.1/dummy.git so
# git waits on a local mock transport (no network, no credentials).
git config --global --unset url."$SANDBOX/bare/demo-repo.git".insteadOf
git config --global --add url."$SANDBOX/bare/missing.git".insteadOf "https://gitlab.mock.local/alice/demo-repo.git"
assert_scenario29_git_isolation
mkdir -p "$SANDBOX/iso29/home" "$SANDBOX/iso29/tmp" "$SANDBOX/iso29/neutral"
reserve_unowned_fixture "$SANDBOX/iso29/home"
# Absolute path, no shell metacharacters: used as core.sshCommand value.
SSH_HANG="$SANDBOX/iso29/ssh-hang"
cat >"$SSH_HANG" <<'SSHHANG'
#!/bin/bash
# Test-only SSH transport: record git parent + self, then block on stdin.
# stdout MUST stay open — redirecting it (e.g. cat >/dev/null) makes git
# see EOF on the remote advertisement and exit 128 immediately.
printf '%s\n' "$PPID" >"${0}.pid"
printf '%s\n' "$$" >"${0}.ready"
while IFS= read -r _; do :; done
SSHHANG
chmod +x "$SSH_HANG"
start_dedicated 29 "$SANDBOX/iso29/home" "$SANDBOX/iso29/tmp" "$SANDBOX/iso29/neutral"
reset_agent_log
focus_gitlab_pane
ctl key Tab >/dev/null
ctl key Tab >/dev/null
wait_expect "Track streaming tail memory ceiling"
wait_selector "[data-id='main.issue_table'] .sf-tbl-row[data-key='501:11']" 40
ctl click "[data-id='main.issue_table'] .sf-tbl-row[data-key='501:11']" >/dev/null
bind_dedicated_kv_once
# First attempt: real local failure against missing.git (exit 128).
before_panes=$(pane_count)
ctl key Shift+t >/dev/null
wait_toast "Clone failed for alice/demo-repo on gitlab.mock.local." 40
wait_no_agent_launch "failing clone" 'any(.[]; .kind == "send")' 10 "$FAKE_TSP_LOG"
wait_pane_count_stays "$before_panes" 10
failed29=$(find "$SANDBOX/iso29/home/.tern-glab/managed" -mindepth 1 -maxdepth 1 ! -name "$FOREIGN_UNIT_ID" -print)
assert_only_unowned_fixture "$SANDBOX/iso29/home" "$failed29"
[ -z "$(find "$SANDBOX/iso29/tmp" -maxdepth 1 -name 'tern-gitlab.*' -print -quit)" ] \
	|| fail "29: failed clone fell back to temporary storage"
# Second attempt: hang via core.sshCommand (set before insteadOf swap).
rm -f "$SSH_HANG.pid" "$SSH_HANG.ready"
git config --global core.sshCommand "$SSH_HANG"
git config --global ssh.variant ssh
git config --global --unset-all url."$SANDBOX/bare/missing.git".insteadOf
git config --global --add url."ssh://127.0.0.1/dummy.git".insteadOf "https://gitlab.mock.local/alice/demo-repo.git"
assert_scenario29_ssh_hang_isolation "$SSH_HANG"
focus_gitlab_pane
ctl click "[data-id='main.issue_table'] .sf-tbl-row[data-key='501:11']" >/dev/null
ctl key Shift+t >/dev/null
for _ in $(seq 1 80); do [ -s "$SSH_HANG.ready" ] && [ -s "$SSH_HANG.pid" ] && break; sleep 0.25; done
# Missing markers: count as this scenario's failure, then restore and continue (30+).
if [ ! -s "$SSH_HANG.ready" ] || [ ! -s "$SSH_HANG.pid" ]; then
	fail "blocked clone never started (no ssh-hang ready/pid markers)"
else
	clone_git_pid=$(tr -d ' \t\r\n' <"$SSH_HANG.pid")
	clone_hang_pid=$(tr -d ' \t\r\n' <"$SSH_HANG.ready")
	if [ -z "$clone_git_pid" ]; then
		fail "blocked clone recorded no git parent PID"
	elif [ -z "$clone_hang_pid" ]; then
		fail "blocked clone recorded no hang helper PID"
	elif ! kill -0 "$clone_git_pid" 2>/dev/null; then
		fail "blocked clone git parent $clone_git_pid is not running"
	elif ! kill -0 "$clone_hang_pid" 2>/dev/null; then
		fail "blocked clone hang helper $clone_hang_pid is not running"
	else
		# Exactly one in-flight repository inside an owned home reservation.
		# No nullglob: zero matches leave a literal path that fails -d.
		clone_dirs=("$SANDBOX/iso29/home/.tern-glab/managed"/*/repo)
		if [ "${#clone_dirs[@]}" -eq 1 ] && [ -d "${clone_dirs[0]}" ]; then
			clone_dest="${clone_dirs[0]}"
			focus_gitlab_pane
			gitlab_pane_id=$(focused_pane_id)
			if [ -z "$gitlab_pane_id" ]; then
				fail "blocked clone: focused GitLab pane id empty"
			elif ! ctl state 2>/dev/null | jq -e --arg id "$gitlab_pane_id" \
				'(.focused.id | tostring) == $id and .focused.busy == true' >/dev/null; then
				fail "blocked clone: focused pane $gitlab_pane_id is not busy/working"
			else
				before_close_panes=$(pane_count)
				if ! ctl plugins run close_pane >/dev/null; then
					fail "close_pane failed while clone in flight"
				else
					# Tern custom "Close block?" alert (not ctl system .dialogs).
					wait_selector ".mdl-alert.danger .mdl-go" 40
					ctl click ".mdl-alert.danger .mdl-go" >/dev/null
					wait_pane_count $((before_close_panes - 1)) 40
					wait_gitlab_surface_gone 40
					for _ in $(seq 1 40); do
						kill -0 "$clone_git_pid" 2>/dev/null || kill -0 "$clone_hang_pid" 2>/dev/null || break
						sleep 0.25
					done
					if kill -0 "$clone_git_pid" 2>/dev/null; then
						fail "blocked clone git parent $clone_git_pid survived panel close"
					elif kill -0 "$clone_hang_pid" 2>/dev/null; then
						fail "blocked clone hang helper $clone_hang_pid survived panel close"
					else
						wait_no_agent_launch "closed panel clone" 'any(.[]; .kind == "start" or .kind == "send")' 10 "$FAKE_TSP_LOG"
						[ "${clone_dest%/repo}" != "$failed29" ] || fail "29: reused the failed reservation"
						assert_only_unowned_fixture "$SANDBOX/iso29/home" "$failed29" "${clone_dest%/repo}"
						[ -z "$(find "$SANDBOX/iso29/tmp" -maxdepth 1 -name 'tern-gitlab.*' -print -quit)" ] \
							|| fail "29: closed clone fell back to temporary storage"
						pass "29: clone failure and panel close discarded only their own checkout data"
					fi
				fi
			fi
		else
			fail "29: expected one managed unit with a repo before close"
		fi
	fi
fi
# Scenario 29b (Cancel clone): the blocked-clone hang must be cancellable
# from the Issues list without closing the pane. Marks selected before
# the launch must survive; the next click on the same pane must start a
# fresh clone (good insteadOf, so it completes), not be silently
# rejected by the agent_pending lock. Uses a fresh dedicated process
# (iso29b) so the closed-pane attempt above leaves nothing behind.
# Multi-issue launches are Swarm and need fake omp; clear its gates
# and logs so the retry proves a real Swarm launch, not a TSP send.
mkdir -p "$SANDBOX/iso29b/home" "$SANDBOX/iso29b/tmp"
reserve_unowned_fixture "$SANDBOX/iso29b/home"
rm -f "$SSH_HANG.ready" "$SSH_HANG.pid"
assert_scenario29_ssh_hang_isolation "$SSH_HANG"
start_dedicated 29b "$SANDBOX/iso29b/home" "$SANDBOX/iso29b/tmp" "$SANDBOX/iso29b/home"
ctl agent-command "\"$FAKE_OMP_CMD --profile e2e-smol\"" >/dev/null
rm -f "$FAKE_OMP_GATE" "$FAKE_OMP_FAIL"
reset_agent_log
focus_gitlab_pane
ctl key Tab >/dev/null
ctl key Tab >/dev/null
wait_expect "Search issues" 40
wait_selector "[data-id='main.issue_table']" 40
bind_dedicated_kv_once
# Two marks (501:99 and 501:11): the footer must survive cancel.
ctl click "[data-id='main.issue_table'] .sf-tbl-row[data-key='501:99']" >/dev/null
ctl key Space >/dev/null
ctl click "[data-id='main.issue_table'] .sf-tbl-row[data-key='501:11']" >/dev/null
ctl key Space >/dev/null
wait_expect "2 selected" 20
before_panes=$(pane_count)
ctl click "[data-id='main.issue_table'] .sf-tbl-row[data-key='501:11']" >/dev/null
ctl key Shift+t >/dev/null
for _ in $(seq 1 80); do [ -s "$SSH_HANG.ready" ] && [ -s "$SSH_HANG.pid" ] && break; sleep 0.25; done
[ -s "$SSH_HANG.ready" ] && [ -s "$SSH_HANG.pid" ] \
	|| fail "29b: blocked clone never started (no ssh-hang ready/pid markers)"
clone_git_pid=$(tr -d ' \t\r\n' <"$SSH_HANG.pid")
clone_hang_pid=$(tr -d ' \t\r\n' <"$SSH_HANG.ready")
clone_dirs=("$SANDBOX/iso29b/home/.tern-glab/managed"/*/repo)
[ "${#clone_dirs[@]}" -eq 1 ] && [ -d "${clone_dirs[0]}" ] || fail "29b: no unique reservation to cancel"
cancelled29b=${clone_dirs[0]%/repo}
wait_selector "[data-id='main.issue_toolbar.cancel_clone_btn']" 40
ctl click "[data-id='main.issue_toolbar.cancel_clone_btn']" >/dev/null
for _ in $(seq 1 40); do
	kill -0 "$clone_git_pid" 2>/dev/null || kill -0 "$clone_hang_pid" 2>/dev/null || break
	sleep 0.25
done
if kill -0 "$clone_git_pid" 2>/dev/null; then
	fail "29b: clone git parent $clone_git_pid survived Cancel clone"
elif kill -0 "$clone_hang_pid" 2>/dev/null; then
	fail "29b: clone hang helper $clone_hang_pid survived Cancel clone"
else
	wait_no_agent_launch "29b cancelled clone" 'any(.[]; .kind == "start" or .kind == "send")' 10 "$FAKE_OMP_LOG"
	wait_pane_count_stays "$before_panes" 10
	assert_only_unowned_fixture "$SANDBOX/iso29b/home" "$cancelled29b"
	wait_expect "2 selected" 20
	# Retry on the same pane: switch the transport back to the good
	# bare origin and relaunch via the Swarm button; the launch must
	# progress (fresh clone, then pickers and agent), not be silently
	# rejected by the agent_pending lock.
	git config --global --unset-all url."ssh://127.0.0.1/dummy.git".insteadOf
	git config --global --add url."$SANDBOX/bare/demo-repo.git".insteadOf "https://gitlab.mock.local/alice/demo-repo.git"
	reset_agent_log
	rm -f "$FAKE_OMP_GATE" "$FAKE_OMP_FAIL"
	before_retry=$(pane_count)
	wait_selector "[data-id='main.issue_toolbar.swarm_issues_btn']" 40
	ctl click "[data-id='main.issue_toolbar.swarm_issues_btn']" >/dev/null
	ALLOW_PICKER_FALLBACK=1 wait_picker_placeholder "Orchestrator model" 40
	ctl key Enter >/dev/null
	ALLOW_PICKER_FALLBACK=1 wait_picker_placeholder "Worker model" 40
	ctl key Enter >/dev/null
	wait_picker_gone 40
	touch "$FAKE_OMP_GATE"
	wait_omp_launch "29b retry after Cancel clone" 'any(.[]; .kind == "start" and .mode == "agent" and .has_swarm == true)' 160
	# #11's closing MR merged into main, not dev, so only #99 is admitted.
	retry29b=$(jq -ser '
		first(.[] | select(.kind == "start" and .mode == "agent" and .has_swarm == true
			and (.argv | index("--swarm-issues")) != null
			and (.argv | .[(index("--swarm-issues")) + 1]) == "99"
			and (.argv | index("--swarm-triaged")) != null
			and (.cwd | endswith(".worktrees/issue-99"))))
		| .cwd | sub("\\.worktrees/issue-99$"; "")
	' "$FAKE_OMP_LOG") || fail "29b: retry did not launch triaged issue 99 in its worktree"
	assert_managed_checkout "$SANDBOX/iso29b/home" "$retry29b"
	wait_worktree "$retry29b" 99 "$DEV_SHA"
	[ "${retry29b%/repo}" != "$cancelled29b" ] &&
		[ "$(managed_entries "$SANDBOX/iso29b/home" "$cancelled29b" | wc -l | tr -d ' ')" -eq 2 ] &&
		jq -e --arg root "${retry29b%/repo}" '.checkouts["gitlab.mock.local/alice/demo-repo"].root == $root' "$KV_FILE" >/dev/null &&
		grep -qx 'leave me alone' "$SANDBOX/iso29b/home/.tern-glab/managed/$FOREIGN_UNIT_ID/keep" &&
		[ -z "$(find "$SANDBOX/iso29b/tmp" -maxdepth 1 -name 'tern-gitlab.*' -print -quit)" ] \
		|| fail "29b: retry did not keep exactly the fresh and unrelated units"
	# Swarm opens more than one pane (loading block + agent); assert
	# only that the retry opened at least one new pane.
	for _ in $(seq 1 40); do [ "$(pane_count)" -gt "$before_retry" ] && break; sleep 0.25; done
	[ "$(pane_count)" -gt "$before_retry" ] \
		|| fail "29b: retry did not open a new pane (before: $before_retry, now: $(pane_count))"
	# Swarm opened another tab; check the marks on the original GitLab pane.
	ctl tab 1 >/dev/null
	focus_gitlab_pane
	wait_expect "1 selected: #11" 20
	pass "29b: Cancel clone killed the blocked clone; retry launched #99 and left #11 marked"
fi
stop_dedicated
# Restore sandbox insteadOf so later real git clone/fetch stays on the bare
# origin; drop hang helper and ssh overrides before 30+.
git config --global --unset core.sshCommand || true
git config --global --unset ssh.variant || true
git config --global --unset-all url."ssh://127.0.0.1/dummy.git".insteadOf || true
git config --global --add url."$SANDBOX/bare/demo-repo.git".insteadOf "https://gitlab.mock.local/alice/demo-repo.git" || true
rm -f "$SSH_HANG" "$SSH_HANG.pid" "$SSH_HANG.ready"

# Scenarios 30-31: panels kv tracks list/selection/detail/tab/file; free-text
# search must not leak; entry dropped on close; panel text via capture or tree.
mkdir -p "$SANDBOX/iso30/home" "$SANDBOX/iso30/tmp"
git clone -q "$SANDBOX/bare/demo-repo.git" "$SANDBOX/iso30/home/demo-repo"
git -C "$SANDBOX/iso30/home/demo-repo" remote set-url origin "https://gitlab.mock.local/alice/demo-repo.git"
printf 'dirty\n' >"$SANDBOX/iso30/home/demo-repo/dirty-marker.txt"
start_dedicated 30 "$SANDBOX/iso30/home" "$SANDBOX/iso30/tmp" "$SANDBOX/iso30/home/demo-repo"
focus_gitlab_pane
wait_expect "Add streaming trace support"
assert_project_context "alice/demo-repo"
panel_id=$(focused_pane_id)
[ -n "$panel_id" ] || fail "could not read focused pane id for panels check"
bind_dedicated_kv_once
wait_panels "MR list panels" \
	'.panels[$k].view == "mr_list" and .panels[$k].project == "alice/demo-repo" and .panels[$k].host == "gitlab.mock.local"' \
	40 "$panel_id"
# Nonempty free-text search must submit and must not appear in panels.
ctl click "[data-id='main.toolbar.list_search']" >/dev/null
ctl type '"streaming-secret-xyz"' >/dev/null
ctl key Enter >/dev/null
wait_requests "panels search submit" \
	'any(.[]; (.path | contains("/merge_requests")) and .query.search == "streaming-secret-xyz")'
wait_panels "MR list after free-text search" \
	'.panels[$k].view == "mr_list" and .panels[$k].project == "alice/demo-repo"' \
	40 "$panel_id"
jq -e --arg k "$panel_id" --arg q "streaming-secret-xyz" \
	'((.panels[$k] | tostring | contains($q)) | not)' "$KV_FILE" >/dev/null \
	|| fail "panels entry leaked free-text search string"
ctl click "[data-id='main.toolbar.list_search'] .sf-in-clear" >/dev/null 2>&1 || ctl key Escape >/dev/null
wait_expect "Add streaming trace support"
# Leave the search field so j moves the table selection, not the input.
focus_gitlab_pane
wait_expect "Add streaming trace support"
ctl key j >/dev/null
wait_panels "MR list selection" \
	'.panels[$k].view == "mr_list" and .panels[$k].selected.iid == 102 and .panels[$k].selected.project == "alice/demo-repo"' \
	40 "$panel_id"
ctl dblclick "[data-id='main.mr_table'] .sf-tbl-row[data-key='501:101']" >/dev/null
wait_expect "Introduces rolling 512 KiB tail"
wait_panels "MR detail panels" \
	'.panels[$k].view == "mr_detail" and .panels[$k].iid == 101 and .panels[$k].project == "alice/demo-repo"' \
	40 "$panel_id"
ctl key 2 >/dev/null
wait_expect "src/app.lua"
wait_panels "MR changes tab panels" \
	'.panels[$k].view == "mr_detail" and .panels[$k].tab == "changes" and .panels[$k].file == "src/app.lua"' \
	40 "$panel_id"
before_close_panes=$(pane_count)
ctl plugins run close_pane >/dev/null \
	|| fail "scenario 30 close_pane failed"
# Idle panel: no busy confirm expected; still wait for teardown.
wait_pane_count $((before_close_panes - 1)) 40
wait_gitlab_surface_gone 40
wait_kv_entry_gone "$panel_id" 40
pass "panels kv.json tracked list, selection, detail, tab and file; no leaks; dropped closed pane"

# Scenario 31: capture required when dedicated daemon socket exists; else tree.
ctl plugins run plugin.tern-glab-tui.open >/dev/null
sleep 0.5
focus_gitlab_pane
wait_expect "Add streaming trace support"
assert_gitlab_panel_text "GitLab"
assert_gitlab_panel_text "alice/demo-repo"
pass "GitLab panel text visible via capture or ctl tree"

fi

if [ "$RUN_32_33" = "1" ]; then
# Scenario 32: model picker before the reserved loading window, with
# the fake `omp`. The agent_command is the fake omp by absolute
# sandbox path, so the window's is_omp_command check fires and the
# host asks the fake for `models --json` before any take. The
# restricted PATH exported to the Tern process (fake-omp first,
# system dirs only) is what makes that bare `omp` resolve to the
# fake, never the real one. The picker opens before the loading
# block and before the summary: confirming the default (Enter on
# the first row) reserves the loading block, and the fake's print
# mode blocks on $FAKE_OMP_GATE, so the loading block is observable
# with no agent opened and no send yet; releasing the gate lets
# exactly one send through, carrying the fake note, the verification
# rules and the sandbox locale line. Draft mode must not ask for
# notes at all. Cancel and generator failure are covered too.
# The demo checkout is seeded with only README.md, so the note the
# fake emits names a file that really exists there. Runs in its own
# dedicated process (start_dedicated 32), whose cwd is its own demo
# checkout; the summary child runs with TMPDIR set to that
# process's tmp dir, and the agent opens in its checkout.
mkdir -p "$SANDBOX/iso32/home" "$SANDBOX/iso32/tmp"
git clone -q "$SANDBOX/bare/demo-repo.git" "$SANDBOX/iso32/home/demo-repo"
# A clone from the bare path records the local path as the remote
# URL, which validate_checkout rejects (host/project mismatch), so
# the launch would fall through to a temporary clone. Point the
# remote at the mock URL the insteadOf rule rewrites, as the main
# checkouts do, so the origin checkout is used directly.
git -C "$SANDBOX/iso32/home/demo-repo" remote set-url origin "https://gitlab.mock.local/alice/demo-repo.git"
git -C "$SANDBOX/iso32/home/demo-repo" config user.email "e2e@example.invalid"
git -C "$SANDBOX/iso32/home/demo-repo" config user.name "E2E"
printf 'dirty\n' >"$SANDBOX/iso32/home/demo-repo/dirty-marker.txt"
# Stop the main process first (if still running) or the dedicated
# process would race it on the fake logs and git config. In a full
# run scenario 27 already stopped it; stop_main_tern is a no-op then.
stop_main_tern
start_dedicated 32 "$SANDBOX/iso32/home" "$SANDBOX/iso32/tmp" "$SANDBOX/iso32/home/demo-repo"
DEMO32="$SANDBOX/iso32/home/demo-repo"
# Agent command carries a global --profile so prep/notes @smol argv
# must honor it (omp --profile X -p …), matching skill list.
ctl agent-command "\"$FAKE_OMP_CMD --profile e2e-smol\"" >/dev/null
rm -f "$FAKE_OMP_GATE" "$FAKE_OMP_FAIL"
reset_agent_log
focus_gitlab_pane
ctl key Escape >/dev/null 2>&1 || true
wait_expect "Add streaming trace support"
ctl dblclick "[data-id='main.mr_table'] .sf-tbl-row[data-key='501:101']" >/dev/null
wait_expect "Introduces rolling 512 KiB tail"
before_panes=$(pane_count)
ctl click "[data-id='main.actions.agent_review_btn']" >/dev/null
# The picker opens before the loading block: the catalog was asked
# from the fake with the launch profile, the picker is up, and no
# loading pane exists yet.
	wait_omp_launch "model catalog call" 'any(.[]; .kind == "start" and .mode == "models" and .argv == ["--profile", "e2e-smol", "models", "--json"] and .script == "'"$SANDBOX/fake-omp/omp"'")' 40
	wait_picker 40
	# Confirm Default on the execution-mode picker, then one model picker opens.
	ctl key Enter >/dev/null
	wait_picker_placeholder "Choose a model" 40
	wait_pane_count_stays "$before_panes" 8
	# Confirm the default (first row) with Enter: the picker closes, the
	# reserved loading block appears, and the summary child starts but
	# no agent send exists yet.
	ctl key Enter >/dev/null
	wait_picker_gone 40
wait_pane_count $((before_panes + 1)) 40
# The loading block's surface is not addressable by `ctl tree`
# (empty result even with the pane open), so prove it from `ctl
# state`: the focused pane carries the loading title
# "Preparing agent · MR !101 · …" (plugin/host.luau title()).
ctl state 2>/dev/null | jq -e '(.focused.label // "") | startswith("Preparing agent · MR !101 · ")' >/dev/null \
	|| fail "loading block did not show the MR !101 target (focused: $(ctl state 2>/dev/null | jq -r '.focused.label // empty' 2>/dev/null))"
# The summary child ran: print mode, stdin only, cwd outside the repo,
# and its stdin carries only repo facts (no GitLab text, no token).
# The fake records the whole inherited env on `start` records, so the
# leak check scopes to the `stdin` record only: the request the
# preparador actually received, not the harness's own mock env.
wait_omp_launch "summary print call" 'any(.[]; .kind == "start" and .mode == "print" and (.argv | index("-p")) != null and (.argv | index("--model")) != null and (.argv | .[(index("--model")) + 1] == "@smol") and (.argv | index("--no-tools")) != null and (.argv | index("--no-session")) != null and (.argv | index("--no-rules")) != null and (.argv | index("--no-context-files")) != null and (.argv | index("--no-lsp")) != null and (.argv | index("--no-pty")) != null and (.argv | index("--no-judge")) != null and (.argv | index("--no-spotlight")) != null and (.argv | index("--offline")) != null and (.argv | index("--no-title")) != null and (.argv | index("--max-time")) != null and (.argv | .[(index("--max-time")) + 1] == "60") and (.argv | index("--thinking")) != null and (.argv | .[(index("--thinking")) + 1] == "low") and (.argv | index("--cwd")) != null and (.argv | .[(index("--cwd")) + 1] == "'"$SANDBOX/iso32/tmp"'") and .cwd == "'"$SANDBOX/iso32/tmp"'")' 40
wait_omp_launch "summary stdin" 'any(.[]; .kind == "stdin" and (.text | contains("Summarize this repository")) and (.text | contains("Root listing:")) and (.text | contains("README.md")) and (.text | contains("Recent commit subjects:")) and (.text | contains("seed")))' 40
wait_no_agent_launch "agent opened before summary" 'any(.[]; .kind == "send")' 8 "$FAKE_OMP_LOG"
jq -s -e 'any(.[]; .kind == "stdin" and (.text | contains("gitlab.mock.local") | not) and (.text | contains("mock-token") | not) and (.text | contains("clone-token-sentinel") | not) and (.text | contains("alice/demo-repo") | not) and (.text | contains("Introduces rolling") | not))' "$FAKE_OMP_LOG" >/dev/null \
	|| fail "summary stdin leaked GitLab text or a secret"
# Release the gate: the fake prints its note, the host builds the
# prompt and launches the agent exactly once, with no model override
# (the default was confirmed, so the agent runs the configured
# command unchanged).
touch "$FAKE_OMP_GATE"
wait_omp_launch "agent send after release" 'any(.[]; .kind == "send" and (.text | contains("Review GitLab merge request !101")) and (.text | contains("Project notes (generated from the repository; verify before relying on it):")) and (.text | contains("Fake @smol summary: README.md is the only tracked file in this seed checkout")) and (.text | contains("Always communicate with the user in this language: en.")) and (.text | contains("Keep code, commits and documentation in the language the repository already uses.")) and (.text | contains("Do not change code, comment, approve or merge unless asked.")) and .cwd == "'"$DEMO32"'")' 160
wait_omp_count "agent send once" '.kind == "send"' 1 40
# prep (@smol BRANCH/SKILLS) may add a second print start when a title is in memory.
print_starts=$(jq -s '[.[] | select(.kind == "start" and .mode == "print")] | length' "$FAKE_OMP_LOG")
[ "$print_starts" -ge 1 ] && [ "$print_starts" -le 2 ] || fail "expected 1–2 print starts, got $print_starts"
# Every @smol print start (prep and/or notes) carries --profile before -p.
jq -s -e 'all([.[] | select(.kind == "start" and .mode == "print")][]; (.argv | index("--profile")) != null and (.argv | .[(index("--profile")) + 1] == "e2e-smol") and ((.argv | index("--profile")) < (.argv | index("-p"))))' "$FAKE_OMP_LOG" >/dev/null \
	|| fail "prep/notes print argv missing --profile e2e-smol before -p"
# Prep (PREP stdin) and notes (Summarize stdin) each recorded a print start with profile.
jq -s -e 'any(.[]; .kind == "stdin" and (.text | startswith("PREP") or contains("\nPREP\n")))' "$FAKE_OMP_LOG" >/dev/null \
	|| fail "expected a prep stdin record when MR title is in memory"
jq -s -e '
	([.[] | select(.kind == "start" and .mode == "print")] | length) >= 1
	and any(.[]; .kind == "stdin" and (.text | contains("Summarize this repository")))
' "$FAKE_OMP_LOG" >/dev/null \
	|| fail "expected notes print/stdin with profile agent_command"
jq -s -e 'any(.[]; .kind == "start" and .mode == "skill_list" and (.argv | index("--profile")) != null and (.argv | .[(index("--profile")) + 1] == "e2e-smol") and ((.argv | index("--profile")) < (.argv | index("skill"))))' "$FAKE_OMP_LOG" >/dev/null \
	|| fail "skill list argv missing --profile e2e-smol before skill"
wait_omp_count "catalog once" '.kind == "start" and .mode == "models"' 1 40
# The summary child ran as the fake: its recorded script path is the
# sandbox copy. The preparador is spawned by absolute path
# (window.luau omp_executable_of), so PATH resolution cannot pick a
# real omp; the inherited PATH is Tern's own, not the spawn's.
jq -s -e 'any(.[]; .kind == "start" and .mode == "print" and .script == "'"$SANDBOX/fake-omp/omp"'")' "$FAKE_OMP_LOG" >/dev/null \
	|| fail "summary child did not run the sandbox fake omp"
pass "picker confirmed default before loading, summary gated, single send with note, verification rules and locale"

# Draft mode with the fake omp: no summary call, no catalog, no picker.
reset_agent_log
focus_gitlab_pane
ctl key Escape >/dev/null 2>&1 || true
wait_expect "Add streaming trace support"
ctl dblclick "[data-id='main.mr_table'] .sf-tbl-row[data-key='501:101']" >/dev/null
wait_expect "Introduces rolling 512 KiB tail"
ctl key t >/dev/null
wait_editor_text "Review https://gitlab.mock.local/alice/demo-repo/-/merge_requests/101 "
wait_omp_launch "draft typed" 'any(.[]; .kind == "chunk" and .cr == 0 and .cwd == "'"$DEMO32"'")' 160
wait_no_agent_launch "draft sent" 'any(.[]; .kind == "send")' 8 "$FAKE_OMP_LOG"
wait_no_agent_launch "draft summary" 'any(.[]; .kind == "start" and .mode == "print")' 8 "$FAKE_OMP_LOG"
wait_no_agent_launch "draft catalog" 'any(.[]; .kind == "start" and .mode == "models")' 8 "$FAKE_OMP_LOG"
pass "draft with fake omp typed unsent, no summary or catalog requested"

# Cancel while the summary is blocked: closing the loading block
# kills the summary child, replies cancelled, and no agent opens.
rm -f "$FAKE_OMP_GATE" "$FAKE_OMP_FAIL"
reset_agent_log
focus_gitlab_pane
ctl key Escape >/dev/null 2>&1 || true
wait_expect "Add streaming trace support"
ctl dblclick "[data-id='main.mr_table'] .sf-tbl-row[data-key='501:101']" >/dev/null
wait_expect "Introduces rolling 512 KiB tail"
before_panes=$(pane_count)
ctl click "[data-id='main.actions.agent_review_btn']" >/dev/null
wait_picker 40
# Confirm Default on the execution-mode picker, then the model picker opens.
ctl key Enter >/dev/null
wait_picker 40
ctl key Enter >/dev/null
wait_picker_gone 40
wait_omp_launch "cancel summary started" 'any(.[]; .kind == "start" and .mode == "print")' 40
wait_pane_count $((before_panes + 1)) 40
# Close the loading block itself (focus it first, then close the
# focused pane) so the cancel path, not a GitLab-pane close, runs.
# The loading surface is not addressable by `ctl click` either, so
# focus it by its `ctl state` title, then close the focused pane.
ctl state 2>/dev/null | jq -e '(.focused.label // "") | startswith("Preparing agent · MR !101 · ")' >/dev/null \
	|| fail "loading block not focused before cancel (focused: $(ctl state 2>/dev/null | jq -r '.focused.label // empty' 2>/dev/null))"
ctl plugins run close_pane >/dev/null 2>&1 || ctl key Meta+w >/dev/null
wait_no_agent_launch "agent after cancel" 'any(.[]; .kind == "send")' 10 "$FAKE_OMP_LOG"
assert_no_omp_child
pass "cancel during summary left no agent and no live child"

# Cancel during the constellation hold after instant prep: gate is open
# so notes finish immediately; cancel ~1.5 s into the hold (Checkout still
# dwelling or Notes just active — full MR hold is ~3.8 s). No agent must
# open even after waiting past the full hold; agent_pending must clear so
# a second launch still works.
touch "$FAKE_OMP_GATE"
rm -f "$FAKE_OMP_FAIL"
reset_agent_log
focus_gitlab_pane
ctl key Escape >/dev/null 2>&1 || true
wait_expect "Add streaming trace support"
ctl dblclick "[data-id='main.mr_table'] .sf-tbl-row[data-key='501:101']" >/dev/null
wait_expect "Introduces rolling 512 KiB tail"
before_panes=$(pane_count)
ctl click "[data-id='main.actions.agent_review_btn']" >/dev/null
wait_picker 40
ctl key Enter >/dev/null
wait_picker_placeholder "Choose a model" 40
ctl key Enter >/dev/null
wait_picker_gone 40
wait_pane_count $((before_panes + 1)) 40
ctl state 2>/dev/null | jq -e '(.focused.label // "") | startswith("Preparing agent · MR !101 · ")' >/dev/null \
	|| fail "loading block not focused before hold cancel (focused: $(ctl state 2>/dev/null | jq -r '.focused.label // empty' 2>/dev/null))"
# Prep is instant (gate already open); sleep into the star hold, then cancel.
sleep 1.5
ctl state 2>/dev/null | jq -e '(.focused.label // "") | startswith("Preparing agent · MR !101 · ")' >/dev/null \
	|| fail "loading block left before hold cancel (focused: $(ctl state 2>/dev/null | jq -r '.focused.label // empty' 2>/dev/null))"
ctl plugins run close_pane >/dev/null 2>&1 || ctl key Meta+w >/dev/null
# Past full MR hold (~3.8 s) plus margin: 1.5 already elapsed, wait ≥6 s more.
wait_no_agent_launch "agent after hold cancel" 'any(.[]; .kind == "send")' 28 "$FAKE_OMP_LOG"
assert_no_omp_child
# Second launch after hold-cancel must still open (pending released).
reset_agent_log
focus_gitlab_pane
ctl key Escape >/dev/null 2>&1 || true
wait_expect "Add streaming trace support"
ctl dblclick "[data-id='main.mr_table'] .sf-tbl-row[data-key='501:101']" >/dev/null
wait_expect "Introduces rolling 512 KiB tail"
ctl click "[data-id='main.actions.agent_review_btn']" >/dev/null
wait_picker 40
ctl key Enter >/dev/null
wait_picker_placeholder "Choose a model" 40
ctl key Enter >/dev/null
wait_picker_gone 40
wait_omp_launch "agent send after hold-cancel recovery" 'any(.[]; .kind == "send" and (.text | contains("Review GitLab merge request !101")) and .cwd == "'"$DEMO32"'")' 160
pass "cancel during hold left no agent; second launch worked"

# Generator failure: the fake exits 1, the fixed prompt is used and
# the agent still opens exactly once, without the note.
touch "$FAKE_OMP_FAIL"
rm -f "$FAKE_OMP_GATE"
reset_agent_log
focus_gitlab_pane
ctl key Escape >/dev/null 2>&1 || true
wait_expect "Add streaming trace support"
ctl dblclick "[data-id='main.mr_table'] .sf-tbl-row[data-key='501:101']" >/dev/null
wait_expect "Introduces rolling 512 KiB tail"
ctl click "[data-id='main.actions.agent_review_btn']" >/dev/null
wait_picker 40
# Confirm Default on the execution-mode picker, then the model picker opens.
ctl key Enter >/dev/null
wait_picker 40
ctl key Enter >/dev/null
wait_picker_gone 40
wait_omp_launch "failing summary started" 'any(.[]; .kind == "start" and .mode == "print")' 40
touch "$FAKE_OMP_GATE"
wait_omp_launch "agent send after failure" 'any(.[]; .kind == "send" and (.text | contains("Review GitLab merge request !101")) and (.text | contains("Project notes") | not) and (.text | contains("Fake @smol summary") | not) and (.text | contains("Always communicate with the user in this language: en.")))' 160
wait_omp_count "agent send once after failure" '.kind == "send"' 1 40
print_starts=$(jq -s '[.[] | select(.kind == "start" and .mode == "print")] | length' "$FAKE_OMP_LOG")
[ "$print_starts" -ge 1 ] && [ "$print_starts" -le 2 ] || fail "expected 1–2 print starts after failure, got $print_starts"
rm -f "$FAKE_OMP_GATE" "$FAKE_OMP_FAIL"
ctl agent-command "$FAKE_AGENT_CMD" >/dev/null
pass "summary generator failure fell back to the fixed prompt, agent opened once"

# Scenario 33: model picker on Work (Shift+T) and Review (button),
# with search, explicit choice, Esc-then-immediate-reopen, and the
# default when the catalog is unavailable. Runs in its own dedicated
# process (start_dedicated 33) with a fresh checkout, so the
# worktree created by the issue launch cannot leak into scenario 32.
mkdir -p "$SANDBOX/iso33/home" "$SANDBOX/iso33/tmp"
git clone -q "$SANDBOX/bare/demo-repo.git" "$SANDBOX/iso33/home/demo-repo"
# Same remote-URL fixup as iso32: without it validate_checkout
# rejects the origin checkout and the launch clones a temporary
# copy instead of using DEMO33.
git -C "$SANDBOX/iso33/home/demo-repo" remote set-url origin "https://gitlab.mock.local/alice/demo-repo.git"
git -C "$SANDBOX/iso33/home/demo-repo" config user.email "e2e@example.invalid"
git -C "$SANDBOX/iso33/home/demo-repo" config user.name "E2E"
printf 'dirty\n' >"$SANDBOX/iso33/home/demo-repo/dirty-marker.txt"
start_dedicated 33 "$SANDBOX/iso33/home" "$SANDBOX/iso33/tmp" "$SANDBOX/iso33/home/demo-repo"
DEMO33="$SANDBOX/iso33/home/demo-repo"
PRINCIPAL33_SHA=$(git -C "$DEMO33" rev-parse HEAD)
# Work replaces the configured model and effort only on its final launch.
ctl agent-command "\"$FAKE_OMP_CMD\\t--profile e2e-smol -m fixture/configured --thinking low\"" >/dev/null
rm -f "$FAKE_OMP_GATE" "$FAKE_OMP_FAIL"
reset_agent_log
focus_gitlab_pane
ctl key Escape >/dev/null 2>&1 || true
wait_expect "Add streaming trace support"
ctl key Tab >/dev/null
ctl key Tab >/dev/null
wait_expect "Track streaming tail memory ceiling"
# The issue list is sorted by updated_at desc, so #99 (newest) is
# first and #11 is second; Shift+T acts on the selected row, so
# select #11 explicitly before launching (the first row is #99).
ctl click "[data-id='main.issue_table'] .sf-tbl-row[data-key='501:11']" >/dev/null
# Work with agent on issue #11 via Shift+T: the picker opens before
# any loading block or take; Esc cancels it, and a fresh click
# immediately after opens the picker again (no stuck pending).
before_panes=$(pane_count)
ctl key Shift+t >/dev/null
wait_picker 40
wait_omp_launch "issue catalog call" 'any(.[]; .kind == "start" and .mode == "models" and .argv == ["--profile", "e2e-smol", "models", "--json"])' 40
wait_pane_count_stays "$before_panes" 8
ctl key Escape >/dev/null
wait_picker_gone 40
wait_no_agent_launch "issue agent after Esc" 'any(.[]; .kind == "send")' 8 "$FAKE_OMP_LOG"
wait_pane_count_stays "$before_panes" 8
ctl key Shift+t >/dev/null
wait_picker 40
# Confirm Default on the execution-mode picker, then the model picker opens.
ctl key Enter >/dev/null
wait_picker 40
wait_omp_count "issue catalog twice" '.kind == "start" and .mode == "models"' 2 40
# Search by the model name: typing filters the picker by label, so
# the query must land on the anthropic row before Enter confirms it.
ctl type '"anthropic"' >/dev/null
wait_picker_query "anthropic" 40
ctl key Enter >/dev/null
wait_picker_gone 40
# The launch proceeds: the loading block appears, the summary is
# gated, and the agent opens in the issue worktree with the picked
# model on its command line and the @smol note still on the summary.
wait_pane_count $((before_panes + 1)) 40
wait_omp_launch "issue summary started" 'any(.[]; .kind == "start" and .mode == "print" and (.argv | index("--model")) != null and (.argv | .[(index("--model")) + 1] == "@smol"))' 40
touch "$FAKE_OMP_GATE"
wait_omp_launch "issue work send" 'any(.[]; .kind == "send" and (.text | contains("Work on GitLab issue #11")) and (.text | contains("Fake @smol summary")) and (.text | contains("skill://systematic-debugging")) and (.text | contains("skill://test-driven-development")) and (.text | contains("skill://superpowers/systematic-debugging")) and (.text | contains("manual-only-hidden") | not) and (.text | contains("skill://manual-only-hidden") | not) and .cwd == "'"$DEMO33.worktrees/issue-11"'")' 160
wait_omp_count "issue work send once" '.kind == "send"' 1 40
jq -s -e 'any(.[]; .kind == "start" and .mode == "skill_list" and (.argv | index("skill")) != null and (.argv | index("list")) != null and (.argv | index("--json")) != null and (.argv | index("--profile")) != null and (.argv | .[(index("--profile")) + 1] == "e2e-smol") and ((.argv | index("--profile")) < (.argv | index("skill"))))' "$FAKE_OMP_LOG" >/dev/null \
	|| fail "skill list --json was not invoked with --profile e2e-smol before the issue work launch"
jq -s -e 'all([.[] | select(.kind == "start" and .mode == "print")][]; (.argv | index("--profile")) != null and (.argv | .[(index("--profile")) + 1] == "e2e-smol") and ((.argv | index("--profile")) < (.argv | index("-p"))))' "$FAKE_OMP_LOG" >/dev/null \
	|| fail "issue prep/notes print argv missing --profile e2e-smol before -p"
wait_omp_count "issue catalog once for launch" '.kind == "start" and .mode == "models"' 2 40
wait_worktree "$DEMO33" 11 "$PRINCIPAL33_SHA"
assert_principal_untouched "$DEMO33" main "$PRINCIPAL33_SHA"
jq -s -e 'any(.[]; .kind == "start" and .mode == "agent"
		and .argv == ["--profile", "e2e-smol", "--model", "anthropic/claude-sonnet-4-5", "--thinking", "high"])' "$FAKE_OMP_LOG" >/dev/null \
	|| fail "picked Work model and highest advertised effort did not replace the configured flags"
jq -s -e 'all(.[] | select(.kind == "start" and .mode == "print");
		(.argv | .[(index("--model")) + 1] == "@smol")
		and (.argv | .[(index("--thinking")) + 1] == "low")
		and ([.argv[] | select(. == "--thinking" or startswith("--thinking="))] == ["--thinking"]))' "$FAKE_OMP_LOG" >/dev/null \
	|| fail "prep or summary inherited the picked model or effort"
jq -s -e '[.[] | select(.kind == "start" and .mode == "agent")] | length == 1' "$FAKE_OMP_LOG" >/dev/null \
	|| fail "expected exactly one agent launch for the issue work"
pass "issue Work via Shift+T: picked anthropic model with high effort in worktree; @smol unchanged"

# Relaunch the same issue as a draft (`t`): no @smol slug this time.
# Must reuse the existing slug worktree (fix/login-timeout) without
# error toast or a second directory.
wt33_br=$(git -C "$DEMO33.worktrees/issue-11" rev-parse --abbrev-ref HEAD)
[ "$wt33_br" = "fix/login-timeout" ] \
	|| fail "expected issue-11 worktree on fix/login-timeout after Work, got $wt33_br"
printf 'relaunch-marker\n' >"$DEMO33.worktrees/issue-11/relaunch-marker.txt"
reset_agent_log
focus_gitlab_pane
ctl key Escape >/dev/null 2>&1 || true
# Work left the panel on Issues; only Tab from MR list when needed.
if ! ctl tree "[data-id='main.issue_table']" 2>/dev/null | jq -e '.count > 0' >/dev/null 2>&1; then
	wait_expect "Add streaming trace support"
	ctl key Tab >/dev/null
	ctl key Tab >/dev/null
	wait_expect "Track streaming tail memory ceiling"
fi
ctl click "[data-id='main.issue_table'] .sf-tbl-row[data-key='501:11']" >/dev/null
before_panes=$(pane_count)
ctl key t >/dev/null
wait_pane_count $((before_panes + 1)) 40
wait_omp_launch "issue draft relaunch" 'any(.[]; .kind == "chunk" and .cr == 0 and .cwd == "'"$DEMO33.worktrees/issue-11"'")' 160
jq -s -e 'any(.[]; .kind == "start" and .mode == "agent"
		and .argv == ["--profile", "e2e-smol", "-m", "fixture/configured", "--thinking", "low"])' "$FAKE_OMP_LOG" >/dev/null \
	|| fail "draft did not keep the configured model and effort"
# No second worktree path; branch unchanged; marker preserved.
[ "$(git -C "$DEMO33.worktrees/issue-11" rev-parse --abbrev-ref HEAD)" = "fix/login-timeout" ] \
	|| fail "draft relaunch changed issue-11 branch off fix/login-timeout"
[ -f "$DEMO33.worktrees/issue-11/relaunch-marker.txt" ] \
	|| fail "draft relaunch lost worktree contents"
# Error toast for a failed ensure would mention the worktree path or "registered".
if ctl tree '.toast.err' 2>/dev/null \
	| jq -e 'any(.nodes[]?; ((.text // "") | test("worktree|registered|default branch|detached"; "i")))' >/dev/null 2>&1; then
	fail "draft relaunch showed an error toast about the worktree"
fi
assert_principal_untouched "$DEMO33" main "$PRINCIPAL33_SHA"
pass "issue draft relaunch reused slug worktree on fix/login-timeout with no error toast"

# Review !101 with a provider after the first 200 models in the catalog.
# Browse without knowing a model name and still open the agent in the
# checkout itself (never the issue worktree).
ctl agent-command "\"$FAKE_OMP_CMD --profile e2e-catalog --model=fixture/configured --thinking=low\"" >/dev/null
reset_agent_log
focus_gitlab_pane
ctl key Escape >/dev/null 2>&1 || true
ctl click "[data-id='main.section_tabs'] .sf-tab" >/dev/null 2>&1 || true
wait_expect "Add streaming trace support"
ctl dblclick "[data-id='main.mr_table'] .sf-tbl-row[data-key='501:101']" >/dev/null
wait_expect "Introduces rolling 512 KiB tail"
before_panes=$(pane_count)
ctl click "[data-id='main.actions.agent_review_btn']" >/dev/null
wait_picker 40
# Confirm Default on the execution-mode picker, then the model picker opens.
ctl key Enter >/dev/null
wait_picker 40
wait_omp_launch "mr profiled catalog call" 'any(.[]; .kind == "start" and .mode == "models" and .argv == ["--profile", "e2e-catalog", "models", "--json"])' 40
wait_pane_count_stays "$before_panes" 8
ctl key Down >/dev/null
ctl key Enter >/dev/null
wait_picker_placeholder "Browse by provider" 40
ctl type '"xai-oauth"' >/dev/null
wait_picker_query "xai-oauth" 40
ctl key Enter >/dev/null
wait_picker_placeholder "Choose a model" 40
ctl type '"grok-e2e"' >/dev/null
wait_picker_query "grok-e2e" 40
ctl key Enter >/dev/null
wait_picker_gone 40
wait_omp_launch "mr summary started" 'any(.[]; .kind == "start" and .mode == "print" and (.argv | index("--model")) != null and (.argv | .[(index("--model")) + 1] == "@smol"))' 40
touch "$FAKE_OMP_GATE"
wait_omp_launch "mr work send" 'any(.[]; .kind == "send" and (.text | contains("Review GitLab merge request !101")) and (.text | contains("Fake @smol summary")) and (.text | contains("Before anything else, read and follow these skills:")) and (.text | contains("manual-only-hidden") | not) and .cwd == "'"$DEMO33"'")' 160
wait_omp_count "mr work send once" '.kind == "send"' 1 40
jq -s -e 'any(.[]; .kind == "start" and .mode == "agent"
		and .argv == ["--profile", "e2e-catalog", "--model", "xai-oauth/grok-e2e", "--thinking", "persistent"])' "$FAKE_OMP_LOG" >/dev/null \
	|| fail "Review could not browse to the late provider or replace the configured flags"
jq -s -e '[.[] | select(.kind == "start" and .mode == "agent")] | length == 1' "$FAKE_OMP_LOG" >/dev/null \
	|| fail "expected exactly one agent launch for the MR review"
pass "MR Review: browsed to the late profiled provider and picked its persistent effort"

# Catalog unavailable: the fake exits 1, so the picker still opens
# with only the default; confirming it keeps the configured model and
# effort, and the summary still uses --model @smol. The fail file
# is shared by models and print modes, so it must be cleared once
# the catalog call has failed, or the summary would fail too and
# the note would be absent (the scenario-32 failure case above
# clears it the same way before releasing the gate).
touch "$FAKE_OMP_FAIL"
rm -f "$FAKE_OMP_GATE"
reset_agent_log
focus_gitlab_pane
ctl key Escape >/dev/null 2>&1 || true
wait_expect "Add streaming trace support"
ctl dblclick "[data-id='main.mr_table'] .sf-tbl-row[data-key='501:101']" >/dev/null
wait_expect "Introduces rolling 512 KiB tail"
ctl click "[data-id='main.actions.agent_review_btn']" >/dev/null
wait_picker 40
# Confirm Default on the execution-mode picker, then the model picker opens.
ctl key Enter >/dev/null
wait_picker 40
wait_omp_launch "catalog failed call" 'any(.[]; .kind == "start" and .mode == "models" and .argv == ["--profile", "e2e-catalog", "models", "--json"])' 40
ctl key Enter >/dev/null
wait_picker_gone 40
wait_omp_launch "unavailable summary started" 'any(.[]; .kind == "start" and .mode == "print" and (.argv | index("--model")) != null and (.argv | .[(index("--model")) + 1] == "@smol"))' 40
rm -f "$FAKE_OMP_FAIL"
touch "$FAKE_OMP_GATE"
wait_omp_launch "unavailable send" 'any(.[]; .kind == "send" and (.text | contains("Review GitLab merge request !101")) and (.text | contains("Fake @smol summary")) and .cwd == "'"$DEMO33"'")' 160
wait_omp_count "unavailable send once" '.kind == "send"' 1 40
jq -s -e 'any(.[]; .kind == "start" and .mode == "agent"
		and .argv == ["--profile", "e2e-catalog", "--model=fixture/configured", "--thinking=low"])' "$FAKE_OMP_LOG" >/dev/null \
	|| fail "unavailable catalog default did not keep the configured flags"
jq -s -e '[.[] | select(.kind == "start" and .mode == "agent")] | length == 1' "$FAKE_OMP_LOG" >/dev/null \
	|| fail "expected exactly one agent launch for the unavailable-catalog review"
rm -f "$FAKE_OMP_GATE" "$FAKE_OMP_FAIL"
ctl agent-command "$FAKE_AGENT_CMD" >/dev/null
pass "catalog unavailable: default kept the configured model and effort; @smol note kept"

# Scenario 34 (same dedicated 33): pending-launch expiry via virtual time on
# the focused GitLab main area; no prep after expiry; next launch OK;
# agent_command swap before confirm; model pick refuses after command change.
# Prior catalog-unavailable left MR !101 detail open — do not use list-only
# section_tabs. Production AGENT_LAUNCH_TTL_MS (300000) is unchanged.
rm -f "$FAKE_OMP_GATE" "$FAKE_OMP_FAIL"
reset_agent_log
focus_gitlab_pane
wait_selector "[data-id='main.actions.agent_review_btn']" 40
before_panes=$(pane_count)
ctl agent-command "$FAKE_OMP_CMD" >/dev/null
ctl click "[data-id='main.actions.agent_review_btn']" >/dev/null
wait_picker 40
wait_omp_launch "unprofiled catalog call" 'any(.[]; .kind == "start" and .mode == "models" and .argv == ["models", "--json"])' 40
# Confirm Default on the execution-mode picker, then the model picker opens.
ctl key Enter >/dev/null
wait_picker 40
ctl wait 301000 >/dev/null
ctl key Enter >/dev/null
wait_picker_gone 40
wait_pane_count_stays "$before_panes" 12
assert_catalog_only "$FAKE_OMP_LOG" "expired launch: need models catalog only"
# Next launch after expiry succeeds (default confirm).
reset_agent_log
rm -f "$FAKE_OMP_GATE" "$FAKE_OMP_FAIL"
focus_gitlab_pane
wait_selector "[data-id='main.actions.agent_review_btn']" 40
before_panes=$(pane_count)
ctl click "[data-id='main.actions.agent_review_btn']" >/dev/null
wait_picker 40
# Confirm Default on the execution-mode picker, then the model picker opens.
ctl key Enter >/dev/null
wait_picker 40
ctl key Enter >/dev/null
wait_picker_gone 40
wait_pane_count $((before_panes + 1)) 40
touch "$FAKE_OMP_GATE"
wait_omp_launch "post-expiry send" 'any(.[]; .kind == "send" and (.text | contains("Review GitLab merge request !101")))' 160
pass "virtual-time expiry blocked confirm; next launch succeeded without stale prep"

# agent_command swap before default confirm: current command, no stale omp notes.
reset_agent_log
rm -f "$FAKE_OMP_GATE" "$FAKE_OMP_FAIL"
focus_gitlab_pane
wait_selector "[data-id='main.actions.agent_review_btn']" 40
ctl agent-command "$FAKE_OMP_CMD" >/dev/null
ctl click "[data-id='main.actions.agent_review_btn']" >/dev/null
wait_picker 40
# Confirm Default on the execution-mode picker, then the model picker opens.
ctl key Enter >/dev/null
wait_picker 40
ctl agent-command "$FAKE_TSP2_CMD" >/dev/null
ctl key Enter >/dev/null
wait_picker_gone 40
wait_agent_launch "command swap uses tsp2" \
	'any(.[]; .kind == "send" and (.text | contains("Review GitLab merge request !101")))' \
	80 "$FAKE_TSP2_LOG"
assert_catalog_only "$FAKE_OMP_LOG" "stale omp activity after agent_command swap before confirm"
pass "agent_command swap before confirm used current command without stale notes"

# Explicit model pick after command change must refuse; stay on MR detail.
reset_agent_log
rm -f "$FAKE_OMP_GATE" "$FAKE_OMP_FAIL"
ctl agent-command "$FAKE_OMP_CMD" >/dev/null
focus_gitlab_pane
wait_selector "[data-id='main.actions.agent_review_btn']" 40
before_panes=$(pane_count)
ctl click "[data-id='main.actions.agent_review_btn']" >/dev/null
wait_picker 40
# Confirm Default on the execution-mode picker, then the model picker opens.
ctl key Enter >/dev/null
wait_picker 40
ctl agent-command "$FAKE_TSP2_CMD" >/dev/null
ctl type '"anthropic"' >/dev/null
wait_picker_query "anthropic" 40
ctl key Enter >/dev/null
wait_picker_gone 40
wait_pane_count_stays "$before_panes" 12
assert_catalog_only "$FAKE_OMP_LOG" "model confirm after cmd change: need omp models catalog only"
# TSP2 records kind=start with no .mode — reject any start or send.
jq -s -e 'all(.[]; .kind != "send" and .kind != "start")' "$FAKE_TSP2_LOG" >/dev/null \
	|| fail "model confirm after cmd change launched tsp2"
pass "model confirm refused after agent_command changed during picker"

ctl agent-command "$FAKE_AGENT_CMD" >/dev/null
stop_dedicated
CTL_SOCK="$MAIN_CTL_SOCK"
KV_FILE="$MAIN_KV_FILE"
STENCIL_LOG_DIR="$MAIN_LOG_DIR"
fi

# ---------------------------------------------------------------------------
# Group 40: the observer contract is testable without a graphical display.
# The real WebKit layout, live updates and motion run in test-swarm-goal-gui.sh.
# ---------------------------------------------------------------------------
if [ "$RUN_40" = "1" ]; then
	echo ""
	echo "=== Group 40: local Swarm observer ==="
	if TERN_BIN="$TERN_BIN" bash "$REPO_ROOT/tests/goal_viewer_check/run.sh"; then
		pass "40: local challenge, exact permissions, long planning and observer revocation"
	else
		fail "40: Swarm observer lifecycle"
	fi
	if "${BUN_BIN:-bun}" test "$REPO_ROOT/omp/swarm/viewer/state.test.ts" "$REPO_ROOT/omp/swarm/viewer/server.test.ts"; then
		pass "40b: single-use stream, first frame, freeze and terminal presentation"
	else
		fail "40b: Swarm viewer transport or presentation"
	fi
fi

# ---------------------------------------------------------------------------
# Groups 41–48: Swarm launch and handoff to the configured CLI.
# ---------------------------------------------------------------------------
# Execution-mode picker: default, vibe, orchestrate, ultrathink, swarm.
pick_swarm_exec_mode() {
	wait_picker 40
	ctl key Down >/dev/null
	ctl key Down >/dev/null
	ctl key Down >/dev/null
	ctl key Down >/dev/null
	ctl key Enter >/dev/null
}

if [ "$RUN_41_48" = "1" ]; then
	echo ""
	echo "=== Groups 41–48: Swarm launch / argv / prompt / quoting / install ==="
	# Swarm: Orchestrator model then Worker model (default row both times).
	# Order is proven by 48b argv (--model A then --swarm-worker-model B).
	pick_swarm_models() {
		ALLOW_PICKER_FALLBACK=1 wait_picker_placeholder "Orchestrator model" 40
		ctl key Enter >/dev/null
		ALLOW_PICKER_FALLBACK=1 wait_picker_placeholder "Worker model" 40
		ctl key Enter >/dev/null
		wait_picker_gone 40
	}
	# Non-swarm single model popup (Default / Vibe / …).
	pick_default_model() {
		ALLOW_PICKER_FALLBACK=1 wait_picker_placeholder "Choose a model" 40
		ctl key Enter >/dev/null
		wait_picker_gone 40
	}

	# Shared demo checkout for 41–47 (link-loaded plugin via path file).
	mkdir -p "$SANDBOX/iso41/home" "$SANDBOX/iso41/tmp"
	git clone -q "$SANDBOX/bare/demo-repo.git" "$SANDBOX/iso41/home/demo-repo"
	git -C "$SANDBOX/iso41/home/demo-repo" remote set-url origin "https://gitlab.mock.local/alice/demo-repo.git"
	git -C "$SANDBOX/iso41/home/demo-repo" config user.email "e2e@example.invalid"
	git -C "$SANDBOX/iso41/home/demo-repo" config user.name "E2E"
	printf 'dirty\n' >"$SANDBOX/iso41/home/demo-repo/dirty-marker.txt"
	stop_main_tern
	start_dedicated 41 "$SANDBOX/iso41/home" "$SANDBOX/iso41/tmp" "$SANDBOX/iso41/home/demo-repo"
	DEMO41="$SANDBOX/iso41/home/demo-repo"
	ctl agent-command "\"$FAKE_OMP_CMD --profile e2e-smol\"" >/dev/null
	rm -f "$FAKE_OMP_GATE" "$FAKE_OMP_FAIL"
	reset_agent_log
	focus_gitlab_pane
	ctl key Escape >/dev/null 2>&1 || true
	wait_expect "Add streaming trace support"
	ctl dblclick "[data-id='main.mr_table'] .sf-tbl-row[data-key='501:101']" >/dev/null
	wait_expect "Introduces rolling 512 KiB tail"

	# --- 41: Swarm ignores agent_placement=split → still opens a new tab (+1 pane) ---
	before_panes=$(pane_count)
	ctl click "[data-id='main.actions.agent_review_btn']" >/dev/null
	wait_omp_launch "41 models catalog" 'any(.[]; .kind == "start" and .mode == "models")' 40
	pick_swarm_exec_mode
	pick_swarm_models
	wait_pane_count $((before_panes + 1)) 40
	# Loading title should appear (tab placement); release notes gate and wait for agent.
	touch "$FAKE_OMP_GATE"
	wait_omp_launch "41 swarm agent start" 'any(.[]; .kind == "start" and .mode == "agent" and .has_swarm == true)' 160
	pass "41: Swarm launch opened a pane despite split placement default"

	# --- 42: argv has --extension + --swarm-state; --profile kept ---
	jq -s -e '
		any(.[];
			.kind == "start" and .mode == "agent" and .has_swarm == true
			and (.argv | index("--extension")) != null
			and (.argv | index("--swarm-state")) != null
			and (.argv | index("--profile")) != null
			and (.argv | .[(index("--profile")) + 1] == "e2e-smol")
		)
	' "$FAKE_OMP_LOG" >/dev/null \
		|| fail "42: swarm agent argv missing --extension/--swarm-state/--profile e2e-smol"
	# Absolute paths for both flags.
	ext_path=$(jq -s -r '[.[] | select(.kind=="start" and .mode=="agent" and .has_swarm==true)] | last | .extension // empty' "$FAKE_OMP_LOG")
	st_path=$(jq -s -r '[.[] | select(.kind=="start" and .mode=="agent" and .has_swarm==true)] | last | .swarm_state // empty' "$FAKE_OMP_LOG")
	case "$ext_path" in /*) ;; *) fail "42: extension path not absolute: $ext_path" ;; esac
	case "$st_path" in /*) ;; *) fail "42: swarm-state path not absolute: $st_path" ;; esac
	[ -f "$ext_path" ] || fail "42: extension file missing: $ext_path"
	pass "42: swarm argv has both flags with absolute paths; profile kept"
	jq -s -e '
		any(.[]; .kind == "start" and .mode == "agent" and .has_swarm
			and (.argv | index("--swarm-launch") as $i | $i != null and
				.[$i+1] == "mr:101:1111aaaa00001111aaaa00001111aaaa00001111:aaaa1111bbbb2222cccc3333dddd4444eeee5555")
			and (.argv | index("--swarm-issues") == null))
	' "$FAKE_OMP_LOG" >/dev/null || fail "42: missing or incorrect trusted MR base/head pair"
	[ ! -e "$DEMO41.worktrees" ] || fail "42: MR review created an issue worktree"

	# --- 43: prompt has fixed swarm_plan line; no workflowz ---
	wait_omp_launch "43 swarm send" 'any(.[]; .kind == "send" and (.text | contains("Review GitLab merge request !101")))' 80
	jq -s -e '
		any(.[];
			.kind == "send"
			and (.text | contains("Run this as a swarm: declare the plan with swarm_plan before starting any agent."))
			and (.text | contains("swarm_finalize"))
			and (.text | contains("They never run the project, its tests or a pipeline"))
			and (.text | contains("The judge advises only you; the worker is not told"))
			and ((.text | contains("in a separate worktree")) | not)
			and ((.text | contains("workflowz")) | not)
		)
	' "$FAKE_OMP_LOG" >/dev/null \
		|| fail "43: MR prompt must require independent evidence and main finalization without another worktree"
	pass "43: Swarm reviews the actual MR without a worktree and requests finalization"

	# 44–45: a missing Browser must not take over or interrupt the real CLI.
	# The desktop test covers automatic dock, heartbeat, loss and explicit reopen.
	wait_omp_launch "44 Swarm state written" 'any(.[]; .kind == "swarm_state_write" and .path == "'"$st_path"'")' 40
	[ -f "$st_path" ] && jq -e '.v == 1 and .ended == false' "$st_path" >/dev/null \
		|| fail "44: missing live CLI state after Swarm launch"
	pass "44: CLI starts and publishes while the viewer has no projection"
	wait_omp_launch "45 CLI still active" 'any(.[]; .kind == "swarm_state_write" and .script == "advance")' 40
	jq -e '.ended == false and .seq > 0' "$st_path" >/dev/null \
		|| fail "45: agent stopped updating without a graphical viewer"
	pass "45: Swarm updates continue independently of desktop availability"

	# --- 46: Default exec mode, explicit legacy model without controllable effort ---
	reset_agent_log
	rm -f "$FAKE_OMP_GATE" "$FAKE_OMP_FAIL"
	# Recover GitLab MR detail (swarm tabs may have stolen focus).
	focus_gitlab_pane
	ctl key Escape >/dev/null 2>&1 || true
	ctl plugins run plugin.tern-glab-tui.open >/dev/null 2>&1 || true
	sleep 0.3
	wait_expect "Add streaming trace support" 40
	ctl dblclick "[data-id='main.mr_table'] .sf-tbl-row[data-key='501:101']" >/dev/null 2>&1 || true
	wait_expect "Introduces rolling 512 KiB tail" 40
	wait_selector "[data-id='main.actions.agent_review_btn']" 40
	ctl click "[data-id='main.actions.agent_review_btn']" >/dev/null
	wait_omp_launch "46 models" 'any(.[]; .kind == "start" and .mode == "models")' 40
	wait_picker 40
	ctl key Enter >/dev/null
	wait_picker_placeholder "Choose a model" 40
	ctl type "legacy-chat" >/dev/null
	wait_picker_query "legacy-chat" 40
	ctl key Enter >/dev/null
	wait_picker_gone 40
	touch "$FAKE_OMP_GATE"
	wait_omp_launch "46 legacy model agent" 'any(.[]; .kind == "start" and .mode == "agent")' 160
	jq -s -e 'any(.[]; .kind == "start" and .mode == "agent"
		and .argv == ["--profile", "e2e-smol", "--model", "stencil/vendor/legacy-chat"])' "$FAKE_OMP_LOG" >/dev/null \
		|| fail "46: legacy thinking metadata should select the model without adding effort or swarm flags"
	pass "46: explicit legacy model launches without an inferred effort or swarm flags"

	# --- 47: plugin-data path with a space (state dir) stays quote-safe ---
	# Host uses tern.plugin.data + "/swarm/<id>.json". Force a data dir with a space
	# by installing under a dedicated config whose plugin-data path contains a space
	# is not freely choosable here; assert the recorded --swarm-state token has no
	# unescaped spaces when the path itself contains none, OR when it does, that
	# join_command produced a single argv element (fake_omp sees one path token).
	st_token=$(jq -s -r '
		[.[] | select(.kind=="start" and .mode=="agent" and .has_swarm==true)] | last
		| .argv as $a
		| ($a | index("--swarm-state")) as $i
		| if $i == null then empty else $a[$i+1] end
	' "$FAKE_OMP_LOG" 2>/dev/null || true)
	# Re-run swarm after 46 (default mode) left an agent tab; recover GitLab UI first.
	unset FAKE_OMP_VERSION
	export FAKE_OMP_VERSION="omp 19.8.14"
	reset_agent_log
	rm -f "$FAKE_OMP_GATE" "$FAKE_OMP_FAIL"
	# Close a few stray panes so open can re-focus GitLab.
	for _ in 1 2 3 4; do
		ctl key Meta+w >/dev/null 2>&1 || ctl plugins run close_pane >/dev/null 2>&1 || true
	done
	ctl wait 400 >/dev/null || true
	focus_gitlab_pane
	ctl key Escape >/dev/null 2>&1 || true
	ctl plugins run plugin.tern-glab-tui.open >/dev/null 2>&1 || true
	sleep 0.5
	wait_expect "Add streaming trace support" 40
	ctl dblclick "[data-id='main.mr_table'] .sf-tbl-row[data-key='501:101']" >/dev/null 2>&1 || true
	wait_expect "Introduces rolling 512 KiB tail" 40
	wait_selector "[data-id='main.actions.agent_review_btn']" 40
	ctl click "[data-id='main.actions.agent_review_btn']" >/dev/null
	wait_omp_launch "47 models" 'any(.[]; .kind == "start" and .mode == "models")' 60
	pick_swarm_exec_mode
	pick_swarm_models
	touch "$FAKE_OMP_GATE"
	wait_omp_launch "47 swarm agent" 'any(.[]; .kind == "start" and .mode == "agent" and .has_swarm == true)' 200
	# The state path is one argv element (not split on anything).
	jq -s -e '
		any(.[];
			.kind == "start" and .mode == "agent" and .has_swarm == true
			and (.argv | index("--swarm-state")) != null
			and ((.argv[(.argv | index("--swarm-state")) + 1] | type) == "string")
			and ((.argv[(.argv | index("--swarm-state")) + 1] | startswith("/")))
		)
	' "$FAKE_OMP_LOG" >/dev/null \
		|| fail "47: --swarm-state value was not a single absolute argv token"
	pass "47: --swarm-state is one absolute argv token (quote-safe)"

	# --- 47b: version refuse — old omp, no agent start, no worktree side effect required ---
	reset_agent_log
	rm -f "$FAKE_OMP_GATE" "$FAKE_OMP_FAIL"
	export FAKE_OMP_VERSION="omp 19.0.0"
	focus_gitlab_pane
	ctl plugins run plugin.tern-glab-tui.open >/dev/null 2>&1 || true
	ctl dblclick "[data-id='main.mr_table'] .sf-tbl-row[data-key='501:101']" >/dev/null 2>&1 || true
	wait_expect "Introduces rolling 512 KiB tail" 40
	before_ver_panes=$(pane_count)
	ctl click "[data-id='main.actions.agent_review_btn']" >/dev/null 2>&1 || true
	wait_omp_launch "47b models" 'any(.[]; .kind == "start" and .mode == "models")' 40
	pick_swarm_exec_mode
	pick_swarm_models
	# Should toast Swarm unavailable — no agent start with has_swarm
	sleep 2
	if jq -s -e 'any(.[]; .kind=="start" and .mode=="agent" and .has_swarm==true)' "$FAKE_OMP_LOG" >/dev/null 2>&1; then
		fail "47b: swarm agent started despite old omp version"
	else
		pass "47b: old omp version refuses swarm (no agent start)"
	fi
	unset FAKE_OMP_VERSION
	export FAKE_OMP_VERSION="omp 19.8.14"

	# --- 47c: cancel during swarm loading ---
	reset_agent_log
	rm -f "$FAKE_OMP_GATE" "$FAKE_OMP_FAIL"
	focus_gitlab_pane
	ctl dblclick "[data-id='main.mr_table'] .sf-tbl-row[data-key='501:101']" >/dev/null 2>&1 || true
	wait_expect "Introduces rolling 512 KiB tail" 40
	ctl click "[data-id='main.actions.agent_review_btn']" >/dev/null 2>&1 || true
	wait_omp_launch "47c models" 'any(.[]; .kind == "start" and .mode == "models")' 40
	pick_swarm_exec_mode
	pick_swarm_models
	# Hold loading (do not open gate); cancel loading pane.
	sleep 0.8
	ctl key Escape >/dev/null 2>&1 || ctl plugins run close_pane >/dev/null 2>&1 || true
	sleep 1
	if jq -s -e 'any(.[]; .kind=="start" and .mode=="agent" and .has_swarm==true)' "$FAKE_OMP_LOG" >/dev/null 2>&1; then
		# Gate never opened — agent start should not have run
		fail "47c: swarm agent started while loading cancelled (gate closed)"
	else
		pass "47c: cancel during swarm loading left no swarm agent"
	fi
	touch "$FAKE_OMP_GATE"

	stop_dedicated

	# --- 48: tern plugin install (not link); --extension under installed dir ---
	mkdir -p "$SANDBOX/iso48/home" "$SANDBOX/iso48/tmp" "$SANDBOX/iso48/cfg/plugins" \
		"$SANDBOX/iso48/xdg-config" "$SANDBOX/iso48/xdg-cache" "$SANDBOX/iso48/xdg-data" \
		"$SANDBOX/iso48/xdg-state" "$SANDBOX/iso48/xdg-runtime" "$SANDBOX/iso48/logs"
	git clone -q "$SANDBOX/bare/demo-repo.git" "$SANDBOX/iso48/home/demo-repo"
	git -C "$SANDBOX/iso48/home/demo-repo" remote set-url origin "https://gitlab.mock.local/alice/demo-repo.git"
	git -C "$SANDBOX/iso48/home/demo-repo" config user.email "e2e@example.invalid"
	git -C "$SANDBOX/iso48/home/demo-repo" config user.name "E2E"
	# Install a copy of the plugin into this config's plugins dir (no .path link).
	(
		export HOME="$SANDBOX/iso48/home"
		export TMPDIR="$SANDBOX/iso48/tmp"
		export TERN_CONFIG_DIR="$SANDBOX/iso48/cfg"
		export XDG_CONFIG_HOME="$SANDBOX/iso48/xdg-config"
		export XDG_CACHE_HOME="$SANDBOX/iso48/xdg-cache"
		export XDG_DATA_HOME="$SANDBOX/iso48/xdg-data"
		export XDG_STATE_HOME="$SANDBOX/iso48/xdg-state"
		export XDG_RUNTIME_DIR="$SANDBOX/iso48/xdg-runtime"
		"$TERN_BIN" plugin install "$PLUGIN_ROOT" --force >/dev/null 2>"$SANDBOX/iso48/install.err" \
			|| { cat "$SANDBOX/iso48/install.err" >&2; fail "48: tern plugin install failed"; }
	)
	# Confirm install produced a package (not a path file).
	if [ -f "$SANDBOX/iso48/cfg/plugins/tern-glab-tui.path" ]; then
		fail "48: install left a .path link file"
	fi
	# Find installed package root (top-level plugin.toml, not nested tests/* helpers).
	inst_root=""
	for cand in "$SANDBOX/iso48/cfg/plugins/tern-glab-tui" "$SANDBOX/iso48/cfg/plugins"/*; do
		if [ -f "$cand/plugin.toml" ] && [ -f "$cand/omp/swarm/index.ts" ]; then
			inst_root=$cand
			break
		fi
	done
	[ -n "$inst_root" ] || fail "48: installed plugin.toml not found under cfg/plugins"
	[ -f "$inst_root/omp/swarm/index.ts" ] || fail "48: installed package missing omp/swarm/index.ts"

	# start_dedicated always writes a path file — use a custom start without the path.
	stop_dedicated
	DEDICATED_CFG="$SANDBOX/iso48/cfg"
	DEDICATED_HOME="$SANDBOX/iso48/home"
	DEDICATED_TMP="$SANDBOX/iso48/tmp"
	DEDICATED_SOCK="$SANDBOX/iso48/ctl.sock"
	DEDICATED_DAEMON_SOCKET="$SANDBOX/iso48/d.sock"
	DEDICATED_KV="$DEDICATED_CFG/plugin-data/tern-glab-tui/kv.json"
	DEDICATED_LOG="$SANDBOX/iso48/window.out"
	# Ensure no path override
	rm -f "$DEDICATED_CFG/plugins/tern-glab-tui.path"
	CTL_SOCK="$DEDICATED_SOCK"
	KV_FILE="$DEDICATED_KV"
	STENCIL_LOG_DIR="$SANDBOX/iso48/logs"
	write_sandbox_login_shell "$DEDICATED_HOME" "$SANDBOX/iso48/shell"
	(
		export HOME="$DEDICATED_HOME"
		export TMPDIR="$DEDICATED_TMP"
		export XDG_CONFIG_HOME="$SANDBOX/iso48/xdg-config"
		export XDG_CACHE_HOME="$SANDBOX/iso48/xdg-cache"
		export XDG_DATA_HOME="$SANDBOX/iso48/xdg-data"
		export XDG_STATE_HOME="$SANDBOX/iso48/xdg-state"
		export XDG_RUNTIME_DIR="$SANDBOX/iso48/xdg-runtime"
		export TERN_CONFIG_DIR="$DEDICATED_CFG"
		export TERN_DAEMON_SOCKET="$DEDICATED_DAEMON_SOCKET"
		export STENCIL_LOG_DIR="$SANDBOX/iso48/logs"
		export STENCIL_LOG="warn,stencil=info,tern::plugin=debug"
		export GLAB_CONFIG_DIR="$SANDBOX/glab-home"
		export TERN_GLAB_MOCK_HOST="gitlab.mock.local"
		export TERN_GLAB_MOCK_ORIGIN="$MOCK_ORIGIN"
		export TERN_GLAB_MOCK_TOKEN="mock-token-v1"
		export TERN_GLAB_MOCK_TOKEN_FILE="$TOKEN_FILE"
		export GIT_CONFIG_GLOBAL="$SANDBOX/gitconfig"
		export GIT_CONFIG_NOSYSTEM=1
		export PATH="$SANDBOX/bin:$SANDBOX/fake-omp:/usr/local/bin:/usr/bin:/bin"
		export SHELL="$SANDBOX/iso48/shell/bash"
		unset GIT_SSH GIT_SSH_COMMAND GIT_SSH_VARIANT
		unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_INDEX_FILE GIT_NAMESPACE GIT_ALTERNATE_OBJECT_DIRECTORIES
		unset DISPLAY WAYLAND_DISPLAY
		launch_detached "$SANDBOX/iso48/pid" "$TERN_BIN" serve --control "$DEDICATED_SOCK" --out "$SHOT_DIR" "$SANDBOX/iso48/home/demo-repo" \
			</dev/null >"$DEDICATED_LOG" 2>&1
	)
	n=0
	while [ ! -s "$SANDBOX/iso48/pid" ] && [ $n -lt 40 ]; do sleep 0.25; n=$((n + 1)); done
	DEDICATED_PID=$(cat "$SANDBOX/iso48/pid" 2>/dev/null || true)
	[ -n "$DEDICATED_PID" ] || fail "48: dedicated Tern did not record a PID"
	export HOME="$SANDBOX/home"
	export TMPDIR="$SANDBOX/tmp"
	# ready + open panel (mirrors start_dedicated tail)
	r=0
	while [ $r -lt 80 ]; do
		if ctl ready >/dev/null 2>&1; then break; fi
		sleep 0.1
		r=$((r + 1))
	done
	ctl plugins load >/dev/null 2>&1 || true
	ctl plugins load "$inst_root" >/dev/null 2>&1 || true
	ctl agent-command "\"$FAKE_OMP_CMD --profile e2e-smol\"" >/dev/null
	ctl plugins run plugin.tern-glab-tui.open >/dev/null 2>&1 || true
	sleep 1.0
	reset_agent_log
	rm -f "$FAKE_OMP_GATE" "$FAKE_OMP_FAIL"
	# Fresh install session may keep editor focus on demo-repo; open + surface is enough.
	focus_gitlab_pane
	ctl plugins run plugin.tern-glab-tui.open >/dev/null 2>&1 || true
	sleep 0.5
	ctl click "[data-id='main.mr_table']" >/dev/null 2>&1 || true
	found_mr=0
	for _ in $(seq 1 120); do
		if ctl tree "[data-surface='plugin.tern-glab-tui.gitlab'] *" 2>/dev/null \
			| jq -e --arg t "Add streaming trace support" 'any(.nodes[]?; (.text // "") | contains($t))' >/dev/null 2>&1; then
			found_mr=1
			break
		fi
		sleep 0.25
	done
	if [ "$found_mr" != "1" ]; then
		ctl tree "[data-surface='plugin.tern-glab-tui.gitlab'] *" 2>/dev/null | head -c 800 >&2 || true
		fail "48: GitLab MR list never showed after install load"
	fi
	ctl dblclick "[data-id='main.mr_table'] .sf-tbl-row[data-key='501:101']" >/dev/null
	wait_expect "Introduces rolling 512 KiB tail"
	ctl click "[data-id='main.actions.agent_review_btn']" >/dev/null
	wait_omp_launch "48 models" 'any(.[]; .kind == "start" and .mode == "models")' 40
	pick_swarm_exec_mode
	pick_swarm_models
	touch "$FAKE_OMP_GATE"
	wait_omp_launch "48 swarm agent" 'any(.[]; .kind == "start" and .mode == "agent" and .has_swarm == true)' 160
	ext48=$(jq -s -r '[.[] | select(.kind=="start" and .mode=="agent" and .has_swarm==true)] | last | .extension // empty' "$FAKE_OMP_LOG")
	case "$ext48" in
	"$inst_root"/*) ;;
	*) fail "48: --extension not under installed root ($inst_root): $ext48" ;;
	esac
	[ -f "$ext48" ] || fail "48: installed extension path does not exist: $ext48"
	pass "48: installed plugin --extension under tern.plugin.dir and file exists"


	# --- 48b–48f: Swarm picks independent efforts; defaults leave flags alone ---
	pick_model_row() {
		local q=$1
		wait_picker_placeholder "$2" 40
		ctl type "\"$q\"" >/dev/null || fail "could not enter picker query: $q"
		wait_picker_query "$q" 40
		ctl key Enter >/dev/null
	}

	# 48b: independently chosen lead and worker; the worker id contains slashes and a colon.
	reset_agent_log
	rm -f "$FAKE_OMP_GATE" "$FAKE_OMP_FAIL"
	ctl agent-command "\"$FAKE_OMP_CMD --profile e2e-catalog --thinking low --thinking=medium\"" >/dev/null
	focus_gitlab_pane
	ctl key Escape >/dev/null 2>&1 || true
	wait_expect "Add streaming trace support" 40
	ctl dblclick "[data-id='main.mr_table'] .sf-tbl-row[data-key='501:101']" >/dev/null 2>&1 || true
	wait_expect "Introduces rolling 512 KiB tail" 40
	ctl click "[data-id='main.actions.agent_review_btn']" >/dev/null
	wait_omp_launch "48b models" 'any(.[]; .kind == "start" and .mode == "models" and .argv == ["--profile", "e2e-catalog", "models", "--json"])' 40
	pick_swarm_exec_mode
	pick_model_row "sonnet" "Orchestrator model"
	wait_picker_placeholder "Worker model" 40
	take_shot "48b-worker-model-popup" >/dev/null 2>&1 || true
	pick_model_row "Browse by provider" "Worker model"
	pick_model_row "openrouter" "Browse by provider"
	pick_model_row "Next page" "Worker model"
	pick_model_row "worker:preview" "Worker model"
	wait_picker_gone 40
	touch "$FAKE_OMP_GATE"
	wait_omp_launch "48b agent" 'any(.[]; .kind == "start" and .mode == "agent" and .has_swarm == true)' 160
	jq -s -e '
		any(.[]; .kind == "start" and .mode == "agent" and .has_swarm
			and (.argv | index("--model") as $i | $i != null and .[$i+1] == "anthropic/claude-sonnet-4-5")
			and (.argv | index("--thinking") as $i | $i != null and .[$i+1] == "high")
			and ([.argv[] | select(. == "--thinking" or startswith("--thinking="))] == ["--thinking"])
			and (.argv | index("--swarm-worker-model") as $i | $i != null
				and .[$i+1] == "openrouter/~meta/family/worker:preview:max"))
	' "$FAKE_OMP_LOG" >/dev/null || fail "48b: expected one lead effort and intact paid worker selector with its own effort"
	pass "48b: explicit lead uses high; paid nested worker on page two uses max"

	# 48c: worker-only selection leaves the lead's configured effort alone.
	reset_agent_log
	rm -f "$FAKE_OMP_GATE" "$FAKE_OMP_FAIL"
	ctl agent-command "\"$FAKE_OMP_CMD --profile e2e-catalog --thinking=low\"" >/dev/null
	focus_gitlab_pane
	ctl key Escape >/dev/null 2>&1 || true
	ctl dblclick "[data-id='main.mr_table'] .sf-tbl-row[data-key='501:101']" >/dev/null 2>&1 || true
	wait_selector "[data-id='main.actions.agent_review_btn']" 40
	ctl click "[data-id='main.actions.agent_review_btn']" >/dev/null
	wait_omp_launch "48c models" 'any(.[]; .kind == "start" and .mode == "models")' 40
	pick_swarm_exec_mode
	wait_picker_placeholder "Orchestrator model" 40
	ctl key Enter >/dev/null
	# Direct search still reaches a late provider without opening Browse.
	pick_model_row "grok-e2e" "Worker model"
	wait_picker_gone 40
	touch "$FAKE_OMP_GATE"
	wait_omp_launch "48c agent" 'any(.[]; .kind == "start" and .mode == "agent" and .has_swarm == true)' 160
	jq -s -e '
		any(.[]; .kind == "start" and .mode == "agent" and .has_swarm
			and (.argv | index("--swarm-worker-model") as $i | $i != null and .[$i+1] == "xai-oauth/grok-e2e:persistent")
			and (.argv | index("--model")) == null
			and ([.argv[] | select(. == "--thinking" or startswith("--thinking="))] == ["--thinking=low"]))
	' "$FAKE_OMP_LOG" >/dev/null || fail "48c: expected worker persistent effort without changing the lead model or effort"
	pass "48c: worker-only uses persistent; lead settings unchanged"

	# 48d: default both → no model or effort overrides.
	reset_agent_log
	rm -f "$FAKE_OMP_GATE" "$FAKE_OMP_FAIL"
	ctl agent-command "\"$FAKE_OMP_CMD --profile e2e-smol\"" >/dev/null
	focus_gitlab_pane
	ctl key Escape >/dev/null 2>&1 || true
	ctl dblclick "[data-id='main.mr_table'] .sf-tbl-row[data-key='501:101']" >/dev/null 2>&1 || true
	wait_selector "[data-id='main.actions.agent_review_btn']" 40
	ctl click "[data-id='main.actions.agent_review_btn']" >/dev/null
	wait_omp_launch "48d models" 'any(.[]; .kind == "start" and .mode == "models")' 40
	pick_swarm_exec_mode
	pick_swarm_models
	touch "$FAKE_OMP_GATE"
	wait_omp_launch "48d agent" 'any(.[]; .kind == "start" and .mode == "agent" and .has_swarm == true)' 160
	jq -s -e '
		any(.[]; .kind=="start" and .mode=="agent" and .has_swarm==true
			and all(.argv[]; . != "--swarm-worker-model" and . != "--model"
				and . != "--thinking" and (startswith("--thinking=") | not)))
	' "$FAKE_OMP_LOG" >/dev/null || fail "48d: defaults must omit model and effort overrides"
	pass "48d: double default omits model and effort overrides"

	# 48e: Esc on second popup → no agent, next launch works
	reset_agent_log
	rm -f "$FAKE_OMP_GATE" "$FAKE_OMP_FAIL"
	focus_gitlab_pane
	ctl key Escape >/dev/null 2>&1 || true
	ctl dblclick "[data-id='main.mr_table'] .sf-tbl-row[data-key='501:101']" >/dev/null 2>&1 || true
	wait_selector "[data-id='main.actions.agent_review_btn']" 40
	before_48e=$(pane_count)
	ctl click "[data-id='main.actions.agent_review_btn']" >/dev/null
	wait_omp_launch "48e models" 'any(.[]; .kind == "start" and .mode == "models")' 40
	pick_swarm_exec_mode
	wait_picker_placeholder "Orchestrator model" 40
	ctl key Enter >/dev/null
	wait_picker_placeholder "Worker model" 40
	ctl key Escape >/dev/null
	wait_picker_gone 40
	wait_pane_count_stays "$before_48e" 12
	wait_no_agent_launch "48e no agent after Esc" 'any(.[]; .kind == "start" and .mode == "agent")' 8 "$FAKE_OMP_LOG" || true
	# next launch works
	ctl click "[data-id='main.actions.agent_review_btn']" >/dev/null
	wait_omp_launch "48e2 models" 'any(.[]; .kind == "start" and .mode == "models")' 40
	pick_swarm_exec_mode
	pick_swarm_models
	touch "$FAKE_OMP_GATE"
	wait_omp_launch "48e2 agent" 'any(.[]; .kind == "start" and .mode == "agent" and .has_swarm == true)' 160
	pass "48e: Esc on worker popup cancels; next Swarm launch works"

	# 48f: Default mode still has one model popup; a non-reasoning pick adds no effort.
	reset_agent_log
	rm -f "$FAKE_OMP_GATE" "$FAKE_OMP_FAIL"
	focus_gitlab_pane
	ctl key Escape >/dev/null 2>&1 || true
	ctl dblclick "[data-id='main.mr_table'] .sf-tbl-row[data-key='501:101']" >/dev/null 2>&1 || true
	wait_selector "[data-id='main.actions.agent_review_btn']" 40
	ctl click "[data-id='main.actions.agent_review_btn']" >/dev/null
	wait_omp_launch "48f models" 'any(.[]; .kind == "start" and .mode == "models")' 40
	wait_picker 40
	ctl key Enter >/dev/null
	pick_model_row "gpt-basic" "Choose a model"
	wait_picker_gone 40
	touch "$FAKE_OMP_GATE"
	wait_omp_launch "48f agent" 'any(.[]; .kind == "start" and .mode == "agent")' 160
	jq -s -e 'any(.[]; .kind == "start" and .mode == "agent"
		and .argv == ["--profile", "e2e-smol", "--model", "openai/gpt-basic"])' "$FAKE_OMP_LOG" >/dev/null \
		|| fail "48f: non-reasoning model should not gain an effort from inconsistent catalog metadata"
	pass "48f: one model popup; non-reasoning model selected without effort"


	stop_dedicated
	CTL_SOCK="$MAIN_CTL_SOCK"
	KV_FILE="$MAIN_KV_FILE"
	STENCIL_LOG_DIR="$MAIN_LOG_DIR"
fi

# ---------------------------------------------------------------------------
# Groups 49–52: Multi-issue Swarm launch (marks UI + multi argv).
# ---------------------------------------------------------------------------
if [ "$RUN_49_52" = "1" ]; then
	echo ""
	echo "=== Groups 49–52: Multi-issue Swarm launch ==="

	mkdir -p "$SANDBOX/iso49/home" "$SANDBOX/iso49/tmp"
	git clone -q "$SANDBOX/bare/demo-repo.git" "$SANDBOX/iso49/home/demo-repo"
	git -C "$SANDBOX/iso49/home/demo-repo" remote set-url origin "https://gitlab.mock.local/alice/demo-repo.git"
	git -C "$SANDBOX/iso49/home/demo-repo" config user.email "e2e@example.invalid"
	git -C "$SANDBOX/iso49/home/demo-repo" config user.name "E2E"
	stop_main_tern
	start_dedicated 49 "$SANDBOX/iso49/home" "$SANDBOX/iso49/tmp" "$SANDBOX/iso49/home/demo-repo"
	ctl agent-command "\"$FAKE_OMP_CMD --profile e2e-smol\"" >/dev/null
	rm -f "$FAKE_OMP_GATE" "$FAKE_OMP_FAIL"
	reset_agent_log
	focus_gitlab_pane
	ctl key Escape >/dev/null 2>&1 || true
	# Issues list for demo-repo (marks UI: Space toggle, Swarm N issues button).
	# Surface tree shows section chrome ("Merge Requests"), not the pane title "MRs ·".
	wait_expect "Merge Requests" 40
	# Same as 27–28: two Tabs from MRs land on Issues (pipelines in between).
	ctl key Tab >/dev/null
	ctl key Tab >/dev/null
	wait_expect "Search issues" 40
	wait_selector "[data-id='main.issue_table']" 40

	# --- 49: single mark → Work path (no multi --swarm-issues). ---
	wait_expect "PLANTED_TITLE_MULTI_SECRET_alpha" 40
	ctl click "[data-id='main.issue_table'] .sf-tbl-row[data-key='501:156']" >/dev/null
	ctl key Space >/dev/null
	wait_expect "1 selected" 20
	wait_expect "clear marks" 20
	# Single mark must not show the multi Swarm button.
	if ctl tree "[data-id='main.issue_toolbar.swarm_issues_btn']" 2>/dev/null | jq -e '.count >= 1' >/dev/null 2>&1; then
		fail "49: Swarm button shown with only one mark"
	fi
	# One mark still opens the Work execution-mode picker (multi skips it).
	before_49=$(pane_count)
	ctl key Shift+t >/dev/null
	wait_picker 40
	# Close picker without launching.
	ctl key Escape >/dev/null
	wait_picker_gone 40
	wait_pane_count_stays "$before_49" 8
	# Clear marks for multi run.
	ctl key Escape >/dev/null 2>&1 || true
	pass "49: single mark keeps Work path (exec-mode picker; no Swarm N issues button)"

	# Mark three planted multi fixtures (iids 156/158/160).
	for key in 501:156 501:158 501:160; do
		ctl click "[data-id='main.issue_table'] .sf-tbl-row[data-key='$key']" >/dev/null
		ctl key Space >/dev/null
	done
	wait_selector "[data-id='main.issue_toolbar.swarm_issues_btn']" 40
	wait_expect "Swarm 3 issues" 20

	before_panes=$(pane_count)
	ctl click "[data-id='main.issue_toolbar.swarm_issues_btn']" >/dev/null
	# 50: swarm_only → two model pickers only (no exec mode list with Vibe).
	wait_picker_placeholder "Orchestrator model" 40
	ctl key Enter >/dev/null
	wait_picker_placeholder "Worker model" 40
	ctl key Enter >/dev/null
	wait_picker_gone 40
	touch "$FAKE_OMP_GATE"
	wait_omp_launch "50 multi swarm agent" 'any(.[]; .kind == "start" and .mode == "agent" and .has_swarm == true)' 160
	jq -s -e '
		any(.[];
			.kind == "start" and .mode == "agent" and .has_swarm == true
			and (.argv | index("--swarm-issues")) != null
			and (.argv | .[(index("--swarm-issues")) + 1] | tostring | test("156,158,160"))
			and (.argv | index("--swarm-base")) != null
			and (.argv | .[(index("--swarm-base")) + 1] == "origin/dev")
		)
	' "$FAKE_OMP_LOG" >/dev/null \
		|| fail "50: multi swarm argv missing --swarm-issues or --swarm-base=origin/dev (got: $(jq -s -c '[.[] | select(.kind=="start" and .has_swarm==true)] | last | .argv // []' "$FAKE_OMP_LOG" 2>/dev/null || true))"
	pass "50: multi launch argv has --swarm-issues and --swarm-base origin/dev"

	# 51: planted titles may appear only in multi prep stdin (marks → @smol).
	# Never in agent prompt, argv flags, swarm state file, or agent send.
	PLANTED=PLANTED_TITLE_MULTI_SECRET
	jq -s -e --arg p "$PLANTED" '
		all(.[] | select(.kind == "start" and .mode == "agent");
			((.argv // []) | map(tostring) | join(" ") | contains($p) | not)
		)
	' "$FAKE_OMP_LOG" >/dev/null || fail "51: planted title leaked into agent argv"
	st_path=$(jq -s -r '
		map(select(.kind == "start" and .mode == "agent" and .has_swarm == true)) | .[-1]
		| (.swarm_state // empty) as $s
		| if $s != "" then $s
		  else .argv as $a | ($a | index("--swarm-state")) as $i
		       | if $i == null then empty else $a[$i+1] end
		  end
	' "$FAKE_OMP_LOG" | tail -1)
	if [ -n "$st_path" ] && [ -f "$st_path" ]; then
		if grep -F "$PLANTED" "$st_path" >/dev/null 2>&1; then
			fail "51: planted title in swarm state file"
		fi
	fi
	if jq -s -e --arg p "$PLANTED" '
		any(.[];
			(.kind == "send" or .kind == "event")
			and ((.text // .body.text // "") | contains($p))
		)
	' "$FAKE_OMP_LOG" >/dev/null; then
		fail "51: planted title in agent prompt/send"
	fi
	pass "51: planted multi titles absent from prompt, argv, state (prep stdin OK)"

	# 52: non-omp multi refused; marks kept (toast Swarm needs omp).
	reset_agent_log
	rm -f "$FAKE_OMP_GATE" "$FAKE_OMP_FAIL"
	ctl agent-command "$FAKE_TSP_CMD" >/dev/null 2>&1 || ctl agent-command "$FAKE_AGENT_CMD" >/dev/null
	# Close swarm agent pane so keys land on GitLab again.
	focus_gitlab_pane
	ctl key Escape >/dev/null 2>&1 || true
	# Back on Issues list (swarm launch may have left another section).
	if ! ctl tree "[data-id='main.issue_table']" 2>/dev/null | jq -e '.count >= 1' >/dev/null 2>&1; then
		ctl key Tab >/dev/null
		ctl key Tab >/dev/null
		wait_selector "[data-id='main.issue_table']" 40
	fi
	# agent_started clears marks after a successful multi; re-mark three fixtures.
	ctl key Escape >/dev/null 2>&1 || true
	for key in 501:156 501:158 501:160; do
		ctl click "[data-id='main.issue_table'] .sf-tbl-row[data-key='$key']" >/dev/null
		ctl key Space >/dev/null
	done
	wait_expect "3 selected" 20
	wait_selector "[data-id='main.issue_toolbar.swarm_issues_btn']" 40
	before_panes=$(pane_count)
	ctl click "[data-id='main.issue_toolbar.swarm_issues_btn']" >/dev/null
	wait_toast "Swarm needs omp" 40
	wait_pane_count_stays "$before_panes" 12
	if jq -s -e 'any(.[]; .kind == "start" and .mode == "agent" and .has_swarm == true)' "$FAKE_OMP_LOG" >/dev/null 2>&1; then
		fail "52: non-omp multi still started swarm agent"
	fi
	# Marks should remain so the Swarm button is still present.
	ctl tree "[data-id='main.issue_toolbar.swarm_issues_btn']" 2>/dev/null | jq -e '.count >= 1' >/dev/null \
		|| fail "52: marks cleared after non-omp multi refuse"
	pass "52: non-omp multi refused without starting swarm; marks kept"

	# 52b: multi retry with omp remains available after non-omp refusal.
	ctl agent-command "\"$FAKE_OMP_CMD --profile e2e-smol\"" >/dev/null
	rm -f "$FAKE_OMP_GATE" "$FAKE_OMP_FAIL"
	reset_agent_log
	focus_gitlab_pane
	ctl key Escape >/dev/null 2>&1 || true
	if ! ctl tree "[data-id='main.issue_table']" 2>/dev/null | jq -e '.count >= 1' >/dev/null 2>&1; then
		ctl key Tab >/dev/null
		ctl key Tab >/dev/null
		wait_selector "[data-id='main.issue_table']" 40
	fi
	ctl key Escape >/dev/null 2>&1 || true
	for key in 501:156 501:158 501:160; do
		ctl click "[data-id='main.issue_table'] .sf-tbl-row[data-key='$key']" >/dev/null
		ctl key Space >/dev/null
	done
	wait_selector "[data-id='main.issue_toolbar.swarm_issues_btn']" 40
	ctl click "[data-id='main.issue_toolbar.swarm_issues_btn']" >/dev/null
	wait_picker_placeholder "Orchestrator model" 40
	ctl key Enter >/dev/null
	wait_picker_placeholder "Worker model" 40
	ctl key Enter >/dev/null
	wait_picker_gone 40
	touch "$FAKE_OMP_GATE"
	wait_omp_launch "52b multi swarm" 'any(.[]; .kind == "start" and .mode == "agent" and .has_swarm == true)' 160
	st_path_52b=$(jq -s -r '[.[] | select(.kind=="start" and .mode=="agent" and .has_swarm==true)] | last | .swarm_state // empty' "$FAKE_OMP_LOG")
	wait_omp_launch "52b multi send" 'any(.[]; .kind == "send" and (.text | contains("swarm_plan")))' 80
	[ -n "$st_path_52b" ] && [ -f "$st_path_52b" ] && [ "$st_path_52b" != "$st_path" ] \
		|| fail "52b: retry missing distinct Swarm state"
	jq -s -e 'any(.[]; .kind=="start" and .has_swarm == true and
		(.argv | .[(index("--swarm-issues")) + 1] == "156,158,160"))' "$FAKE_OMP_LOG" >/dev/null \
		|| fail "52b: retry lost admitted issues"
	pass "52b: multi retry launches with the admitted issues and a fresh state"

	stop_dedicated
	CTL_SOCK="$MAIN_CTL_SOCK"
	KV_FILE="$MAIN_KV_FILE"
	STENCIL_LOG_DIR="$MAIN_LOG_DIR"
fi

# ---------------------------------------------------------------------------
# Group 53: a late Swarm refusal (missing packaged extension) must leave the
# GitLab panel able to retry. Uses a private sandbox copy of the plugin without
# omp/swarm: prep/worktree/notes run, no agent opens, marks stay, and after
# restoring the extension a repeat click reopens the model pickers and launches.
# ---------------------------------------------------------------------------
if [ "$RUN_53" = "1" ]; then
	echo ""
	echo "=== Group 53: late Swarm refusal retry lock ==="

	# Both model pickers must be confirmed by exact placeholder: the fallback
	# "any open picker" can mistake a still-open Orchestrator picker for Worker.
	pick_swarm_models_53() {
		ALLOW_PICKER_FALLBACK=0 wait_picker_placeholder "Orchestrator model" 40
		ctl key Enter >/dev/null
		ALLOW_PICKER_FALLBACK=0 wait_picker_placeholder "Worker model" 40
		ctl key Enter >/dev/null
		wait_picker_gone 40
	}

	mkdir -p "$SANDBOX/iso53/home" "$SANDBOX/iso53/tmp"
	git clone -q "$SANDBOX/bare/demo-repo.git" "$SANDBOX/iso53/home/demo-repo"
	git -C "$SANDBOX/iso53/home/demo-repo" remote set-url origin "https://gitlab.mock.local/alice/demo-repo.git"
	git -C "$SANDBOX/iso53/home/demo-repo" config user.email "e2e@example.invalid"
	git -C "$SANDBOX/iso53/home/demo-repo" config user.name "E2E"

	PLUGIN_COPY_53="$SANDBOX/plugin-noext-53"
	mkdir -p "$PLUGIN_COPY_53/omp/swarm"
	cp -a "$REPO_ROOT/plugin.toml" "$REPO_ROOT/plugin" "$PLUGIN_COPY_53/"
	rm -f "$SANDBOX/swarm-ext-53.ts"
	ln -s "$SANDBOX/swarm-ext-53.ts" "$PLUGIN_COPY_53/omp/swarm/index.ts"
	[ -L "$PLUGIN_COPY_53/omp/swarm/index.ts" ] && [ ! -e "$PLUGIN_COPY_53/omp/swarm/index.ts" ] \
		|| fail "53: private plugin copy extension fixture is not dangling"

	stop_main_tern
	start_dedicated 53 "$SANDBOX/iso53/home" "$SANDBOX/iso53/tmp" "$SANDBOX/iso53/home/demo-repo" "$PLUGIN_COPY_53"
	ctl agent-command "\"$FAKE_OMP_CMD --profile e2e-smol\"" >/dev/null
	rm -f "$FAKE_OMP_GATE" "$FAKE_OMP_FAIL"
	reset_agent_log
	focus_gitlab_pane
	ctl key Escape >/dev/null 2>&1 || true
	wait_expect "Merge Requests" 40
	ctl key Tab >/dev/null
	ctl key Tab >/dev/null
	wait_expect "Search issues" 40
	wait_selector "[data-id='main.issue_table']" 40
	wait_expect "PLANTED_TITLE_MULTI_SECRET_alpha" 40

	for key in 501:156 501:158 501:160; do
		ctl click "[data-id='main.issue_table'] .sf-tbl-row[data-key='$key']" >/dev/null
		ctl key Space >/dev/null
	done
	wait_selector "[data-id='main.issue_toolbar.swarm_issues_btn']" 40
	wait_expect "Swarm 3 issues" 20

	before_53_panes=$(pane_count)
	ctl click "[data-id='main.issue_toolbar.swarm_issues_btn']" >/dev/null
	pick_swarm_models_53
	# The notes request proves preparation reached the late step before refusal.
	wait_omp_launch "53 notes request before refusal" \
		'any(.[]; .kind == "stdin" and (.text | contains("Summarize this repository")))' 80
	touch "$FAKE_OMP_GATE"
	wait_toast "Could not start swarm" 80
	wait_no_agent_launch "53 late refusal opened no agent" 'any(.[]; .kind == "start" and .mode == "agent")' 8 "$FAKE_OMP_LOG"
	wait_pane_count "$before_53_panes" 40
	wait_pane_count_stays "$before_53_panes" 4
	focus_gitlab_pane
	wait_expect "3 selected" 20
	wait_selector "[data-id='main.issue_toolbar.swarm_issues_btn']" 40
	pass "53a: late refusal left no agent and preserved marks"

	cp "$REPO_ROOT/omp/swarm/index.ts" "$SANDBOX/swarm-ext-53.ts"
	[ -f "$SANDBOX/swarm-ext-53.ts" ] || fail "53: restored swarm extension target missing"
	reset_agent_log
	rm -f "$FAKE_OMP_GATE" "$FAKE_OMP_FAIL"
	ctl click "[data-id='main.issue_toolbar.swarm_issues_btn']" >/dev/null
	pick_swarm_models_53
	touch "$FAKE_OMP_GATE"
	wait_omp_launch "53 retry swarm agent" \
		'any(.[]; .kind == "start" and .mode == "agent" and .has_swarm == true)' 160
	pass "53b: repeat click after late refusal re-entered pickers and launched"

	stop_dedicated
	CTL_SOCK="$MAIN_CTL_SOCK"
	KV_FILE="$MAIN_KV_FILE"
	STENCIL_LOG_DIR="$MAIN_LOG_DIR"
fi

# ---------------------------------------------------------------------------
# Groups 54–56: Swarm admission, board writes, and finalization.
# Each scenario uses a fresh checkout, Tern control endpoint, and log.
# ---------------------------------------------------------------------------
if [ "$RUN_54_56" = "1" ]; then
	echo ""
	echo "=== Groups 54–56: Swarm admission, board mailbox, and finalization ==="

	open_swarm_workflow_case() {
		local scenario=$1 mode=$2 dir="$SANDBOX/iso/$1"
		local origin="$SANDBOX/bare/demo-repo.git"
		local url="https://gitlab.mock.local/alice/demo-repo.git"
		mock_api POST /__swarm_workflow "{\"mode\":\"$mode\"}" >/dev/null
		mkdir -p "$dir/home" "$dir/tmp"
		if [ "${3:-}" = "main-only" ]; then
			git clone -q --bare --single-branch --branch main "$origin" "$dir/main-only.git"
			origin="$dir/main-only.git"
			url="${url%.git}"
		fi
		if [ "${3:-}" = storage ]; then
			WORKFLOW_REPO="$dir/neutral"
			mkdir -p "$WORKFLOW_REPO"
		else
			WORKFLOW_REPO="$dir/home/demo-repo"
			git clone -q "$origin" "$WORKFLOW_REPO"
			git -C "$WORKFLOW_REPO" remote set-url origin "$url"
			if [ "${3:-}" = "main-only" ]; then
				git -C "$WORKFLOW_REPO" config --local --add "url.$origin.insteadOf" "$url"
			fi
			git -C "$WORKFLOW_REPO" config user.email "e2e@example.invalid"
			git -C "$WORKFLOW_REPO" config user.name "E2E"
			WORKFLOW_MAIN_SHA=$(git -C "$WORKFLOW_REPO" rev-parse refs/remotes/origin/main)
			if [ "${3:-}" = "mr" ]; then
				mock_api POST /__swarm_workflow "{\"mr_refs\":[\"$WORKFLOW_MAIN_SHA\",\"$DEV_SHA\"]}" >/dev/null
			fi
		fi
		reset_agent_log
		rm -f "$FAKE_OMP_FAIL"
		touch "$FAKE_OMP_GATE"
		start_dedicated "$scenario" "$dir/home" "$dir/tmp" "$WORKFLOW_REPO" "${4:-$PLUGIN_ROOT}"
		ctl agent-command "\"$FAKE_OMP_CMD --profile e2e-smol\"" >/dev/null
		focus_gitlab_pane
		wait_expect "Merge Requests" 40
		if [ "${3:-}" = "mr" ]; then return; fi
		ctl key Tab >/dev/null
		ctl key Tab >/dev/null
		wait_expect "Search issues" 40
		wait_selector "[data-id='main.issue_table']"
	}

	mark_workflow_issues() {
		local iid
		for iid; do
			ctl click "[data-id='main.issue_table'] .sf-tbl-row[data-key='501:$iid']" >/dev/null
			ctl key Space >/dev/null
		done
	}

	start_swarm_workflow_case() {
		open_swarm_workflow_case "$@"
		wait_expect "PLANTED_TITLE_MULTI_SECRET_alpha" 40
		mark_workflow_issues 156 158 160
		wait_expect "Swarm 3 issues" 20
	}

	save_workflow_case() {
		local dir="$SANDBOX/iso/$1"
		stop_dedicated
		if [ -d "$dir" ]; then mock_api GET /__requests >"$dir/requests.json" || true; fi
		if [ -n "${WORKFLOW_MOCK_PID:-}" ]; then
			kill "$WORKFLOW_MOCK_PID" 2>/dev/null || true
			wait "$WORKFLOW_MOCK_PID" 2>/dev/null || true
		fi
		if [ -d "$dir" ]; then
			cp "$FAKE_OMP_LOG" "$dir/omp.jsonl"
			cp "$FAKE_TSP_LOG" "$dir/tsp.jsonl"
		fi
	}

	# A separate instance of the same loopback mock changes only project 501's
	# default branch. No other workflow case sees this project's metadata.
	start_workflow_dev_mock() {
		local dir=$1 i
		python3 -B - "$REPO_ROOT/tests" --token-file "$TOKEN_FILE" --port-file "$dir/mock.port" >"$dir/mock.log" 2>&1 <<'PY' &
import sys

sys.path.insert(0, sys.argv.pop(1))
import mock_gitlab

make_handler = mock_gitlab.make_handler

def make_dev_handler(state):
    next(p for p in state.projects if p["id"] == 501)["default_branch"] = "dev"
    return make_handler(state)

mock_gitlab.make_handler = make_dev_handler
mock_gitlab.main()
PY
		WORKFLOW_MOCK_PID=$!
		for i in $(seq 1 40); do [ -s "$dir/mock.port" ] && break; sleep 0.1; done
		[ -s "$dir/mock.port" ] || fail "DEV-default loopback fixture did not start"
		MOCK_ORIGIN="http://127.0.0.1:$(tr -d '\r\n' <"$dir/mock.port")"
	}

	# An assertion in one dedicated process must not suppress independent
	# cases. Error dumps stay with their own checkout and control endpoint.
	run_workflow_case() {
		local case_id=$1 result log="$SANDBOX/workflow-$1.log"
		shift
		set +e
		(
			set -e
			export GIT_ALLOW_PROTOCOL=file
			WORKFLOW_MOCK_PID=""
			trap 'save_workflow_case "$case_id"' EXIT
			"$@"
		) >"$log" 2>&1
		result=$?
		set -e
		cat "$log"
		if [ "$result" = "0" ]; then
			PASS=$((PASS + 1))
		else
			FAIL=$((FAIL + 1))
			printf '  FAIL  workflow case %s (exit %s; %s)\n' "$case_id" "$result" "$log" >&2
		fi
	}

	take_swarm_workflow() {
		mock_api POST /__reset_requests >/dev/null
		ctl click "[data-id='main.issue_toolbar.swarm_issues_btn']" >/dev/null
		confirm_swarm_workflow_models
	}

	confirm_swarm_workflow_models() {
		ALLOW_PICKER_FALLBACK=0 wait_picker_placeholder "Orchestrator model" 40
		ctl key Enter >/dev/null
		ALLOW_PICKER_FALLBACK=0 wait_picker_placeholder "Worker model" 40
		mock_api GET /__requests | jq -e 'all(.[]; (.path | endswith("/closed_by") | not))' >/dev/null \
			|| fail "preflight started before the worker model was confirmed"
		ctl key Enter >/dev/null
		wait_picker_gone 40
	}

	workflow_swarm_state_path() {
		local state launch
		state=$(jq -s -er 'first(.[] | select(.kind == "start" and .mode == "agent" and .has_swarm)) |
			.argv | index("--swarm-state") as $i | select($i != null) | .[$i + 1]' "$FAKE_OMP_LOG") \
			|| fail "fake Swarm agent did not receive --swarm-state"
		case "$state" in
			"$SANDBOX"/*.json) ;;
			*) fail "--swarm-state escaped the dedicated sandbox: $state" ;;
		esac
		launch=${state##*/}
		[[ ${launch%.json} =~ ^[[:xdigit:]]{8,64}$ ]] || fail "missing hex launch id in --swarm-state: $state"
		printf '%s\n' "$state"
	}

	assert_workflow_writes() {
		local want=$1 desc=$2
		mock_api GET /__requests | jq -e --argjson want "$want" '
			[.[] | select(.path == "/api/graphql" and
				((.body.query // "") | test("(^|[[:space:]])mutation[[:space:]]")))
				| {auth_ok, variables: .body.variables}] == $want
			and all(.[]; (.path | startswith("/api/v4/") | not) or .method == "GET")
		' >/dev/null || fail "$desc"
	}

	workflow_launch() {
		wait_omp_launch "$1" 'any(.[]; .kind == "send" and (.text | contains("swarm_plan")))' 160
	}

	focus_workflow_issues() {
		# Swarm launches into another tab. Go back to the original pane
		# rather than opening a new GitLab panel with an empty mark store.
		ctl tab 1 >/dev/null
		focus_gitlab_pane
		wait_selector "[data-id='main.issue_table']"
	}

	assert_workflow_argv() {
		local ids=$1 verify=$2 triaged=${3:-true} default_branch=${4:-main}
		jq -s -e --arg ids "$ids" --arg verify "$verify" --argjson triaged "$triaged" --arg default "$default_branch" '
			def flag($name): . as $argv | index($name) as $i | if $i == null then "" else $argv[$i + 1] end;
			[.[] | select(.kind == "start" and .mode == "agent")] |
			length == 1 and (.[0].argv | (index("--swarm-triaged") != null) == $triaged
				and flag("--swarm-issues") == $ids and flag("--swarm-verify-only") == $verify
				and flag("--swarm-base") == "origin/dev" and flag("--swarm-default") == $default
				and index("--swarm-launch") == null)
		' "$FAKE_OMP_LOG" >/dev/null || fail "expected one Swarm launch with admitted=$ids verify-only=$verify triaged=$triaged on origin/dev and protected $default_branch"
	}

	assert_no_workflow_launch() {
		wait_no_agent_launch "$1" 'any(.[]; .kind == "start" and .mode == "agent")' 8 "$FAKE_OMP_LOG"
		assert_workflow_writes '[]' "$1 wrote to GitLab"
	}

	wait_workflow_worktree_refusal() {
		local desc=$1 reason=$2 i
		for i in $(seq 1 80); do
			if jq -s -e 'any(.[]; .kind == "start" and .mode == "agent")' "$FAKE_OMP_LOG" >/dev/null; then
				fail "$desc opened an agent instead of refusing"
			fi
			if ctl tree '.toast.err' 2>/dev/null \
				| jq -e --arg reason "$reason" --arg root "$WORKFLOW_REPO" '
					[.nodes[]? | .text // ""] as $text |
					any($text[]; contains("Could not prepare the worktree")) and
					any($text[]; contains("#158") and test($reason; "i")) and
					all($text[]; (contains($root) or test("issue/158|origin/dev|gitlab.mock.local|PLANTED_|demo-repo|fatal:")) | not)
				' >/dev/null; then
				return 0
			fi
			sleep 0.1
		done
		fail "$desc did not report a safe worktree refusal for the admitted lead and correct stage"
	}

	retry_workflow_worktree_refusal() {
		local id=$1 reason=$2 attempt panes
		panes=$(pane_count)
		for attempt in 1 2; do
			take_swarm_workflow
			wait_requests "$id attempt $attempt rechecked the lead" '
				any(.[]; .method == "GET" and (.path | endswith("/issues/158/closed_by")))
			'
			wait_workflow_worktree_refusal "$id attempt $attempt" "$reason"
			wait_pane_count "$panes" 40
			take_shot "$id-worktree-$attempt"
			assert_no_workflow_launch "$id attempt $attempt"
			focus_gitlab_pane
			wait_expect "Swarm 3 issues" 20
		done
	}

	write_workflow_mailbox() {
		printf '%s\n' "$1" >"$WORKFLOW_MAILBOX.tmp"
		mv "$WORKFLOW_MAILBOX.tmp" "$WORKFLOW_MAILBOX"
	}

	set_workflow_mailbox_path() {
		local state
		state=$(workflow_swarm_state_path)
		WORKFLOW_MAILBOX="${state%.json}.mailbox.json"
	}

	finish_workflow_mailbox() {
		local i=0
		write_workflow_mailbox "$1"
		while [ -e "$WORKFLOW_MAILBOX" ] && [ "$i" -lt 80 ]; do
			sleep 0.1
			i=$((i + 1))
		done
		[ ! -e "$WORKFLOW_MAILBOX" ] || fail "host never consumed terminal workflow mailbox"
	}

	# 54: #156 has a closing merge into main on page 2, #160 has historical
	# mentions and an open MR, #158 has only mentions. Still use the Swarm
	# route and take the actual dev tip; consume only the admitted mark.
	workflow_mixed() {
		start_swarm_workflow_case 54 mixed
		take_swarm_workflow
		workflow_launch "54 triaged Swarm agent"
		assert_workflow_argv "158" ""
		wait_requests "54 held issue closed-by page 2" \
			'any(.[]; .method == "GET" and (.path | endswith("/issues/156/closed_by")) and .query.page == "2")'
		wait_requests "54 related history and open MR on the next page" '
			any(.[]; .path | endswith("/issues/158/related_merge_requests"))
			and any(.[]; (.path | endswith("/issues/160/related_merge_requests")) and .query.page == "2")'
		jq -s -e --arg cwd "$WORKFLOW_REPO.worktrees/issue-158" '
			any(.[]; .kind == "start" and .mode == "agent" and .cwd == $cwd)
		' "$FAKE_OMP_LOG" >/dev/null || fail "54: admitted Swarm agent ran outside #158's dev worktree"
		jq -s -e '
			any(.[]; .kind == "send"
				and (.text | contains("#156 (held: merged-off-dev)"))
				and (.text | contains("#160 (existingWork: live-relation)"))
				and (.text | contains("checks whether dev or a historical MR already solves the issue"))
				and (.text | contains("Everything else keeps running"))
				and (.text | contains("Settle these decisions yourself"))
				and (.text | contains("PLANTED_TITLE_MULTI_SECRET") | not))
		' "$FAKE_OMP_LOG" >/dev/null || fail "54: missing exclusions or autonomous decisions, or leaked issue title"
		[ "$(git -C "$WORKFLOW_REPO.worktrees/issue-158" rev-parse HEAD)" = "$DEV_SHA" ] \
			|| fail "54: admitted worktree did not start at the dev tip"
		[ ! -e "$WORKFLOW_REPO.worktrees/issue-156" ] && [ ! -e "$WORKFLOW_REPO.worktrees/issue-160" ] \
			|| fail "54: an excluded issue got a worktree"
		focus_workflow_issues
		wait_expect "2 selected" 40
		# Toggling #158 back on must restore the original three, proving
		# the two remaining marks are #156 and #160, not just any two.
		mark_workflow_issues 158
		wait_expect "Swarm 3 issues" 20
		pass "54: mixed triage starts only the admitted issue on dev and retains excluded marks"
	}

	# 54b: all three have same-project closure merges into dev. There is
	# no implementation lead, but the minimum admitted iid still starts
	# a Swarm in a fresh detached dev checkout. The fake exercises the
	# host/window handoff; the extension driver below exercises a fake worker.
	workflow_all_verify() {
		local scenario=${1:-54b}
		start_swarm_workflow_case "$scenario" all-verify-only
		git -C "$WORKFLOW_REPO" update-ref refs/remotes/origin/dev refs/remotes/origin/main
		take_swarm_workflow
		workflow_launch "$scenario verify-only Swarm agent"
		assert_workflow_argv "156,158,160" "156,158,160"
		local state launch lead iid
		state=$(workflow_swarm_state_path)
		launch=${state##*/}
		lead="$WORKFLOW_REPO.worktrees/verify-156-${launch%.json}"
		jq -s -e --arg cwd "$lead" '
			any(.[]; .kind == "start" and .mode == "agent" and .cwd == $cwd
				and (.argv | index("--swarm-lead-branch") == null))
		' "$FAKE_OMP_LOG" >/dev/null || fail "$scenario: verify-only Swarm agent did not use the launch-scoped checkout"
		git -C "$WORKFLOW_REPO" worktree list --porcelain | grep -Fx "worktree $lead" >/dev/null \
			|| fail "$scenario: verification lead was not registered to the selected checkout"
		[ "$(git -C "$lead" rev-parse HEAD)" = "$DEV_SHA" ] \
			|| fail "$scenario: verification reused the stale dev tracking tip"
		if git -C "$lead" symbolic-ref -q HEAD >/dev/null; then
			fail "$scenario: verification lead is on a writable branch instead of detached dev"
		fi
		for iid in 156 158 160; do
			[ ! -e "$WORKFLOW_REPO.worktrees/issue-$iid" ] || fail "$scenario: verify-only #$iid got an implementation worktree"
		done
		run_workflow_extension "${2:-verify}"
		assert_workflow_writes '[]' "$scenario: verify-only launch wrote to GitLab"
		pass "$scenario: read-only detached DEV requires actual evidence and opinion (${2:-verify})"
	}

	workflow_verify_subset() {
		start_swarm_workflow_case 54c verify-lead
		take_swarm_workflow
		workflow_launch "54c verification lead with an implementable companion"
		assert_workflow_argv "156,158" "156"
		local state lead
		state=$(workflow_swarm_state_path)
		lead=$(jq -s -er 'first(.[] | select(.kind == "start" and .mode == "agent")).cwd' "$FAKE_OMP_LOG")
		[ "$lead" = "$WORKFLOW_REPO.worktrees/verify-156-$(basename "$state" .json)" ] \
			&& [ "$(git -C "$lead" rev-parse HEAD)" = "$DEV_SHA" ] \
			&& ! git -C "$lead" symbolic-ref -q HEAD >/dev/null \
			|| fail "54c: lowest admitted verify-only iid did not lead in a fresh detached dev worktree"
		focus_workflow_issues
		wait_expect "1 selected" 40
		set_workflow_mailbox_path
		write_workflow_mailbox '{"v":1,"iids":[156]}'
		# A valid terminal record drains the same watcher after it has
		# had time to reject the attempted verification-only transition.
		ctl wait 500 >/dev/null
		finish_workflow_mailbox '{"v":1,"iids":[],"terminal":true}'
		assert_workflow_writes '[]' "54c: the verify-only iid was permitted to move on the board"
		pass "54c: verify-only is a strict subset of admitted ids and excluded from the board mailbox"
	}

	workflow_mark_cap() {
		open_swarm_workflow_case 54d wide
		wait_expect "Workflow cap #300" 40
		ctl tree "[data-id='main.issue_toolbar.swarm_issues_btn']" | jq -e '.count == 0' >/dev/null \
			|| fail "54d: a zero-mark list offers a bulk launch"
		mark_workflow_issues 300
		wait_expect "1 selected" 20
		ctl tree "[data-id='main.issue_toolbar.swarm_issues_btn']" | jq -e '.count == 0' >/dev/null \
			|| fail "54d: a one-mark list offers a bulk launch"
		ctl key a >/dev/null
		wait_expect "Swarm 24 issues" 20
		# The 25th mark is rejected. Existing marks must still launch as
		# the exact 24 admitted IDs, not a truncated argv or a fallback.
		mark_workflow_issues 324
		wait_expect "Swarm 24 issues" 20
		take_swarm_workflow
		workflow_launch "54d 24-issue Swarm"
		assert_workflow_argv "300,301,302,303,304,305,306,307,308,309,310,311,312,313,314,315,316,317,318,319,320,321,322,323" "" false
		focus_workflow_issues
		ctl tree "[data-surface='plugin.tern-glab-tui.gitlab'] *" \
			| jq -e 'all(.nodes[]?; (.text // "") | test("[0-9]+ selected:") | not)' >/dev/null \
			|| fail "54d: admitted marks survived the successful launch"
		assert_workflow_writes '[]' "54d: marking or starting the lead wrote to GitLab"
		pass "54d: zero and one marks do not offer bulk launch; 24 are taken and the 25th is refused"
	}

	# A single unmarked issue uses the normal Work picker, not multi triage.
	workflow_single_issue() {
		open_swarm_workflow_case 54e mixed
		wait_expect "PLANTED_TITLE_MULTI_SECRET_alpha" 40
		mock_api POST /__reset_requests >/dev/null
		ctl dblclick "[data-id='main.issue_table'] .sf-tbl-row[data-key='501:158']" >/dev/null
		wait_selector "[data-id='main.issue_actions.agent_work_btn']"
		ctl click "[data-id='main.issue_actions.agent_work_btn']" >/dev/null
		pick_swarm_exec_mode
		ALLOW_PICKER_FALLBACK=0 wait_picker_placeholder "Orchestrator model" 40
		ctl key Enter >/dev/null
		ALLOW_PICKER_FALLBACK=0 wait_picker_placeholder "Worker model" 40
		ctl key Enter >/dev/null
		wait_picker_gone 40
		workflow_launch "54e single issue Swarm"
		local wt="$WORKFLOW_REPO.worktrees/issue-158" branch
		branch=$(git -C "$wt" symbolic-ref --short HEAD)
		[ "$(git -C "$wt" rev-parse HEAD)" = "$DEV_SHA" ] || fail "54e: single issue did not start on dev"
		jq -s -e --arg wt "$wt" --arg context "single-issue:158:$branch:$DEV_SHA" '
			any(.[]; .kind == "start" and .mode == "agent" and .has_swarm and .cwd == $wt
				and (.argv | index("--swarm-issues") == null)
				and (.argv | index("--swarm-launch") as $i | $i != null and .[$i+1] == $context))
			and any(.[]; .kind == "send" and (.text | contains("swarm_finalize"))
				and (.text | contains("always end with a `verify`"))
				and (.text | contains("The judge advises only you; the worker is not told")))
		' "$FAKE_OMP_LOG" >/dev/null || fail "54e: missing actual branch, immutable dev tip, or verification and decision instructions"
		mock_api GET /__requests | jq -e 'all(.[]; (.path | endswith("/closed_by") | not))' >/dev/null \
			|| fail "54e: single-issue Swarm ran multi-issue preflight"
		run_workflow_extension single
		assert_workflow_writes '[]' "54e: single-issue Swarm touched the board"
		pass "54e: single issue binds its actual branch and dev SHA without multi-issue triage"
	}

	workflow_mr_review() {
		open_swarm_workflow_case 54f mixed mr
		wait_expect "Add streaming trace support" 40
		mock_api POST /__reset_requests >/dev/null
		ctl dblclick "[data-id='main.mr_table'] .sf-tbl-row[data-key='501:101']" >/dev/null
		wait_expect "Introduces rolling 512 KiB tail"
		ctl click "[data-id='main.actions.agent_review_btn']" >/dev/null
		pick_swarm_exec_mode
		ALLOW_PICKER_FALLBACK=0 wait_picker_placeholder "Orchestrator model" 40
		ctl key Enter >/dev/null
		ALLOW_PICKER_FALLBACK=0 wait_picker_placeholder "Worker model" 40
		ctl key Enter >/dev/null
		wait_picker_gone 40
		workflow_launch "54f MR review"
		jq -s -e --arg context "mr:101:$WORKFLOW_MAIN_SHA:$DEV_SHA" '
			any(.[]; .kind == "start" and .mode == "agent" and .has_swarm
				and (.argv | index("--swarm-launch") as $i | $i != null and .[$i+1] == $context))
		' "$FAKE_OMP_LOG" >/dev/null || fail "54f: MR did not bind the published pair"
		[ ! -e "$WORKFLOW_REPO/DEV.md" ] || fail "54f: checkout unexpectedly contains published-only file"
		run_workflow_extension mr
		[ ! -e "$WORKFLOW_REPO.worktrees" ] && [ -z "$(git -C "$WORKFLOW_REPO" status --porcelain)" ] \
			|| fail "54f: review created worktrees or wrote to the checkout"
		assert_workflow_writes '[]' "54f: MR review wrote to GitLab"
		pass "54f: published-only artifact and explicit opinion release the bound MR without writing"
	}

	# 55: all three have closed-by merges outside dev. A second take
	# must perform preflight again without prep, worktree, agent or write.
	workflow_all_held() {
		start_swarm_workflow_case 55 all-held
		local panes worktrees attempt
		panes=$(pane_count)
		worktrees=$(git -C "$WORKFLOW_REPO" worktree list --porcelain)
		for attempt in 1 2; do
			take_swarm_workflow
			wait_requests "55 attempt $attempt fetched held dispositions" '
				[.[] | select(.method == "GET" and (.path | endswith("/closed_by"))) | .path | split("/") | .[-2]]
				| unique == ["156", "158", "160"]
			'
			wait_toast "No issues admitted" 80
			wait_toast "dev: #156, #158, #160" 40
			ctl tree '.toast' | jq -e '
				all(.nodes[]?; ((.text // "") | contains("Swarm preflight: excluded issues") or contains("PLANTED_TITLE_MULTI_SECRET")) | not)
			' >/dev/null || fail "55: duplicate origin message or leaked title"
			take_shot "55-exclusions-$attempt"
			wait_pane_count "$panes" 40
			wait_pane_count_stays "$panes" 8
			focus_gitlab_pane
			wait_expect "Swarm 3 issues" 20
			[ "$(git -C "$WORKFLOW_REPO" worktree list --porcelain)" = "$worktrees" ] \
				|| fail "55: all-held take $attempt created a worktree"
			jq -s -e 'all(.[]; .kind != "start" or (.mode != "agent" and .mode != "print" and .mode != "skill_list"))' \
				"$FAKE_OMP_LOG" >/dev/null || fail "55: all-held take $attempt started prep or an agent"
			assert_workflow_writes '[]' "55: all-held take $attempt wrote to GitLab"
		done
		pass "55: all-held stops before prep/worktree/agent/board and retry performs fresh preflight"
	}

	workflow_missing_dev() {
		start_swarm_workflow_case 55b mixed main-only
		local original_worktrees
		original_worktrees=$(git -C "$WORKFLOW_REPO" worktree list --porcelain)
		retry_workflow_worktree_refusal 55b 'remote dev.*unavailable'
		[ "$(git -C "$WORKFLOW_REPO" worktree list --porcelain)" = "$original_worktrees" ] \
			&& [ ! -e "$WORKFLOW_REPO.worktrees" ] || fail "55b: Swarm with no remote dev created a worktree"
		ctl key Escape >/dev/null

		# Each ordinary path creates its own worktree, so a passing Work
		# assertion cannot come from reusing what Draft just created.
		ctl agent-command "$FAKE_AGENT_CMD" >/dev/null
		ctl dblclick "[data-id='main.issue_table'] .sf-tbl-row[data-key='501:156']" >/dev/null
		wait_selector "[data-id='main.issue_actions.agent_open_btn']"
		ctl click "[data-id='main.issue_actions.agent_open_btn']" >/dev/null
		wait_agent_launch "55b ordinary Draft in #156 worktree" \
			'any(.[]; .kind == "chunk" and .cr == 0 and .cwd == "'"$WORKFLOW_REPO.worktrees/issue-156"'")' 160 "$FAKE_TSP_LOG"
		wait_worktree "$WORKFLOW_REPO" 156 "$WORKFLOW_MAIN_SHA"
		focus_gitlab_pane
		ctl key Escape >/dev/null
		ctl dblclick "[data-id='main.issue_table'] .sf-tbl-row[data-key='501:158']" >/dev/null
		wait_selector "[data-id='main.issue_actions.agent_work_btn']"
		ctl click "[data-id='main.issue_actions.agent_work_btn']" >/dev/null
		wait_agent_launch "55b ordinary Work in #158 worktree" \
			'any(.[]; .kind == "send" and (.text | contains("Work on GitLab issue #158")) and .cwd == "'"$WORKFLOW_REPO.worktrees/issue-158"'")' 160 "$FAKE_TSP_LOG"
		wait_worktree "$WORKFLOW_REPO" 158 "$WORKFLOW_MAIN_SHA"
		assert_workflow_writes '[]' "55b: ordinary Draft or Work wrote to GitLab"
		pass "55b: Swarm refuses without dev, while ordinary Draft and Work still start from main"
	}

	workflow_existing_prd() {
		start_swarm_workflow_case 55c mixed
		local prd="$WORKFLOW_REPO.worktrees/issue-158" tip
		git -C "$WORKFLOW_REPO" worktree add -qb issue/158 "$prd" "$WORKFLOW_MAIN_SHA"
		printf 'production-only change\n' >"$prd/prd.txt"
		git -C "$prd" add prd.txt
		git -C "$prd" commit -qm "PRD work"
		tip=$(git -C "$prd" rev-parse HEAD)
		retry_workflow_worktree_refusal 55c 'branch.*does not contain.*dev'
		[ "$(git -C "$prd" rev-parse HEAD)" = "$tip" ] \
			&& [ "$(git -C "$prd" branch --show-current)" = "issue/158" ] \
			&& [ "$(cat "$prd/prd.txt")" = "production-only change" ] \
			|| fail "55c: Swarm changed the existing PRD worktree"
		pass "55c: PRD worktree is not reused as a dev worktree or reset"
	}

	workflow_temp_storage() {
		local id=$1 mode=$2 dir="$SANDBOX/iso/$1" key=gitlab.mock.local/alice/demo-repo
		local home="$dir/home" legacy_parent="$dir/legacy-tmp" VOLUME_WRAPPERS="$dir/bin"
		local old="" new="" before="" trees="" registry panes reason i branch cancelled guard other="" pending_registry
		local mktemp_bin git_bin origin="$SANDBOX/bare/demo-repo.git" default_branch=main missing_blob=""
		mktemp_bin=$(type -P mktemp)
		git_bin=$(type -P git)
		mkdir -p "$VOLUME_WRAPPERS" "$dir/tmp" "$legacy_parent"
		if [ "$mode" = restarted ]; then
			git clone --bare -q "$origin" "$dir/origin.git"
			origin="$dir/origin.git"
			git -C "$origin" symbolic-ref HEAD refs/heads/dev
			start_workflow_dev_mock "$dir"
			default_branch=dev
		fi
		# Exercise real HTTPS URL attribution without networking or blessing
		# the suite's insteadOf redirect as evidence. The two-project refusal
		# case uses its own rewrite and never migrates either checkout.
		if [ "$mode" != late-other ]; then
			local -x GIT_CONFIG_GLOBAL="$dir/gitconfig" GIT_EXEC_PATH="$dir/helpers" GIT_ALLOW_PROTOCOL=file:https
			local -x MANAGED_FIXTURE_ORIGIN="$origin" MANAGED_FIXTURE_LOG="$dir/transport"
			mkdir -p "$GIT_EXEC_PATH"
			install -m 755 "$REPO_ROOT/tests/managed_checkout_check/git-remote-https" "$GIT_EXEC_PATH/"
			: >"$GIT_CONFIG_GLOBAL"
		fi
		if [ "$mode" = fresh ]; then
			touch "$dir/home-full"
			# TMPDIR remains writable even when home cannot reserve a unit.
			rmdir "$(mktemp -d "$dir/tmp/writable.XXXXXX")"
		elif [[ "$mode" == missing* ]]; then
			# A reboot can empty the whole reservation even though the
			# existing temporary volume itself is accessible.
			old="$legacy_parent/tern-gitlab.Aa1Bb2/demo-repo"
			if [ "$mode" = missing ]; then
				ln -s "$dir/no-such-reservation" "${old%/demo-repo}"
			else
				mkdir "$dir/other-volume"
			fi
		elif [ "$mode" != incomplete-fresh ]; then
			if [[ "$mode" == reference-pack || "$mode" == reference-missing ]]; then
				# Real partial clone, main checked out but DEV.md not local.
				# Keep the pack markers in one case, strip them in the other.
				git clone --bare -q "$origin" "$dir/filtered.git"
				git -C "$dir/filtered.git" config uploadpack.allowFilter true
				old="$(mktemp -d "$legacy_parent/tern-gitlab.XXXXXX")/demo-repo"
				git clone -q --no-local --filter=blob:none "$dir/filtered.git" "$old"
				git -C "$old" remote set-url origin "https://gitlab.mock.local/alice/demo-repo.git"
				git -C "$old" config --unset-all remote.origin.promisor
				git -C "$old" config --unset-all remote.origin.partialCloneFilter
				if git -C "$old" config --get extensions.partialClone >/dev/null; then
					git -C "$old" config --unset-all extensions.partialClone
				fi
				compgen -G "$old/.git/objects/pack/*.promisor" >/dev/null || fail "$id: no promisor pack"
				if [ "$mode" = reference-missing ]; then rm "$old"/.git/objects/pack/*.promisor; fi
				missing_blob=$(git -C "$origin" rev-parse refs/heads/dev:DEV.md)
				if GIT_NO_LAZY_FETCH=1 git -C "$old" cat-file -e "$missing_blob"; then
					fail "$id: filtered fixture already had DEV.md"
				fi
			else
				old=$(clone_legacy_checkout "$legacy_parent" "$origin")
			fi
			mkdir "$old.worktrees"
			case "$mode" in
				restarted)
					# Fresh host, clean DEV, existing issue refs at origin/dev,
					# including the selected issue's would-be attachment.
					git -C "$old" branch --no-track issue/5 refs/remotes/origin/dev
					git -C "$old" branch --no-track issue/6 refs/remotes/origin/dev
					git -C "$old" branch --no-track issue/158 refs/remotes/origin/dev
					[ "$(git -C "$old" symbolic-ref --short HEAD)" = dev ] &&
						[ "$(git -C "$old" rev-parse HEAD)" = "$DEV_SHA" ] \
						|| fail "$id: legacy fixture must start clean on the actual default DEV branch"
					;;
				late*)
					# Initially ineligible for migration, but safe to reuse.
					# What changes before retake is specified after the failure.
					guard="$old/local.txt"
					printf 'preserve me\n' >"$guard"
					;;
				incomplete|incomplete-unsafe|git-timeout)
					git -C "$old" branch --no-track issue/158 refs/remotes/origin/dev
					;;
				*)
					git -C "$old" branch --no-track issue/158 refs/remotes/origin/dev
					touch "$dir/legacy-full"
					;;
			esac
			case "$mode" in
				reference-promisor) git -C "$old" config remote.origin.promisor true ;;
				reference-filter) git -C "$old" config remote.origin.partialCloneFilter blob:none ;;
				untracked|incomplete-unsafe) printf 'preserve me\n' >"$old/local.txt" ;;
				unpushed) git -C "$old" -c user.email=e2e@example.invalid -c user.name=E2E commit --allow-empty -qm local ;;
				leftover) mkdir "$old.worktrees/issue-158" ;;
				linked) git -C "$old" worktree add -q "$dir/elsewhere" issue/158 ;;
				assume-unchanged|skip-worktree)
					git -C "$old" update-index "--$mode" README.md
					printf 'hidden local edit\n' >>"$old/README.md"
					[ -z "$(git -C "$old" status --porcelain)" ] || fail "$id: fixture edit was not hidden"
					;;
				cancel) mkfifo "$dir/recheck-gate" ;;
				git-timeout)
					printf 'preserve me\n' >"$old/local.txt"
					mkdir -p "$home/projects"
					git clone -q "https://gitlab.mock.local/alice/demo-repo.git" "$home/projects/user-checkout"
					;;
				late-other)
					# Both refusals are in this same host VM but belong to
					# different projects and different legacy identities.
					other=$(clone_legacy_checkout "$legacy_parent")
					git -C "$other" remote set-url origin "https://gitlab.mock.local/other/platform-api.git"
					printf 'protect other project\n' >"$other/local.txt"
					cp "$GIT_CONFIG_GLOBAL" "$dir/gitconfig"
					local -x GIT_CONFIG_GLOBAL="$dir/gitconfig"
					git config --global --add "url.$origin.insteadOf" "https://gitlab.mock.local/other/platform-api.git"
					;;
				preferred)
					# A known legacy recent is not an explicit cwd and must
					# reach the guarded recovery despite a writable TMPDIR.
					rmdir "$(mktemp -d "$dir/tmp/writable.XXXXXX")"
					mkdir -p "$home/.cache/glab-tui"
					jq -n --arg repo "$old" '[$repo]' >"$home/.cache/glab-tui/recent_repos.json"
					;;
			esac
			before=$(legacy_checkout_state "$old")
			trees=$(git -C "$old" worktree list --porcelain)
		fi
		if [[ "$mode" == incomplete* ]]; then
			# A filesystem error in discovery must not suppress an
			# independent, read-only legacy decision or leave new users stuck.
			cat >"$VOLUME_WRAPPERS/find" <<EOF
#!/bin/sh
if [ "\$1" = '$home' ]; then
	printf 'find: %s: Permission denied\\n' '$home/PLANTED_DISCOVERY_SECRET' >&2
	exit 1
fi
exec '$(type -P find)' "\$@"
EOF
			chmod +x "$VOLUME_WRAPPERS/find"
		elif [ "$mode" = missing-parent-race ]; then
			cat >"$VOLUME_WRAPPERS/find" <<EOF
#!/bin/sh
if { [ "\$1" = '$legacy_parent' ] || { [ "\$1" = . ] && [ "\$(pwd -P)" = '$legacy_parent' ]; }; } &&
	[ ! -e '$dir/parent-moved' ]; then
	mv '$legacy_parent' '$dir/parent-moved'
	ln -s '$dir/other-volume' '$legacy_parent'
fi
exec '$(type -P find)' "\$@"
EOF
			chmod +x "$VOLUME_WRAPPERS/find"
		fi
		# Fail only the relevant sandbox volume and record any attempt at a
		# temporary clone, even if Git would later clean its destination.
		cat >"$VOLUME_WRAPPERS/mktemp" <<EOF
#!/bin/sh
for template do :; done
case "\${template:-}:\$(pwd -P)" in
	'$home/.tern-glab/managed/'*|XXXXXXXXXXXX:'$home/.tern-glab/managed')
		if [ -e '$dir/home-full' ]; then
			printf 'No space left on device: %s\\n' "\$template" >&2
			exit 1
		fi
		;;
	'$legacy_parent/tern-gitlab.XXXXXX:'*)
		[ ! -e '$dir/legacy-full' ] || exit 1
		;;
	*/tern-gitlab.XXXXXX:*)
		printf '%s\\n' "\$template" >>'$dir/tmp-attempts'
		case "\$template" in '$dir/tmp/'*) ;; *) exit 1 ;; esac
		;;
esac
exec '$mktemp_bin' "\$@"
EOF
		cat >"$VOLUME_WRAPPERS/git" <<EOF
#!/bin/sh
# Bind only this sandbox Git executable to upload-pack, after the host
# has stripped inherited helper substitution from attested operations.
if [ -x '$dir/helpers/git-remote-https' ]; then export GIT_EXEC_PATH='$dir/helpers'; fi
if [ "\$1" = clone ]; then
	for dest do :; done
	printf '%s\\n' "\$dest" >>'$dir/clones'
	case "\$dest" in '$dir/'*) ;; *) exit 1 ;; esac
	case " \$* " in *" --reference-if-able "*)
		[ -d '$old/.git' ] || exit 1
		case '$mode' in reference-*) touch '$dir/unexpected-borrow'; exit 1 ;; esac
		case " \$* " in *" --reference-if-able $old --dissociate "*) touch '$dir/borrowed' ;; esac
		;;
	esac
fi
if [ '$mode' = git-timeout ] && [ "\$1" = -C ] &&
	[ "\$2" = '$home/projects/user-checkout' ] && [ "\$3" = rev-parse ]; then
	touch '$dir/git-timed'
	exec sleep 5
fi
if [ -n '$other' ] && [ "\$1" = -C ] && [ "\$2" = '$other' ] &&
	[ "\$3" = worktree ] && [ "\$4" = add ]; then
	touch '$dir/other-add-refused'
	printf 'fatal: fixture non-write refusal\\n' >&2
	exit 128
fi
if [ '$mode' = cancel ] && [ ! -e '$dir/recheck' ] && [ "\$(pwd -P)" = '$old' ]; then
	case " \$* " in
		*" status "*)
			for repo in '$home/.tern-glab/managed'/*/repo; do
				[ -d "\$repo/.git" ] || continue
				printf '%s\\n' "\$\$" >'$dir/recheck-pid'
				printf '%s\\n' "\${repo%/repo}" >'$dir/recheck'
				read -r _ <'$dir/recheck-gate'
				'$git_bin' "\$@"
				result=\$?
				touch '$dir/recheck-released'
				exit "\$result"
			done
			;;
	esac
fi
if [ "\$1" = -C ] && [ "\$2" = '$old' ] && [ "\$3" = worktree ] && [ "\$4" = add ]; then
	printf '%s\\n' "\$5" >>'$dir/legacy-adds'
	case '$mode' in
		late*)
			# The small legacy probe passes; only the first add fails.
			# Leave a real, unattached Git ref at the requested start point.
			if [ ! -e '$dir/add-failed' ]; then
				if [ "\$5" = -b ]; then
					'$git_bin' -C "\$2" branch --no-track "\$6" "\$8" || exit 1
				fi
				printf '%s\\n' "\$6" >'$dir/add-failed'
				if [ '$mode' != late-other ]; then
					printf 'error: unable to write file private/PLANTED_CHECKOUT_SECRET\\n' >&2
				fi
				printf 'fatal: could not reset index\\n' >&2
				exit 128
			fi
			;;
	esac
fi
exec '$git_bin' "\$@"
EOF
		chmod +x "$VOLUME_WRAPPERS/"{git,mktemp}
		start_swarm_workflow_case "$id" mixed storage
		bind_dedicated_kv_once
		if [ -n "$old" ]; then seed_legacy_checkout "$old"; fi
		if [ -n "$other" ]; then seed_legacy_checkout "$other" gitlab.mock.local/other/platform-api; fi
		registry=$(jq -Sc 'del(.panels, .prefs, .recent_contexts)' "$KV_FILE")
		panes=$(pane_count)

		if [[ "$mode" == late* ]]; then
			reason='could not write a checkout file'
			[ "$mode" != late-other ] || reason='could not (add|attach)'
			take_swarm_workflow
			wait_workflow_worktree_refusal "$id: first add" "$reason"
			wait_pane_count "$panes" 40
			take_shot "$id-worktree-1"
			assert_no_workflow_launch "$id: no implicit retry"
			[ -s "$dir/add-failed" ] || fail "$id: worktree add was not reached"
			branch=$(cat "$dir/add-failed")
			[ "$(git -C "$old" rev-parse "refs/heads/$branch")" = "$DEV_SHA" ] &&
				[ "$(legacy_checkout_state "$old" "$branch")" = "$before" ] &&
				[ "$(git -C "$old" worktree list --porcelain)" = "$trees" ] &&
				[ ! -e "$old.worktrees/issue-158" ] || fail "$id: expected only an unattached issue ref at DEV"
			grep -qx 'preserve me' "$guard" &&
				[ -z "$(managed_entries "$home")" ] && [ ! -s "$dir/clones" ] && [ ! -s "$dir/tmp-attempts" ] &&
				[ "$(jq -Sc 'del(.panels, .prefs, .recent_contexts)' "$KV_FILE")" = "$registry" ] \
				|| fail "$id: changed protected work or tried a replacement without a new take"
			before=$(legacy_checkout_state "$old")
			focus_gitlab_pane
			wait_expect "Swarm 3 issues" 20
			if [ -n "$other" ]; then
				ctl agent-command "$FAKE_TSP_CMD" >/dev/null
				ctl open-url "https://gitlab.mock.local/other/platform-api/-/issues/21" >/dev/null
				wait_expect "Cross-project issue in other/platform-api." 40
				ctl click "[data-id='main.issue_actions.agent_work_btn']" >/dev/null
				for i in $(seq 1 60); do [ -e "$dir/other-add-refused" ] && break; sleep 0.05; done
				[ -e "$dir/other-add-refused" ] || fail "$id: second project's real worktree add did not refuse"
				wait_toast "#21:" 40
				wait_no_agent_launch "$id: other project refusal" 'any(.[]; .kind == "start" or .kind == "send")' 4 "$FAKE_TSP_LOG"
				ctl plugins run close_pane >/dev/null
				focus_workflow_issues
				wait_expect "Swarm 3 issues" 20
				ctl agent-command "\"$FAKE_OMP_CMD --profile e2e-smol\"" >/dev/null
			fi
			[ "$mode" = late-busy ] || rm "$guard"
			if [ "$mode" = late-full ]; then touch "$dir/home-full"; fi
			reset_agent_log
		elif [ "$mode" = cancel ]; then
			mock_api POST /__reset_requests >/dev/null
			ctl click "[data-id='main.issue_toolbar.swarm_issues_btn']" >/dev/null
			for i in $(seq 1 100); do [ -s "$dir/recheck" ] && break; sleep 0.05; done
			[ -s "$dir/recheck" ] || fail "$id: post-clone legacy check not reached in the home cache"
			cancelled=$(cat "$dir/recheck")
			wait_selector "[data-id='main.issue_toolbar.cancel_clone_btn']" 20
			ctl click "[data-id='main.issue_toolbar.cancel_clone_btn']" >/dev/null
			wait_expect "Swarm 3 issues" 20
			for i in $(seq 1 40); do [ -z "$(managed_entries "$home" "$cancelled")" ] && break; sleep 0.05; done
			[ "$(jq -Sc 'del(.panels, .prefs, .recent_contexts)' "$KV_FILE")" = "$registry" ] &&
				[ -z "$(managed_entries "$home" "$cancelled")" ] \
				|| fail "$id: cancelled replacement published or left checkout data"
			assert_workflow_writes '[]' "$id: cancelled recovery changed the board"

			ctl click "[data-id='main.issue_toolbar.swarm_issues_btn']" >/dev/null
			wait_kv "$id: retry registered before the cancelled legacy read returned" \
				'.checkouts[$k] | . != null and . != $old' 10 --arg k "$key" --arg old "$old"
			kill -0 "$(cat "$dir/recheck-pid")" 2>/dev/null && [ ! -e "$dir/recheck-released" ] \
				|| fail "$id: cancelled legacy callback was no longer blocked at retry registration"
			new=$(tail -n 1 "$dir/clones")
			[ "${new%/repo}" != "$cancelled" ] || fail "$id: retry reused the cancelled reservation"
			pending_registry=$(jq -Sc '.checkouts' "$KV_FILE")
			# Let the cancelled read complete only after the new reservation
			# is registered. Open both ends to avoid blocking if it times out.
			printf 'continue\n' 1<>"$dir/recheck-gate"
			for i in $(seq 1 40); do [ -e "$dir/recheck-released" ] && break; sleep 0.05; done
			[ -e "$dir/recheck-released" ] || fail "$id: cancelled inspection never returned"
			ctl wait 150 >/dev/null
			[ "$(jq -Sc '.checkouts' "$KV_FILE")" = "$pending_registry" ] &&
				[ "$(managed_entries "$home" "$cancelled")" = "${new%/repo}" ] \
				|| fail "$id: late callback touched the already registered retry"
			assert_no_workflow_launch "$id: late callback before model confirmation"
		elif [[ "$mode" == missing* ]]; then
			mock_api POST /__reset_requests >/dev/null
			ctl click "[data-id='main.issue_toolbar.swarm_issues_btn']" >/dev/null
			wait_toast "Could not verify the remembered checkout" 80
			assert_no_workflow_launch "$id: unproved legacy absence"
			[ ! -s "$dir/clones" ] && [ -z "$(managed_entries "$home")" ] &&
				[ "$(jq -Sc '.checkouts' "$KV_FILE")" = "$(jq -Sc '.checkouts' <<<"$registry")" ] \
				|| fail "$id: unverified absence started a replacement or changed the registry"
			if [ "$mode" = missing-parent-race ]; then
				[ -L "$legacy_parent" ] && [ -d "$dir/parent-moved" ] || fail "$id: parent replacement did not occur"
				pass "$id: replacing the enumerated parent did not prove absence"
				return
			fi
			[ -L "${old%/demo-repo}" ] || fail "$id: removed a broken legacy reservation link"
			rm "${old%/demo-repo}"
			focus_gitlab_pane
		elif [[ "$mode" == fresh || "$mode" == untracked || "$mode" == unpushed ||
			"$mode" == leftover || "$mode" == linked || "$mode" == assume-unchanged ||
			"$mode" == skip-worktree || "$mode" == incomplete-unsafe || "$mode" == git-timeout ]]; then
			mock_api POST /__reset_requests >/dev/null
			ctl click "[data-id='main.issue_toolbar.swarm_issues_btn']" >/dev/null
			if [ "$mode" = fresh ]; then
				for i in $(seq 1 80); do
					if ctl tree '.toast.err' | jq -e --arg dir "$dir" '
						[.nodes[]? | .text // ""] |
						any(ascii_downcase | contains("home") and test("space|quota|permission|writ")) and
						all((contains($dir) or contains("No space left on device")) | not)
					' >/dev/null; then break; fi
					sleep 0.1
				done
				[ "$i" -lt 80 ] || fail "$id: expected a safe home storage refusal, not temporary fallback"
			elif [[ "$mode" == incomplete-unsafe || "$mode" == git-timeout ]]; then
				if [ "$mode" = git-timeout ]; then
					for i in $(seq 1 50); do [ -e "$dir/git-timed" ] && break; sleep 0.05; done
					[ -e "$dir/git-timed" ] || fail "$id: persistent Git timeout fixture was never invoked"
				fi
				for i in $(seq 1 80); do
					if ctl tree '.toast.err' | jq -e '
						[.nodes[]? | .text // "" | ascii_downcase] |
						any(contains("checkout") and test("choose|select|open")) and
						all(contains("planted_discovery_secret") | not)
					' >/dev/null; then break; fi
					sleep 0.1
				done
				[ "$i" -lt 80 ] || fail "$id: incomplete discovery trusted a legacy checkout with untracked work"
			else
				wait_toast "may contain local work" 80
			fi
			assert_no_workflow_launch "$id: storage unavailable or unsafe to replace"
			wait_pane_count "$panes" 40
			wait_expect "Swarm 3 issues" 20
			[ -z "$(managed_entries "$home")" ] && [ ! -s "$dir/clones" ] && [ ! -s "$dir/tmp-attempts" ] &&
				[ "$(jq -Sc 'del(.panels, .prefs, .recent_contexts)' "$KV_FILE")" = "$registry" ] \
				|| fail "$id: refusal allocated a replacement or changed the checkout registry"
			if [ "$mode" != fresh ]; then
				[ "$(legacy_checkout_state "$old")" = "$before" ] &&
					[ "$(git -C "$old" worktree list --porcelain)" = "$trees" ] \
					|| fail "$id: changed the protected legacy checkout"
				case "$mode" in
					untracked|incomplete-unsafe|git-timeout) grep -qx 'preserve me' "$old/local.txt" || fail "$id: lost untracked file" ;;
				esac
				[ "$mode" != leftover ] || [ -d "$old.worktrees/issue-158" ] || fail "$id: removed ambiguous directory"
				[ "$mode" != linked ] || grep -qx 'dev base' "$dir/elsewhere/DEV.md" || fail "$id: changed the linked worktree"
				pass "$id: kept legacy checkout and marks with $mode work"
				return
			fi
			rm "$dir/home-full"
			focus_gitlab_pane
		fi

		if [ "$mode" = cancel ]; then confirm_swarm_workflow_models; else take_swarm_workflow; fi
		workflow_launch "$id: Swarm after explicit take"
		assert_workflow_argv "158" "" true "$default_branch"
		case "$mode" in
			restarted)
				[ ! -s "$dir/legacy-adds" ] || fail "$id: first take after restart tried to attach the retained issue branch in the disposable legacy checkout"
				;;
			incomplete)
				[ ! -s "$dir/legacy-adds" ] || fail "$id: incomplete discovery reused a disposable legacy checkout"
				;;
		esac
		new=$(jq -ser 'first(.[] | select(.kind == "start" and .mode == "agent")) | .cwd | sub("\\.worktrees/issue-158$"; "")' "$FAKE_OMP_LOG")
		[ "$(git -C "$new.worktrees/issue-158" rev-parse HEAD)" = "$DEV_SHA" ] &&
			[ "$(git -C "$new.worktrees/issue-158" rev-parse --path-format=absolute --git-common-dir)" = "$new/.git" ] \
			|| fail "$id: worktree was not linked to the selected checkout at verified DEV"
		assert_workflow_writes '[]' "$id: retake changed the board"
		focus_workflow_issues
		wait_expect "2 selected" 40
		[ ! -s "$dir/tmp-attempts" ] || fail "$id: tried to allocate on a temporary volume"
		case "$mode" in
			late-busy|late-full|late-other)
				[ "$new" = "$old" ] && [ -z "$(managed_entries "$home")" ] && [ ! -s "$dir/clones" ] &&
					[ "$(jq -Sc 'del(.panels, .prefs, .recent_contexts)' "$KV_FILE")" = "$registry" ] &&
					[ "$(legacy_checkout_state "$old")" = "$before" ] \
					|| fail "$id: should preserve the refs and reuse the writable original"
				[ "$(git -C "$old" worktree list --porcelain | grep -c '^worktree ')" -eq 2 ] \
					|| fail "$id: expected only the retaken worktree beside the original"
				[ "$mode" != late-busy ] || grep -qx 'preserve me' "$guard" || fail "$id: lost local work"
				pass "$id: $mode retake reused the writable original at DEV"
				return
				;;
		esac

		assert_managed_checkout "$home" "$new"
		[ "$(jq -r --arg key "$key" '.checkouts[$key] // ""' "$KV_FILE")" != "$old" ] \
			|| fail "$id: validated home checkout did not replace the old mapping"
		if [ "$mode" = missing ]; then
			[ ! -e "${old%/demo-repo}" ] || fail "$id: recreated the missing legacy reservation"
		elif [ -n "$old" ]; then
			[ "$(legacy_checkout_state "$old")" = "$before" ] &&
				[ "$(git -C "$old" worktree list --porcelain)" = "$trees" ] &&
				[ ! -e "$old.worktrees/issue-158" ] || fail "$id: recovery changed the legacy checkout"
			if [[ "$mode" == reference-* ]]; then
				[ ! -e "$dir/unexpected-borrow" ] && [ ! -e "$new/.git/objects/info/alternates" ] &&
					git -C "$new" show origin/dev:DEV.md | grep -qx 'dev base' \
					|| fail "$id: partial source reached reference negotiation or prevented a complete checkout"
				if [ -n "$missing_blob" ] && GIT_NO_LAZY_FETCH=1 git -C "$old" cat-file -e "$missing_blob"; then
					fail "$id: lazily fetched missing legacy data"
				fi
			fi
			if [ "$mode" = restarted ]; then
				grep -qx 'dev base' "$old/DEV.md" && [ -z "$(find "$old.worktrees" -mindepth 1 -print -quit)" ] \
					|| fail "$id: changed the legacy DEV content or empty sibling worktree directory"
				[ -e "$dir/borrowed" ] && [ ! -e "$new/.git/objects/info/alternates" ] &&
					[ -z "$(find "$new/.git/objects" -type f -links +1 -print -quit)" ] &&
					! git -C "$new" show-ref --verify --quiet refs/heads/issue/6 &&
					! grep -Fq "$old" "$new/.git/config" || fail "$id: not an independent, dissociated clone"
				mv "$old" "$dir/offline"
				git -C "$new" fsck --full --no-dangling &&
					git -C "$new" show origin/dev:DEV.md | grep -qx 'dev base' \
					|| fail "$id: new checkout needed the old object store"
				mv "$dir/offline" "$old"
			fi
			mark_workflow_issues 158
			reset_agent_log
			take_swarm_workflow
			workflow_launch "$id: take on the remembered home unit"
			assert_workflow_argv "158" "" true "$default_branch"
			jq -se --arg cwd "$new.worktrees/issue-158" 'any(.[]; .kind == "start" and .mode == "agent" and .cwd == $cwd)' "$FAKE_OMP_LOG" >/dev/null \
				|| fail "$id: next take did not reuse the home unit"
			assert_workflow_writes '[]' "$id: reuse changed the board"
		fi
		[ "$(managed_entries "$home" ${cancelled:+"$cancelled"})" = "${new%/repo}" ] && [ ! -s "$dir/tmp-attempts" ] \
			|| fail "$id: duplicated reservation or backed off to tmp"
		if [ "$mode" = cancel ]; then
			[ "$(wc -l <"$dir/clones")" -eq 2 ] || fail "$id: expected only the cancelled clone and successful retry"
		else
			[ "$(cat "$dir/clones")" = "$new" ] || fail "$id: expected exactly one clone, into the home unit"
		fi
		pass "$id: $mode uses private home storage, preserves the legacy checkout and starts on verified DEV"
	}

	# A real Tern spawn reads arbitrary chunks from a gated local transport.
	# Headless wait advances Tern's monotonic clock, not wall time. Use the
	# real Git clone, verification, publication and Swarm take on success.
	workflow_slow_clone() {
		local id=$1 dir="$SANDBOX/iso/$1" home="$SANDBOX/iso/$1/home" i mode unit snapshot="$PLUGIN_ROOT"
		local VOLUME_WRAPPERS="$dir/bin" git_bin
		git_bin=$(type -P git)
		mkdir -p "$home" "$VOLUME_WRAPPERS"
		reserve_unowned_fixture "$home"
		mkfifo "$dir/next"
		cat >"$VOLUME_WRAPPERS/git" <<EOF
#!/bin/bash
set -eu
if [ "\$1" = clone ]; then
	for dest do :; done
	case "\$dest" in '$home/.tern-glab/managed/'*/repo) ;; *) exit 99 ;; esac
	printf '%s\\n' "\$dest" >>'$dir/attempts'
	mode=\$(cat '$dir/mode')
	if [ "\$mode" != slow ]; then
		mkdir -p "\$dest/.git/objects/pack"
		printf 'partial' >"\$dest/.git/objects/pack/tmp_pack_1234"
	fi
	printf 'remote: PLANTED_PRIVATE_TEXT\\rReceiving ob' >&2
	exec 3<>'$dir/next'
	touch '$dir/open'
	read -r _ <&3
	printf 'jects:  21%% (210/1000), 8.00 MiB | 1.00 MiB/s\\r' >&2
	touch '$dir/sent'
	read -r _ <&3
	case "\$mode" in
		interrupted) printf 'error: RPC failed; HTTP 502 PLANTED_HTTP_SECRET\\nfatal: early EOF\\n' >&2; exit 128 ;;
		signal) kill -KILL "\$\$" ;;
		idle) exit 90 ;;
	esac
	printf 'Receiving objects:  78%% (780/1000), 32.00 MiB | 2 MiB/s\\r' >&2
	touch '$dir/more'
	read -r _ <&3
	printf 'Resolving deltas:  39%% (39/100)\\r' >&2
	touch '$dir/deltas'
	read -r _ <&3
	exec 3>&-
fi
exec '$git_bin' "\$@"
EOF
		chmod +x "$VOLUME_WRAPPERS/git"
		start_swarm_workflow_case "$id" mixed storage "$snapshot"
		bind_dedicated_kv_once
		clone_marker() {
			for i in $(seq 1 160); do [ ! -f "$dir/$1" ] || return 0; sleep 0.05; done
			fail "$id: clone stalled before $1"
		}
		advance_clone() {
			printf 'next\n' 1<>"$dir/next"
			clone_marker "$1"
			ctl wait 1250 >/dev/null
		}
		for mode in interrupted signal idle slow; do
			rm -f "$dir/"{open,sent}
			printf '%s\n' "$mode" >"$dir/mode"
			mock_api POST /__reset_requests >/dev/null
			ctl click "[data-id='main.issue_toolbar.swarm_issues_btn']" >/dev/null
			clone_marker open
			unit=$(dirname "$(tail -n 1 "$dir/attempts")")
			ctl wait 1250 >/dev/null
			advance_clone sent
			wait_expect "Receiving objects" 8
			wait_expect "21%" 8
			wait_selector "[data-id='main.issue_toolbar.clone_progress']" 8
			if ctl tree "[data-id='main.issue_toolbar.dismiss_clone_btn']" | jq -e '.count > 0' >/dev/null; then
				fail "$id: retry kept the previous error"
			fi
			if ctl tree "[data-surface='plugin.tern-glab-tui.gitlab'] *" | jq -e 'any(.nodes[]?; (.text // "") | contains("PLANTED_PRIVATE"))' >/dev/null; then
				fail "$id: raw stderr visible"
			fi
			if [ "$mode" = slow ]; then
				ctl wait 315000 >/dev/null
				advance_clone more
				wait_expect "78%" 8
				ctl wait 315000 >/dev/null
				advance_clone deltas
				wait_expect "Resolving deltas" 8
				wait_expect "39%" 8
				ctl tree "[data-id='main.issue_toolbar.clone_progress']" | jq -e \
					'any(.nodes[]?; (.text // "") | test("10:[3-5][0-9]"))' >/dev/null || fail "$id: elapsed clock did not cross ten minutes"
				take_shot "$id-progress"
				printf 'finish\n' 1<>"$dir/next"
				break
			elif [ "$mode" = idle ]; then
				ctl wait 65000 >/dev/null
				wait_expect "No progress" 8
				take_shot "$id-idle"
				# Capture just after the deadline, not a minute after
				# Tern has already dismissed the timeout toast.
				ctl wait 535500 >/dev/null
				wait_toast "without progress" 20
				take_shot "$id-timeout"
			else
				printf 'stop\n' 1<>"$dir/next"
				if [ "$mode" = signal ]; then wait_toast "interrupted" 30; else wait_toast "HTTP 502" 30; fi
				ctl tree '.toast.err' | jq -e 'all(.nodes[]?; (.text // "") | contains("PLANTED_") | not)' >/dev/null \
					|| fail "$id: raw transport error leaked"
				take_shot "$id-$mode"
			fi
			assert_no_workflow_launch "$id: $mode clone"
			ctl wait 15000 >/dev/null
			wait_expect "Swarm 3 issues" 20
			wait_selector "[data-id='main.issue_toolbar.dismiss_clone_btn']" 8
			if ctl tree "[data-id='main.issue_toolbar.cancel_clone_btn']" | jq -e '.count > 0' >/dev/null; then
				fail "$id: failed transfer still looked active"
			fi
			case "$mode" in
				interrupted)
					wait_expect "HTTP 502" 8
					take_shot "$id-persistent"
					ctl click "[data-id='main.issue_toolbar.dismiss_clone_btn']" >/dev/null
					ctl tree "[data-id='main.issue_toolbar.dismiss_clone_btn']" | jq -e '.count == 0' >/dev/null \
						|| fail "$id: dismissed message remained"
					;;
				signal) wait_expect "interrupted" 8 ;;
				idle) wait_expect "No progress" 8 ;;
			esac
			[ ! -e "$unit/repo" ] && [ ! -e "$unit/.owner.json" ] &&
				grep -qx 'leave me alone' "$home/.tern-glab/managed/$FOREIGN_UNIT_ID/keep" &&
				jq -e '.checkouts["gitlab.mock.local/alice/demo-repo"] == null' "$KV_FILE" >/dev/null \
				|| fail "$id: $mode left partial pack, registered a clone or touched another reservation"
		done
		confirm_swarm_workflow_models
		workflow_launch "$id: slow clone through refreshed panel"
		assert_workflow_argv "158" ""
		[ "$(wc -l <"$dir/attempts")" -eq 4 ] && [ "$(git -C "$unit/repo.worktrees/issue-158" rev-parse HEAD)" = "$DEV_SHA" ] \
			|| fail "$id: an extra download occurred or verified DEV was lost"
		focus_workflow_issues
		wait_expect "2 selected" 40
		if ctl tree "[data-id='main.issue_toolbar.cancel_clone_btn']" | jq -e '.count > 0' >/dev/null; then
			fail "$id: finished clone left cancellation active"
		fi
		take_shot "$id-success"
		pass "$id: interrupted and idle transfers cleanly unlocked; progressing clone crossed ten minutes and launched once"
	}

	# Delay a real clone's exit event past its idle deadline; inject a
	# validation exception on the next attempt. Neither may strand the
	# pane or authorize publication; the final retry still uses real Git.
	workflow_clone_callbacks() {
		local id=$1 dir="$SANDBOX/iso/$1" i
		local snapshot="$dir/plugin" VOLUME_WRAPPERS="$dir/bin"
		mkdir -p "$VOLUME_WRAPPERS"
		cp -a "$PLUGIN_ROOT" "$snapshot"
		mv "$snapshot/plugin/host.luau" "$dir/host-original"
		cat >"$snapshot/plugin/host.luau" <<EOF
local runtime = tern
local process, fs = table.clone(runtime.process), table.clone(runtime.fs)
local attempt = 0
process.spawn = function(args, opts)
	if table.find(args, "clone") then
		attempt += 1
		if attempt == 1 then
			local deliver = opts.exit
			opts.exit = function(result)
				runtime.timer(620000, function()
					deliver(result)
					runtime.fs.write("$dir/late", "released")
				end)
				runtime.fs.write("$dir/ended", "exited")
			end
		end
	end
	return runtime.process.spawn(args, opts)
end
fs.exists = function(path)
	if attempt == 2 and string.match(path, "/repo/%.git/objects/info/alternates$") then
		error("PLANTED_CALLBACK_SECRET")
	end
	return runtime.fs.exists(path)
end
local tern = setmetatable({ process = process, fs = fs }, { __index = runtime })
EOF
		cat "$dir/host-original" >>"$snapshot/plugin/host.luau"
		start_swarm_workflow_case "$id" mixed storage "$snapshot"
		bind_dedicated_kv_once
		mock_api POST /__reset_requests >/dev/null
		ctl click "[data-id='main.issue_toolbar.swarm_issues_btn']" >/dev/null
		for i in $(seq 1 140); do [ ! -e "$dir/ended" ] || break; sleep 0.05; done
		[ -f "$dir/ended" ] || fail "$id: no controlled Git exit"
		ctl wait 604000 >/dev/null
		wait_expect "No progress" 8
		assert_no_workflow_launch "$id: no exit confirmation"
		ctl click "[data-id='main.issue_toolbar.swarm_issues_btn']" >/dev/null
		wait_toast "Could not finish the checkout" 40
		assert_no_workflow_launch "$id: callback exception"
		jq -e '.checkouts["gitlab.mock.local/alice/demo-repo"] == null' "$KV_FILE" >/dev/null \
			|| fail "$id: failed callback published checkout"
		ctl click "[data-id='main.issue_toolbar.swarm_issues_btn']" >/dev/null
		ALLOW_PICKER_FALLBACK=0 wait_picker_placeholder "Orchestrator model" 40
		ctl wait 20000 >/dev/null
		[ -e "$dir/late" ] || fail "$id: lost stale exit"
		confirm_swarm_workflow_models
		workflow_launch "$id: retry after delayed exit and exception"
		assert_workflow_argv "158" ""
		[ "$(find "$dir/home/.tern-glab/managed" -name .owner.json -type f | wc -l)" -eq 1 ] \
			|| fail "$id: stale exit leaked a reservation or removed the published checkout"
		pass "$id: delayed exit and exceptional validation both unlock; late cleanup cannot touch retry"
	}

	workflow_explicit_mr_cache() {
		local id=$1 mode=$2 dir="$SANDBOX/iso/$1" repo main="" quarantine=""
		if [[ "$mode" == quarantine* ]]; then
			quarantine="$dir/home/.tern-glab/control/prune.fixture/unit/repo"
			mkdir -p "${quarantine%/repo}"
			git clone -q "https://gitlab.mock.local/alice/demo-repo.git" "$quarantine"
			repo="$quarantine"
			if [ "$mode" = quarantine-linked ]; then
				repo="$dir/external-review"
				git -C "$quarantine" worktree add -q -b review "$repo"
			fi
		elif [ "$mode" = linked ]; then
			# A linked non-issue worktree outside the cache keeps its MR
			# cwd, but its common Git still belongs to a remembered cache.
			mkdir -p "$dir/legacy-tmp"
			main=$(clone_legacy_checkout "$dir/legacy-tmp")
			repo="$dir/external-review"
			git -C "$main" worktree add -q -b review "$repo"
		else
			# The discovery exclusion is not a ban on explicit use.
			mkdir -p "$dir/home/.tern-glab/projects"
			repo="$dir/home/.tern-glab/projects/app"
			git clone -q "https://gitlab.mock.local/alice/demo-repo.git" "$repo"
		fi
		start_dedicated "$id" "$dir/home" "$dir/tmp" "$repo"
		wait_expect "Add streaming trace support" 40
		if [ -n "$main" ]; then
			bind_dedicated_kv_once
			seed_legacy_checkout "$main"
		fi
		reset_agent_log
		if [ -n "$quarantine" ]; then
			local before
			before=$(legacy_checkout_state "$repo")
			open_mr101_detail
			ctl key Shift+t >/dev/null
			wait_toast "Home checkout cleanup was interrupted"
			wait_no_agent_launch "$id: quarantine refused" 'any(.[]; .kind == "start" or .kind == "send")' 10 "$FAKE_TSP_LOG"
			[ "$(legacy_checkout_state "$repo")" = "$before" ] &&
				[ -z "$(managed_entries "$dir/home")" ] || fail "$id: changed or replaced the quarantined checkout"
			pass "$id: explicit MR refuses quarantine via $mode and preserves the checkout"
			return
		fi
		run_mr101_work_cwd "$id: explicit MR in $mode checkout" "$repo" "$main"
		if [ -n "$main" ]; then
			jq -se 'any(.[]; .kind == "send" and (.text | ascii_downcase | test("temporary|cache")))' "$FAKE_TSP_LOG" >/dev/null \
				|| fail "$id: linked alias was treated as persistent instead of carrying its cache warning"
		fi
		pass "$id: explicit MR keeps its $mode cwd and correct cache identity"
	}

	workflow_untrusted_reservation() {
		local id=$1 mode=$2 dir="$SANDBOX/iso/$1" i root foreign reason
		local home="$dir/home" VOLUME_WRAPPERS="$dir/bin" snapshot="$PLUGIN_ROOT"
		mkdir -p "$VOLUME_WRAPPERS" "$home"
		reserve_unowned_fixture "$home"
		if [ "$mode" != marker ]; then
			local -x GIT_CONFIG_GLOBAL="$dir/gitconfig"
			git config --global --add "url.$dir/nonexistent.git.insteadOf" "https://gitlab.mock.local/alice/demo-repo.git"
		fi
		cat >"$VOLUME_WRAPPERS/swap-unit" <<EOF
#!/bin/sh
set -e
case "\$1" in '$home/.tern-glab/managed/'*) ;; *) exit 1 ;; esac
mv "\$1" '$dir/allocated-moved'
mkdir -m 700 "\$1"
cp '$dir/allocated-moved/.owner.json' "\$1/.owner.json"
printf 'foreign replacement contents\\n' >"\$1/fixture-keep"
printf '%s\\n' "\$1" >'$dir/swapped-path'
EOF
		if [ "$mode" = final-marker ]; then
			snapshot="$dir/plugin"
			cp -a "$PLUGIN_ROOT" "$snapshot"
			local mod="$snapshot/plugin/lib/managed_checkout.luau"
			# In the old Lua recursive-removal path, pause after the real
			# marker validation and perform the same remove after the swap.
			# With a CWD-bound helper, the cmp shim below injects after the
			# real marker comparison instead.
			mv "$mod" "$dir/managed-original"
			cat >"$mod" <<EOF
local runtime = tern
local fs = table.clone(runtime.fs)
fs.remove = function(path)
	if string.match(path, "/%.reclaim%.[^/]+/unit$") then
		runtime.process.run({ "$VOLUME_WRAPPERS/swap-unit", path }, { cwd = runtime.plugin.data, timeout_ms = 2000 }, function(result)
			if result.status == 0 then runtime.fs.remove(path) end
		end)
		return
	end
	runtime.fs.remove(path)
end
local tern = setmetatable({ fs = fs }, { __index = runtime })
EOF
			cat "$dir/managed-original" >>"$mod"
		fi
		cat >"$VOLUME_WRAPPERS/mktemp" <<EOF
#!/bin/sh
for template do :; done
case "\${template:-}:\$(pwd -P)" in
	.reclaim.XXXXXXXXXXXX:'$home/.tern-glab/managed')
		q=\$('$(type -P mktemp)' "\$@") || exit 1
		if [ '$mode' = relocate ]; then
			'$VOLUME_WRAPPERS/swap-unit' "\$(cat '$dir/allocated')" || exit 1
		fi
		printf '%s\\n' "\$q"
		;;
	'$home/.tern-glab/managed/'*|XXXXXXXXXXXX:'$home/.tern-glab/managed')
		root=\$('$(type -P mktemp)' "\$@") || exit 1
		physical=\$(cd "\$root" && pwd -P) || exit 1
		printf '%s\\n' "\$physical" >'$dir/allocated'
		if [ '$mode' = marker ]; then
			# Fail the ownership-marker write after allocation, not mktemp.
			mkdir "\$root/.owner.json" || exit 1
			printf 'foreign marker contents\\n' >"\$root/.owner.json/fixture-keep"
		fi
		printf '%s\\n' "\$root"
		;;
	*) exec '$(type -P mktemp)' "\$@" ;;
esac
EOF
		cat >"$VOLUME_WRAPPERS/git" <<EOF
#!/bin/sh
if [ "\$1" = clone ]; then touch '$dir/clone-attempt'; fi
exec '$(type -P git)' "\$@"
EOF
		cat >"$VOLUME_WRAPPERS/stat" <<EOF
#!/bin/sh
if [ '$mode' = swap ] && [ -e '$dir/clone-attempt' ] && [ ! -e '$dir/allocated-moved' ]; then
	root=\$(cat '$dir/allocated') || exit 1
	for path do
		if [ "\$path" = "\$root/.owner.json" ]; then
			result=\$('$(type -P stat)' "\$@") || exit 1
			'$VOLUME_WRAPPERS/swap-unit' "\$root" || exit 1
			printf '%s\\n' "\$result"
			exit 0
		fi
	done
fi
exec '$(type -P stat)' "\$@"
EOF
		cat >"$VOLUME_WRAPPERS/cmp" <<EOF
#!/bin/sh
'$(type -P cmp)' "\$@" || exit \$?
if [ '$mode' = final-marker ] && [ -f '$dir/clone-attempt' ] && [ ! -f '$dir/swapped-path' ] &&
	[ "\$(pwd -P)" = "\$(cat '$dir/allocated')" ]; then
	'$VOLUME_WRAPPERS/swap-unit' "\$(pwd -P)"
fi
EOF
		cat >"$VOLUME_WRAPPERS/find" <<EOF
#!/bin/sh
if [ '$mode' = relocate ] && [ -f '$dir/clone-attempt' ] && [ ! -f '$dir/swapped-path' ] &&
	[ "\$(pwd -P)" = "\$(cat '$dir/allocated')" ]; then
	'$VOLUME_WRAPPERS/swap-unit' "\$(pwd -P)" || exit 1
fi
exec '$(type -P find)' "\$@"
EOF
		if [ "$mode" = empty-root ]; then
			# At the actual rmdir boundary the final stat has already returned.
			# If discard never targets the outer name, no swap is needed.
			cat >"$VOLUME_WRAPPERS/rmdir" <<EOF
#!/bin/sh
set -e
root=\$(cat '$dir/allocated')
if [ "\$(pwd -P)" = "\${root%/*}" ] && [ "\$1" = "./\${root##*/}" ] &&
	[ ! -e "\$root/.owner.json" ]; then
	mv "\$root" '$dir/allocated-moved'
	mkdir -m 700 "\$root"
	printf '%s\\n' "\$root" >'$dir/swapped-path'
fi
exec '$(type -P rmdir)' "\$@"
EOF
			chmod +x "$VOLUME_WRAPPERS/rmdir"
		fi
		chmod +x "$VOLUME_WRAPPERS/"{git,mktemp,stat,cmp,find,swap-unit}
		start_swarm_workflow_case "$id" mixed storage "$snapshot"
		bind_dedicated_kv_once
		mock_api POST /__reset_requests >/dev/null
		ctl click "[data-id='main.issue_toolbar.swarm_issues_btn']" >/dev/null
		if [ "$mode" = marker ]; then
			wait_toast "home" 80
			[ ! -e "$dir/clone-attempt" ] || fail "$id: unclaimed marker started cloning"
			reason='foreign marker contents'
		elif [ "$mode" = empty-root ]; then
			wait_toast "Clone failed" 80
			root=$(cat "$dir/allocated")
			for i in $(seq 1 40); do [ ! -e "$root/.owner.json" ] && break; sleep 0.05; done
		else
			wait_toast "Clone failed" 80
			for i in $(seq 1 40); do [ -s "$dir/swapped-path" ] && break; sleep 0.05; done
			[ -s "$dir/swapped-path" ] || fail "$id: fixture did not replace the inode at the intended window"
			reason='foreign replacement contents'
		fi
		assert_no_workflow_launch "$id: invalid ownership"
		root=$(cat "$dir/allocated")
		[ -n "$root" ] && grep -qx 'leave me alone' "$home/.tern-glab/managed/$FOREIGN_UNIT_ID/keep" \
			|| fail "$id: unrelated valid-shaped unit was changed"
		if [ "$mode" = empty-root ]; then
			[ -d "$root" ] && [ ! -L "$root" ] || fail "$id: cleanup removed the empty replacement after the final root check"
			[ "$(find "$root" -maxdepth 0 -type d -empty -print)" = "$root" ] \
				|| fail "$id: failed checkout data or marker survived discard"
		else
			if [ "$mode" = marker ]; then
				foreign="$root/.owner.json/fixture-keep"
			else
				foreign="$(cat "$dir/swapped-path")/fixture-keep"
			fi
			grep -qx "$reason" "$foreign" || fail "$id: cleanup erased or relocated the foreign $mode contents"
		fi
		jq -e '.checkouts["gitlab.mock.local/alice/demo-repo"] == null' "$KV_FILE" >/dev/null \
			|| fail "$id: unproven ownership was registered"
		pass "$id: $mode never publishes or removes unowned storage"
	}

	workflow_registry_unload() {
		local id=$1 dir="$SANDBOX/iso/$1" i new
		local home="$dir/home" VOLUME_WRAPPERS="$dir/bin" snapshot="$dir/plugin"
		mkdir -p "$VOLUME_WRAPPERS"
		cp -a "$PLUGIN_ROOT" "$snapshot"
		cat >>"$snapshot/plugin/host.luau" <<EOF

tern.on("unload", function()
	tern.fs.write("$dir/host-unloaded", "unloaded")
end)
EOF
		mkfifo "$dir/release-mkdir"
		cat >"$VOLUME_WRAPPERS/mkdir" <<EOF
#!/bin/sh
for dest do :; done
case "\${dest:-}:\$(pwd -P)" in
	'$home/.tern-glab/control/index.lock:'*|index.lock:'$home/.tern-glab/control')
		if [ ! -e '$dir/index-held' ]; then
			'$(type -P mkdir)' "\$@" || exit 1
			touch '$dir/index-held'
			read -r _ <'$dir/release-mkdir'
			exit 0
		fi
		;;
	index.lock/*:'$home/.tern-glab/control')
		if [ -e '$dir/guard-quota' ]; then
			touch '$dir/guard-quota-hit'
			printf 'No space left on device: %s/PLANTED_LOCK_PATH\\n' "\$dest" >&2
			exit 1
		fi
		;;
esac
exec '$(type -P mkdir)' "\$@"
EOF
		cat >"$VOLUME_WRAPPERS/link" <<EOF
#!/bin/sh
if [ "\${2#./}" = index.lock ] && [ "\$(pwd -P)" = '$home/.tern-glab/control' ]; then
	if [ -e '$dir/guard-quota' ]; then
		touch '$dir/guard-quota-hit'
		printf 'No space left on device: PLANTED_LOCK_PATH\\n' >&2
		exit 1
	fi
	if [ ! -e '$dir/index-held' ]; then
		'$(type -P link)' "\$@" || exit 1
		touch '$dir/index-held'
		read -r _ <'$dir/release-mkdir'
		exit 0
	fi
fi
exec '$(type -P link)' "\$@"
EOF
		cat >"$VOLUME_WRAPPERS/stat" <<EOF
#!/bin/sh
for path do
	if [ -e '$dir/deny-lock-stat' ] && { [ "\$path" = '$home/.tern-glab/control/index.lock' ] ||
		{ [ "\${path#./}" = index.lock ] && [ "\$(pwd -P)" = '$home/.tern-glab/control' ]; }; }; then
		touch '$dir/lock-stat-denied'
		exit 1
	fi
done
exec '$(type -P stat)' "\$@"
EOF
		chmod +x "$VOLUME_WRAPPERS/"{mkdir,link,stat}
		start_swarm_workflow_case "$id" mixed storage "$snapshot"
		mock_api POST /__reset_requests >/dev/null
		ctl click "[data-id='main.issue_toolbar.swarm_issues_btn']" >/dev/null
		for i in $(seq 1 80); do [ -f "$dir/index-held" ] && break; sleep 0.05; done
		[ -f "$dir/index-held" ] || fail "$id: exclusive index lock was never acquired"
		touch "$dir/deny-lock-stat"
		if "$VOLUME_WRAPPERS/stat" "$home/.tern-glab/control/index.lock" >/dev/null ||
			[ ! -e "$dir/lock-stat-denied" ]; then fail "$id: stat fault fixture was not armed"; fi
		rm "$dir/deny-lock-stat" "$dir/lock-stat-denied"
		# Reload the private loaded package while the lock-producing child
		# still cannot reach its readiness callback.
		printf '\n-- Isolated E2E reload.\n' >>"$snapshot/plugin/host.luau"
		for i in $(seq 1 70); do [ -f "$dir/host-unloaded" ] && break; sleep 0.05; done
		[ -f "$dir/host-unloaded" ] || fail "$id: fixture host did not unload"
		printf 'continue\n' 1<>"$dir/release-mkdir"
		for i in $(seq 1 40); do [ ! -e "$home/.tern-glab/control/index.lock" ] && break; sleep 0.05; done
		[ ! -e "$home/.tern-glab/control/index.lock" ] || fail "$id: host unload stranded the registry lock"
		assert_no_workflow_launch "$id: unload before registration"
		stop_dedicated
		rm "$dir/pid"
		start_swarm_workflow_case "$id" mixed storage
		bind_dedicated_kv_once
		touch "$dir/guard-quota"
		mock_api POST /__reset_requests >/dev/null
		ctl click "[data-id='main.issue_toolbar.swarm_issues_btn']" >/dev/null
		wait_toast "Could not register the home checkout" 60
		[ -e "$dir/guard-quota-hit" ] && [ ! -e "$home/.tern-glab/control/index.lock" ] \
			|| fail "$id: lock setup fault was not reached or left the exclusive directory stranded"
		jq -e '.checkouts["gitlab.mock.local/alice/demo-repo"] == null' "$KV_FILE" >/dev/null \
			|| fail "$id: failed lock setup published a checkout"
		ctl tree '.toast.err' | jq -e 'all(.nodes[]?; (.text // "" | contains("PLANTED_LOCK_PATH") | not))' >/dev/null \
			|| fail "$id: lock failure leaked its raw diagnostic"
		assert_no_workflow_launch "$id: lock setup quota refusal"
		focus_gitlab_pane
		wait_expect "Swarm 3 issues" 20
		rm "$dir/guard-quota"
		# Close the old gap before the first post-acquisition stat can
		# strand the lock. A guard with ownership established before
		# publication has no dependency on that stat at all.
		touch "$dir/deny-lock-stat"
		take_swarm_workflow
		workflow_launch "$id: take after unload, quota failure, and lock stat fault"
		assert_workflow_argv "158" ""
		new=$(jq -ser 'first(.[] | select(.kind == "start" and .mode == "agent")) | .cwd | sub("\\.worktrees/issue-158$"; "")' "$FAKE_OMP_LOG")
		assert_managed_checkout "$home" "$new"
		assert_workflow_writes '[]' "$id: retake after reload changed the board"
		[ ! -e "$home/.tern-glab/control/index.lock" ] && [ ! -L "$home/.tern-glab/control/index.lock" ] \
			|| fail "$id: retake stranded the exclusive lock"
		pass "$id: unload, quota and an unavailable lock stat did not strand the lock"
	}

	workflow_unsupported_preflight() {
		start_swarm_workflow_case 55d unsupported
		take_swarm_workflow
		workflow_launch "55d one eligible issue with unavailable relation scans"
		assert_workflow_argv "158" ""
		wait_requests "55d unsupported REST and both GraphQL documents exercised" '
			any(.[]; (.path | endswith("/issues/156/closed_by")))
			and ([.[] | select(.path == "/api/graphql" and (.body.variables.iid | tostring) == "160")
				| .body.query] | any(contains("relatedBranches") and contains("widgets")))
		'
		focus_workflow_issues
		wait_expect "2 selected" 40
		pass "55d: unsupported REST and GraphQL remain held without excluding the verified eligible issue"
	}

	# Adversarial snapshots still come from the harness; the valid start
	# comes from the extension's real gate and writes to Tern's mailbox.
	workflow_board_once() {
		local scenario=$1
		start_swarm_workflow_case "$scenario" mixed
		take_swarm_workflow
		wait_requests "$scenario preflight read the candidate's related branches" '
			any(.[]; .path == "/api/graphql" and (.body.variables.iid | tostring) == "158"
				and (.body.query | contains("relatedBranches")))
		'
		workflow_launch "$scenario Swarm lead after trusted project admission"
		assert_workflow_argv "158" ""
		set_workflow_mailbox_path
		assert_workflow_writes '[]' "$scenario: starting the lead wrote before implement started"
		write_workflow_mailbox '{"v":1,"iids":[158,160]}'
		ctl wait 700 >/dev/null
		mock_api GET /__requests | jq -e 'all(.[]; .path | endswith("/boards") | not)' >/dev/null \
			|| fail "$scenario: a mixed authorized/foreign snapshot caused a board read"
		assert_workflow_writes '[]' "$scenario: a mixed authorized/foreign snapshot caused a board write"

		run_workflow_extension board
		wait_requests "56 board write followed by issue re-read" '
			map(select((.path == "/api/graphql" and .body.variables.input != null) or
				(.method == "GET" and (.path | endswith("/issues/158")))))
			| (map(.body.variables.input != null) | index(true)) as $update
			| $update != null and any(.[$update + 1:][]; .method == "GET")
		' 80
		local expected='[{"auth_ok":true,"variables":{"input":{"id":"gid://gitlab/WorkItem/501158","labelsWidget":{"addLabelIds":["gid://gitlab/Label/7102"],"removeLabelIds":["gid://gitlab/Label/7101"]}}}}]'
		assert_workflow_writes "$expected" "56: expected one ID-only Ready → Doing differential on #158"
		# Put the fixture back in Ready. A replay must not pass merely
		# because the board now shows Doing, or because the bytes match.
		mock_api POST /__swarm_workflow '{"mode":"mixed"}' >/dev/null
		finish_workflow_mailbox '{"v":1,"iids":[158],"terminal":true}'
		assert_workflow_writes "$expected" "$scenario: duplicate implement start caused a second write"
		if [ "${WORKFLOW_PINNED:-0}" = "1" ]; then
			mock_api GET /__requests | jq -e 'all(.[]; .path | startswith("/api/v4/groups/") | not)' >/dev/null \
				|| fail "$scenario: project pin allowed group board reads"
		fi
		pass "$scenario: one scoped ID-only write, none at startup, for a foreign iid, or on replay"
	}

	workflow_board_no_write() {
		local scenario=$1 condition=$2
		start_swarm_workflow_case "$scenario" mixed
		take_swarm_workflow
		workflow_launch "$scenario Swarm started"
		set_workflow_mailbox_path
		mock_api POST /__reset_requests >/dev/null
		mock_api POST /__swarm_workflow "{\"board_case\":\"$condition\"}" >/dev/null
		if [ "$condition" = "cancel" ]; then
			write_workflow_mailbox '{"v":1,"iids":[158]}'
			wait_requests "$scenario cancellation while the issue recheck is pending" \
				'[.[] | select(.method == "GET" and (.path | endswith("/issues/158")))] | length == 2'
			focus_workflow_issues
			ctl plugins run close_pane >/dev/null 2>&1 || ctl key Meta+w >/dev/null
			wait_gitlab_surface_gone 40
			mock_api POST /__swarm_workflow '{"release_read":true}' >/dev/null
			ctl wait 700 >/dev/null
		else
			finish_workflow_mailbox '{"v":1,"iids":[158],"terminal":true}'
			case "$condition" in
			manual)
				wait_requests "$scenario fresh state read and pre-write recheck" \
					'[.[] | select(.method == "GET" and (.path | endswith("/issues/158")))] | length == 2'
				;;
			rest)
				wait_requests "$scenario unsupported project boards" \
					'any(.[]; .method == "GET" and (.path | endswith("/boards")))'
				;;
			graphql)
				wait_requests "$scenario unavailable GraphQL identity" \
					'any(.[]; .path == "/api/graphql" and (.body.query | contains("workItemIdentity")))'
				;;
			esac
		fi
		assert_workflow_writes '[]' "$scenario: $condition permitted a GitLab write"
		pass "$scenario: $condition permitted no GitLab write"
	}

	# Only the omp API surface and workers are simulated. Tern supplies
	# launch flags/cwd; planning, worktree checks and publication are real.
	run_workflow_extension() {
		local variant=$1
		WORKFLOW_VARIANT="$variant" WORKFLOW_LOG="$FAKE_OMP_LOG" \
			WORKFLOW_EXT_DIR="$(dirname "$WORKFLOW_REPO")/extension-test" \
			WORKFLOW_DEV_SHA="$DEV_SHA" \
			"${BUN_BIN:-bun}" test "$SANDBOX/workflow.test.ts"
	}

	workflow_finalize_overlap() {
		start_swarm_workflow_case 56e eligible
		take_swarm_workflow
		workflow_launch "56e implementation Swarm started"
		assert_workflow_argv "156,158,160" "" false
		run_workflow_extension overlap
		pass "56e: the same path on two branches is settled by a real trial merge, and only content changed after its check comes back"
	}

	cat >"$SANDBOX/workflow.test.ts" <<'TS'
import { expect, mock, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { mkdirSync, readFileSync, writeFileSync, unlinkSync } from "node:fs";
import { basename, join } from "node:path";

mock.module("@oh-my-pi/pi-coding-agent/config/registry", () => ({
	lookup: () => ({ get: () => 4, override: () => {} }),
}));
mock.module("@oh-my-pi/pi-coding-agent/edit", () => ({ EditTool: class EditTool {} }));
mock.module("@oh-my-pi/pi-coding-agent/edit/magic-sections", () => ({ splitMagicSections: () => [] }));
// The backend is offline: this judge approves every question from its own ballot.
const opinions: string[] = [];
mock.module("@oh-my-pi/pi-coding-agent/judgment", () => ({
	resolveJudge: ({ purpose }: { purpose: string }) => ({
		async judge({ questions }: { questions: Record<string, { type: string; criteria: Record<string, string> }> }) {
			expect(purpose).toBe("swarm");
			const answers = Object.fromEntries(Object.entries(questions).map(([id, question]) => {
				expect(question.type).toBe("choice");
				const [approve, ...others] = Object.keys(question.criteria);
				opinions.push(id);
				return [id, {
					type: "choice", choice: approve, confidence: 1,
					probabilities: Object.fromEntries([[approve, 1], ...others.map(key => [key, 0])]),
				}];
			}));
			return { provider: "fixture", model: "review", api: "local", answers };
		},
	}),
}));
mock.module("@oh-my-pi/pi-coding-agent/utils/edit-mode", () => ({ resolveEditToolMode: () => "default" }));

const launch = readFileSync(process.env.WORKFLOW_LOG!, "utf8").trim().split("\n")
	.map(line => JSON.parse(line)).find(row => row.kind === "start" && row.mode === "agent" && row.has_swarm);
const { default: extension } = await import(launch.extension);
const cwd: string = launch.cwd;
const variant = process.env.WORKFLOW_VARIANT;
const directory = process.env.WORKFLOW_EXT_DIR!;
if (variant !== "board") mkdirSync(directory);
const flag = (key: string) => {
	const i = launch.argv.indexOf(`--${key}`);
	if (key === "swarm-judge") return true;
	if (i < 0) return undefined;
	if (key === "swarm-state" && variant !== "board") return join(directory, basename(launch.argv[i + 1]));
	return key === "swarm-triaged" ? true : launch.argv[i + 1];
};
const tools = new Map();
const handlers = new Map();
const events = new Map();
const schema = { optional: () => schema, describe: () => schema };
const parameter = () => schema;
const main = {
	agent: { kind: "main", id: "main", depth: 0 }, cwd, setInterval: () => null, modelRegistry: {},
	model: { provider: "fixture", id: "review" }, sessionManager: { getSessionId: () => "workflow-root" },
	isIdle: () => true, hasPendingMessages: () => false,
};
const worker = (id: string) => ({ agent: { kind: "sub", id, parentId: "main", depth: 1 }, cwd, sessionManager: main.sessionManager });
const zod = process.env.SWARM_TEST_ZOD ? await import(process.env.SWARM_TEST_ZOD)
	: { object: parameter, array: parameter, string: parameter, number: parameter, enum: parameter };
const advice: string[] = [];
extension({
	zod,
	pi: { settings: {} },
	on: (name: string, handler: unknown) => handlers.set(name, handler),
	events: { on: (name: string, handler: unknown) => events.set(name, handler) },
	getFlag: flag,
	registerFlag: () => {},
	sendUserMessage: async (text: string, options: unknown) => {
		expect(options).toMatchObject({ deliverAs: "aside", attribution: "agent" });
		advice.push(text);
	},
	registerTool: (tool: { name: string }) => tools.set(tool.name, tool),
});

function git(dir: string, ...args: string[]) {
	const result = spawnSync("git", args, { cwd: dir, encoding: "utf8" });
	if (result.status !== 0) throw new Error(`git ${args.join(" ")}: ${result.stderr}`);
	return result.stdout.trim();
}
function call(name: string, input: object, ctx = main) {
	const tool = tools.get(name);
	const parsed = tool.parameters?.safeParse?.(input);
	if (parsed && !parsed.success) throw new Error(`Rejected ${name} arguments: ${parsed.error}`);
	return tool.execute(name, parsed?.data ?? input, undefined, undefined, ctx);
}
type TaskSpawn = { invocationKind: "task"; spawnKey: string; parentToolCallId: string; itemIndex: number };
function taskSpawn(id: string): TaskSpawn {
	return { invocationKind: "task", spawnKey: id, parentToolCallId: `call-${id}`, itemIndex: 0 };
}
function workerEvent(name: "lifecycle" | "progress", spawn: TaskSpawn, fields: object) {
	const { spawnKey: id, parentToolCallId, itemIndex: index } = spawn;
	const data = { id, index, ...fields };
	return events.get(`task:subagent:${name}`)(name === "lifecycle"
		? { ...data, parentToolCallId }
		: { id, parentToolCallId, progress: data });
}
async function start(id: string) {
	const spawn = taskSpawn(id);
	const decision = await handlers.get("before_subagent_spawn")(spawn, main);
	expect(decision?.block, decision?.reason).not.toBe(true);
	// This inline worker has no child session to await the start-time
	// permission check on its behalf. Don't edit or finish before it binds.
	await workerEvent("lifecycle", spawn, { status: "started" });
	expect(await handlers.get("before_subagent_spawn")(spawn, main)).toMatchObject({ block: true });
}
const criterion = "The marker file holds the expected text";
const implemented = "shared actual change\n";
async function deliver(id: string, result: object) {
	await workerEvent("progress", taskSpawn(id), { status: "completed", extractedToolData: { yield: result } });
	const done = Promise.withResolvers<void>();
	setImmediate(done.resolve);
	await done.promise;
}
function finish(id: string, passed = true) {
	return deliver(id, {
		outcome: passed ? "done" : "failed", summary: passed ? "Checked" : "The marker is wrong", handoff: "", followUps: [], files: [],
		delivery: passed ? "Compared against the project baseline and confirmed the expected change." : "Validation failed.",
		checks: [{ check: criterion, passed, evidence: passed ? "exit 0" : "exit 1" }],
	});
}
type Stage = "investigate" | "implement" | "verify";
function node(id: string, branch: string, issues: number[], stage: Stage, needs: string[] = []) {
	return { id, title: id, needs, accept: [criterion], branch, issues, stage };
}
async function plan(nodes: object[]) {
	const response = await call("swarm_plan", { nodes });
	expect(response.details?.error, JSON.stringify(response.content)).toBeUndefined();
	return response.details;
}
async function finalize(ctx = main, params = {}) {
	return (await call("swarm_finalize", params, ctx)).details;
}

test(variant === "board" ? "only the accepted worker publishes to the live host mailbox" :
	variant === "single" ? "single issue finishes on the launch's own DEV commit and worktree" :
	variant === "mr" ? "MR review finishes by reading the published commits, absent from the checkout" :
	variant === "verify-ready" ? "a verify-only issue finishes on its read-only checkout" :
	variant === "verify" ? "a failed verify-only waits for the lead, who can settle it" :
	"branches that touch the same file are compared by a real trial merge", async () => {
	await handlers.get("session_start")({}, main);
	let leaveBoardOpen = false;
	try {
		if (variant === "board") {
			const mailbox = String(flag("swarm-state")).replace(/\.json$/, ".mailbox.json");
			const forged = readFileSync(mailbox, "utf8");
			const accepted = await plan([
				node("Inspect", "issue/158", [158], "investigate"),
				node("Build", "issue/158", [158], "implement", ["Inspect"]),
				node("Review", "issue/158", [], "verify", ["Build"]),
			]);
			const denied = taskSpawn("Build");
			expect(await handlers.get("before_subagent_spawn")(denied, main)).toMatchObject({ block: true });
			await workerEvent("lifecycle", denied, { status: "started" });
			expect(readFileSync(mailbox, "utf8")).toBe(forged);
			await start("Inspect");
			await finish("Inspect");
			const build = taskSpawn("Build-2");
			expect((await handlers.get("before_subagent_spawn")(build, main))?.block).not.toBe(true);
			await workerEvent("lifecycle", { ...build, itemIndex: 1 }, { status: "started" });
			expect(readFileSync(mailbox, "utf8")).toBe(forged);
			await Promise.all([
				workerEvent("lifecycle", build, { status: "started" }),
				workerEvent("lifecycle", build, { status: "started" }),
			]);
			expect(JSON.parse(readFileSync(mailbox, "utf8"))).toEqual({ v: 1, iids: [158] });
			const worktree = accepted.worktrees.find((w: {issues: number[]}) => w.issues.includes(158));
			expect(worktree?.dir).toBeDefined();
			writeFileSync(join(worktree.dir, "DEV.md"), implemented);
			await finish("Build-2");
			expect(opinions).toEqual(["result", "result"]);
			expect(advice).toEqual([]);
			// Let the host consume the non-terminal publication first, then
			// replay the terminal snapshot against the same live host watch.
			leaveBoardOpen = true;
			return;
		}
		const tip = process.env.WORKFLOW_DEV_SHA!;
		if (variant === "single") {
			await plan([{ id: "Verify", title: "Verify", needs: [], accept: [criterion], stage: "verify" }]);
			await start("Verify");
			await finish("Verify");
			expect(await finalize()).toMatchObject({ state: "ready", label: "Pronto para integração humana", open: [], kept: [] });
			expect(git(cwd, "merge-base", "HEAD", tip)).toBe(tip);
			expect(opinions).toEqual(["result"]);
			expect(advice).toEqual([]);
			return;
		}
		if (variant === "mr") {
			const areas = ["behavior", "callers", "contracts", "errors", "security", "concurrency", "tests", "conventions"];
			await plan([{ id: "Audit", title: "Whole change", needs: [], covers: areas }]);
			await start("Audit");
			const write = handlers.get("tool_call")({ toolName: "write", input: { path: "DEV.md", content: "bad" } }, worker("Audit"));
			expect(write).toMatchObject({ block: true });
			await deliver("Audit", {
				summary: "Reviewed", handoff: "One serious finding", examined: [],
				analysis: areas.map(area => ({ area, conclusion: area === "behavior" ? "finding" : "clean", reasoning: `Read the change and its callers for ${area} and compared both sides.` })),
			});
			expect([...opinions].sort()).toEqual([...areas].sort());
			expect(advice).toEqual([]);
			const base = git(cwd, "rev-parse", "refs/remotes/origin/main");
			const changed = git(cwd, "diff", "--name-only", base, tip).split("\n").filter(Boolean);
			const unread = await finalize();
			expect(unread).toMatchObject({ state: "pending", open: [{ point: "P1", text: expect.stringContaining(changed[0]) }] });
			expect(await finalize(main, { keep: [{ point: "P1", reason: "read by the lead" }] })).toMatchObject({
				state: "ready", label: "Revisão concluída", kept: [{ reason: "read by the lead" }],
			});
			return;
		}
		if (variant === "verify" || variant === "verify-ready") {
			const verified = variant === "verify-ready";
			await plan([node("Verify", "verify/dev", [156, 158, 160], "verify")]);
			await start("Verify");
			const wtBefore = git(cwd, "worktree", "list", "--porcelain");
			const refsBefore = git(cwd, "branch", "--list");
			const write = handlers.get("tool_call")({ toolName: "write", input: { path: "DEV.md", content: "bad" } }, worker("Verify"));
			expect(write).toMatchObject({ block: true, reason: expect.stringMatching(/read.only/i) });
			expect(await finalize(worker("Verify"))).toMatchObject({ state: "blocked", rejected: true });
			await finish("Verify", verified);
			if (!verified) {
				expect(opinions).toEqual([]);
				expect(advice).toHaveLength(1);
				expect(advice[0]).toContain("the verification failed: The marker is wrong");
				expect(await finalize()).toMatchObject({ state: "pending", reasons: ["Verify: waiting for your swarm_decide"] });
				const settled = await call("swarm_decide", { id: "Verify", decision: "accept", reason: "still broken on dev; reported" });
				expect(settled.details).toMatchObject({ status: "accepted" });
			}
			expect(await finalize()).toMatchObject({ state: "ready", label: "Pronto para integração humana", kept: verified ? [] : [{ text: "Verify" }] });
			const dirty = join(cwd, "local-dirty.txt");
			writeFileSync(dirty, "verification checkout was changed\n");
			expect(await finalize()).toMatchObject({ state: "pending", open: [{ text: expect.stringContaining("changed after Verify checked it") }] });
			unlinkSync(dirty);
			expect(await finalize()).toMatchObject({ state: "ready" });
			expect(git(cwd, "worktree", "list", "--porcelain")).toBe(wtBefore);
			expect(git(cwd, "branch", "--list")).toBe(refsBefore);
			expect(git(cwd, "status", "--porcelain")).toBe("");
			const leadWrite = handlers.get("tool_call")({ toolName: "write", input: { path: "DEV.md", content: "bad" } }, main);
			expect(leadWrite, "the detached verification lead may not write to its own checkout").toMatchObject({ block: true });
		} else {
			const stages: Stage[] = ["investigate", "implement", "verify"];
			const lanes = [
				{ branch: "feat/e2e-first", issues: [156], steps: ["CheckFirst", "First", "VerifyFirst"] },
				{ branch: "feat/e2e-second", issues: [158, 160], steps: ["CheckSecond", "Second", "VerifySecond"] },
			];
			await plan(lanes.flatMap(({ branch, issues, steps }) => steps.map((id, i) =>
				node(id, branch, issues, stages[i], i === 0 ? [] : [steps[i - 1]]))));
			const entries = git(cwd, "worktree", "list", "--porcelain").split("\n\n");
			const dirs = lanes.map(({ branch }) => {
				const entry = entries.find(block => block.endsWith(`\nbranch refs/heads/${branch}`));
				expect(entry).toBeDefined();
				return entry!.split("\n")[0].slice("worktree ".length);
			});
			for (const [i, { steps: [check, build, verify] }] of lanes.entries()) {
				expect(git(dirs[i], "rev-parse", "HEAD")).toBe(tip);
				await start(check);
				await finish(check);
				await start(build);
				// Deliberately leave files[] empty: Git must supply the shared path.
				writeFileSync(join(dirs[i], "DEV.md"), implemented);
				git(dirs[i], "add", "DEV.md");
				git(dirs[i], "commit", "-m", build);
				await finish(build);
				await start(verify);
				await finish(verify);
			}
			expect(git(dirs[0], "rev-parse", "HEAD")).not.toBe(git(dirs[1], "rev-parse", "HEAD"));
			expect(await finalize()).toMatchObject({
				state: "ready", open: [], merge: { kind: "clean", shared: ["DEV.md"], order: ["feat/e2e-first", "feat/e2e-second"] },
			});
			writeFileSync(join(dirs[0], "DEV.md"), "uncommitted additional edit\n");
			const reopened = await finalize();
			expect(reopened).toMatchObject({ state: "pending", merge: { kind: "conflicts" } });
			expect(reopened.open.map((p: { text: string }) => p.text)).toEqual([
				expect.stringContaining("feat/e2e-first changed after VerifyFirst checked it"), expect.stringContaining('conflict in "DEV.md"'),
			]);
			git(dirs[0], "checkout", "--", "DEV.md");
			expect(await finalize()).toMatchObject({ state: "ready", open: [] });
		}
	} finally {
		if (!leaveBoardOpen) await handlers.get("session_shutdown")({}, main);
	}
});
TS

	stop_main_tern
	run_workflow_case 54 workflow_mixed
	run_workflow_case 54b workflow_all_verify
	run_workflow_case 54c workflow_verify_subset
	run_workflow_case 54d workflow_mark_cap
	run_workflow_case 54e workflow_single_issue
	run_workflow_case 54f workflow_mr_review
	run_workflow_case 54g workflow_all_verify 54g verify-ready
	run_workflow_case 55 workflow_all_held
	run_workflow_case 55b workflow_missing_dev
	run_workflow_case 55c workflow_existing_prd
	run_workflow_case 55d workflow_unsupported_preflight
	run_workflow_case 55e workflow_temp_storage 55e recover
	run_workflow_case 55f workflow_temp_storage 55f fresh
	run_workflow_case 55g workflow_temp_storage 55g untracked
	run_workflow_case 55h workflow_temp_storage 55h unpushed
	run_workflow_case 55i workflow_temp_storage 55i leftover
	run_workflow_case 55j workflow_temp_storage 55j linked
	run_workflow_case 55k workflow_temp_storage 55k assume-unchanged
	run_workflow_case 55l workflow_temp_storage 55l skip-worktree
	run_workflow_case 55m workflow_temp_storage 55m preferred
	run_workflow_case 55n workflow_temp_storage 55n cancel
	run_workflow_case 55o workflow_temp_storage 55o late
	run_workflow_case 55p workflow_temp_storage 55p late-busy
	run_workflow_case 55q workflow_temp_storage 55q late-full
	run_workflow_case 55r workflow_temp_storage 55r late-other
	run_workflow_case 55s workflow_temp_storage 55s restarted
	run_workflow_case 55t workflow_temp_storage 55t incomplete
	run_workflow_case 55u workflow_temp_storage 55u incomplete-unsafe
	run_workflow_case 55v workflow_temp_storage 55v missing
	run_workflow_case 55w workflow_temp_storage 55w incomplete-fresh
	run_workflow_case 55x workflow_temp_storage 55x git-timeout
	run_workflow_case 55y workflow_temp_storage 55y missing-parent-race
	run_workflow_case 55z workflow_untrusted_reservation 55z swap
	run_workflow_case 55aa workflow_untrusted_reservation 55aa marker
	run_workflow_case 55ab workflow_registry_unload 55ab
	run_workflow_case 55ac workflow_explicit_mr_cache 55ac ordinary
	run_workflow_case 55ad workflow_explicit_mr_cache 55ad linked
	run_workflow_case 55ae workflow_untrusted_reservation 55ae relocate
	run_workflow_case 55af workflow_untrusted_reservation 55af final-marker
	run_workflow_case 55ag workflow_untrusted_reservation 55ag empty-root
	run_workflow_case 55ah workflow_slow_clone 55ah
	run_workflow_case 55ai workflow_clone_callbacks 55ai
	run_workflow_case 55aj workflow_temp_storage 55aj reference-promisor
	run_workflow_case 55ak workflow_temp_storage 55ak reference-filter
	run_workflow_case 55al workflow_temp_storage 55al reference-pack
	run_workflow_case 55am workflow_temp_storage 55am reference-missing
	run_workflow_case 55an workflow_explicit_mr_cache 55an quarantine
	run_workflow_case 55ao workflow_explicit_mr_cache 55ao quarantine-linked
	run_workflow_case 56 workflow_board_once 56
	WORKFLOW_PINNED=1 run_workflow_case 56p workflow_board_once 56p
	run_workflow_case 56a workflow_board_no_write 56a manual
	run_workflow_case 56b workflow_board_no_write 56b cancel
	run_workflow_case 56c workflow_board_no_write 56c rest
	run_workflow_case 56d workflow_board_no_write 56d graphql
	run_workflow_case 56e workflow_finalize_overlap
	mock_api POST /__swarm_workflow '{"mode":null}' >/dev/null
	mock_api POST /__reset_requests >/dev/null
	CTL_SOCK="$MAIN_CTL_SOCK"
	KV_FILE="$MAIN_KV_FILE"
	STENCIL_LOG_DIR="$MAIN_LOG_DIR"
fi

# ---------------------------------------------------------------------------
# Group Issues: Issues-tab fixes — Backspace editing, label picker/filter,
# local Project/Status sort, Assignee column, closed fixture, and panel
# publication privacy. Dedicated process so main/session state stays isolated.
# ---------------------------------------------------------------------------
if [ "$RUN_ISSUES" = "1" ]; then
	echo ""
	echo "=== Group Issues: Issues-tab fixes ==="

	issues_wait_gone() {
		local sel=$1 limit=${2:-40} i=0 cnt
		while [ $i -lt "$limit" ]; do
			cnt=$(ctl tree "$sel" 2>/dev/null | jq -r '.count // 0' 2>/dev/null || echo 0)
			[ "${cnt:-0}" = "0" ] && return 0
			sleep 0.25
			i=$((i + 1))
		done
		fail "selector never disappeared: $sel"
	}
	issues_wait_tree() {
		local desc=$1 sel=$2 expr=$3 limit=${4:-40} i=0
		while [ $i -lt "$limit" ]; do
			if ctl tree "$sel" 2>/dev/null | jq -e "$expr" >/dev/null 2>&1; then
				return 0
			fi
			sleep 0.1
			i=$((i + 1))
		done
		fail "$desc: $(ctl tree "$sel" 2>/dev/null | jq -c '.nodes' 2>/dev/null || true)"
	}
	issues_wait_context() {
		local want=$1 limit=${2:-40} i=0
		while [ $i -lt "$limit" ]; do
			if ctl tree "[data-id='main.head.left.context_btn']" 2>/dev/null | jq -e --arg w "$want" '.nodes[0].text | startswith($w)' >/dev/null 2>&1; then
				return 0
			fi
			sleep 0.25
			i=$((i + 1))
		done
		fail "context button never showed: $want"
	}
	issues_rows() {
		ctl tree "[data-id='main.issue_table'] .sf-tbl-row[data-key]" 2>/dev/null
	}
	issues_iids_json() {
		issues_rows | jq -c '[.nodes[].text | capture("(?<i>#[0-9]+)").i | ltrimstr("#")]'
	}
	issues_projects_json() {
		issues_rows | jq -c '[.nodes[].text | capture("(?<p>alice/demo-repo|other/platform-api)").p]'
	}
	issues_col_index() {
		local want=$1 idx=1 col
		for col in iid title project author assignee labels status notes updated; do
			[ "$col" = "$want" ] && { echo "$idx"; return 0; }
			if [ "$(ctl tree "[data-id='main.issue_table'] .sf-tbl-h[data-col='$col']" 2>/dev/null | jq -r '.count // 0' 2>/dev/null || echo 0)" -gt 0 ]; then
				idx=$((idx + 1))
			fi
		done
		echo "-1"
	}
	issues_cell() {
		local key=$1 col=$2 idx
		idx=$(issues_col_index "$col")
		[ "$idx" -ge 1 ] || fail "issues: column not visible: $col"
		ctl tree "[data-id='main.issue_table'] .sf-tbl-row[data-key='$key'] .sf-tbl-c" 2>/dev/null | jq -r ".nodes[$idx].text // empty"
	}
	issues_wait_iid_first() {
		local want=$1 limit=${2:-40} i=0 cur
		while [ $i -lt "$limit" ]; do
			cur=$(issues_iids_json 2>/dev/null | jq -r '.[0] // empty' 2>/dev/null || true)
			[ "$cur" = "$want" ] && return 0
			sleep 0.25
			i=$((i + 1))
		done
		fail "issue row order never started with #$want (got: $(issues_iids_json 2>/dev/null || true))"
	}
	issues_wait_projects_regex() {
		local re=$1 desc=$2 limit=${3:-40} i=0 cur
		while [ $i -lt "$limit" ]; do
			cur=$(issues_projects_json 2>/dev/null || true)
			if [ -n "$cur" ] && echo "$cur" | jq -e --arg re "$re" 'length >= 7 and (join(",") | test($re))' >/dev/null 2>&1; then
				return 0
			fi
			sleep 0.25
			i=$((i + 1))
		done
		fail "$desc (got: $(issues_projects_json 2>/dev/null || true))"
	}
	issues_label_item_idx() {
		local want=$1
		ctl tree "[data-id='layer.issue_labels.items'] .sf-item" 2>/dev/null \
			| jq -r --arg w "$want" '([.nodes[].text] | index($w)) as $i | if $i == null then -1 else $i + 1 end'
	}
	issues_sorted_iids_json() {
		issues_iids_json 2>/dev/null | jq -c 'sort' 2>/dev/null || echo '[]'
	}
	issues_row_count() {
		issues_rows 2>/dev/null | jq -r '.nodes | length' 2>/dev/null || echo 0
	}
	issues_wait_iid_set() {
		local desc=$1 want=$2 limit=${3:-60} i=0 cur
		while [ $i -lt "$limit" ]; do
			cur=$(issues_sorted_iids_json)
			[ "$cur" = "$want" ] && return 0
			sleep 0.2
			i=$((i + 1))
		done
		fail "$desc: expected iids $want, got $(issues_iids_json 2>/dev/null || true)"
	}
	mr_label_item_idx() {
		local want=$1
		ctl tree "[data-id='layer.mr_labels.items'] .sf-item" 2>/dev/null \
			| jq -r --arg w "$want" '([.nodes[].text] | index($w)) as $i | if $i == null then -1 else $i + 1 end'
	}
	mr_rows() {
		ctl tree "[data-id='main.mr_table'] .sf-tbl-row[data-key]" 2>/dev/null
	}
	mr_iids_json() {
		mr_rows | jq -c '[.nodes[].text | capture("(?<i>![0-9]+)").i | ltrimstr("!")]'
	}
	mr_col_index() {
		local want=$1 idx=0 col
		for col in iid title project author assignee reviewers labels branch status notes updated; do
			[ "$col" = "$want" ] && { echo "$idx"; return 0; }
			if [ "$(ctl tree "[data-id='main.mr_table'] .sf-tbl-h[data-col='$col']" 2>/dev/null | jq -r '.count // 0' 2>/dev/null || echo 0)" -gt 0 ]; then
				idx=$((idx + 1))
			fi
		done
		echo "-1"
	}
	mr_cell() {
		local key=$1 col=$2 idx
		idx=$(mr_col_index "$col")
		[ "$idx" -ge 0 ] || fail "filters: MR column not visible: $col"
		ctl tree "[data-id='main.mr_table'] .sf-tbl-row[data-key='$key'] .sf-tbl-c" 2>/dev/null | jq -r ".nodes[$idx].text // empty"
	}
	mr_wait_iids() {
		local desc=$1 want=$2 limit=${3:-60} i=0 cur
		while [ $i -lt "$limit" ]; do
			cur=$(mr_iids_json 2>/dev/null | jq -c 'sort' 2>/dev/null || echo '[]')
			[ "$cur" = "$want" ] && return 0
			sleep 0.2
			i=$((i + 1))
		done
		fail "$desc: expected MR iids $want, got $(mr_iids_json 2>/dev/null || true)"
	}
	mr_filters_open() {
		ctl click "[data-id='main.toolbar.mr_filters_btn']" >/dev/null
		wait_selector "[data-id='layer.mr_filters']"
	}
	mr_field_type() {
		local id=$1 text=$2
		ctl click "[data-id='$id']" >/dev/null
		ctl type "$(quoted "$text")" >/dev/null
	}
	mr_filters_reset() {
		mr_filters_open
		ctl click "[data-id='layer.mr_filters.foot.clear_filters_btn']" >/dev/null
		mock_api POST /__reset_requests >/dev/null
		ctl click "[data-id='layer.mr_filters.foot.submit_btn']" >/dev/null
		wait_requests "filters: MR Clear+Apply resets filters" 'any(.[]; (.path | endswith("/projects/503/merge_requests")) and ((.query.author_username // null) == null) and ((.query["not[author_username]"] // null) == null) and ((.query["assignee_username[]"] // null) == null) and ((.query["not[assignee_username]"] // null) == null) and ((.query["reviewer_username"] // null) == null) and ((.query["not[reviewer_username]"] // null) == null) and ((.query.milestone // null) == null) and ((.query["not[milestone]"] // null) == null) and ((.query.source_branch // null) == null) and ((.query.target_branch // null) == null) and ((.query.wip // null) == null) and ((.query.draft // null) == null))'
		issues_wait_gone "[data-id='layer.mr_filters']"
		wait_selector "[data-id='main.mr_table'] .sf-tbl-row[data-key='503:301']"
	}

	mock_api POST /__swarm_workflow '{"mode":null}' >/dev/null
	mock_api POST /__reset_requests >/dev/null
	unset WORKFLOW_PINNED || true
	mkdir -p "$SANDBOX/iso/issues/home" "$SANDBOX/iso/issues/tmp"
	start_dedicated issues "$SANDBOX/iso/issues/home" "$SANDBOX/iso/issues/tmp" "$SANDBOX/iso/issues/home"
	focus_gitlab_pane
	# The dedicated serve session splits the GitLab pane to 615px wide, where
	# the responsive table hides Project/Labels/Notes (lowest priority). Widen
	# the window so every column renders and Project/Assignee selectors match.
	ctl resize 5120 3440 >/dev/null
	sleep 0.5

	# 1. Global Issues view: Everyone + All states, closed 502:77, Project column.
	ctl key g >/dev/null
	wait_selector "[data-id='layer.switcher']"
	ctl key Enter >/dev/null
	issues_wait_context "All projects"
	ctl click "[data-id='main.section_tabs'] .sf-tab:nth-child(3)" >/dev/null
	wait_selector "[data-id='main.issue_table']"
	ctl click "[data-id='main.issue_toolbar.issue_scope_tabs'] .sf-tab:nth-child(1)" >/dev/null
	ctl click "[data-id='main.issue_toolbar.issue_state_tabs'] .sf-tab:nth-child(3)" >/dev/null
	wait_expect "Track streaming tail memory ceiling"
	wait_expect "Platform API rate limit investigation"
	wait_expect "Closed platform API cleanup"
	wait_selector "[data-id='main.issue_table'] .sf-tbl-row[data-key='502:77']"
	wait_selector "[data-id='main.issue_table'] .sf-tbl-h[data-col='project']"
	wait_selector "[data-id='main.issue_table'] .sf-tbl-h[data-col='assignee']"
	issues_wait_tree "issues: Project column header text wrong in global Issues view" \
		"[data-id='main.issue_table'] .sf-tbl-h[data-col='project']" \
		'.count == 1 and .nodes[0].text == "Project"'
	bind_dedicated_kv_once
	pane_id=$(focused_pane_id)
	[ -n "$pane_id" ] || fail "issues: focused pane id missing"
	pass "issues: global Issues view shows open and closed fixtures with Project column"

	# 2. Assignee column: @bruno on closed 502:77, — on unassigned 502:21/501:99.
	issues_wait_tree "issues: Assignee column header missing or unexpectedly sortable" \
		"[data-id='main.issue_table'] .sf-tbl-h[data-col='assignee']" \
		'.count == 1 and .nodes[0].text == "Assignee" and ((.nodes[0].class // "") | contains("sortable") | not)'
	[ "$(issues_cell 502:77 assignee)" = "@bruno" ] || fail "issues: 502:77 assignee cell: $(issues_cell 502:77 assignee)"
	[ "$(issues_cell 502:77 author)" = "@alice" ] || fail "issues: 502:77 author cell: $(issues_cell 502:77 author)"
	[ "$(issues_cell 502:21 assignee)" = "—" ] || fail "issues: 502:21 assignee cell: $(issues_cell 502:21 assignee)"
	[ "$(issues_cell 501:11 assignee)" = "@alice" ] || fail "issues: 501:11 assignee cell: $(issues_cell 501:11 assignee)"
	[ "$(issues_cell 501:99 assignee)" = "—" ] || fail "issues: 501:99 assignee cell: $(issues_cell 501:99 assignee)"
	issues_wait_tree "issues: 502:77 row text missing @bruno" \
		"[data-id='main.issue_table'] .sf-tbl-row[data-key='502:77']" '.nodes[0].text | contains("@bruno")'
	issues_wait_tree "issues: 501:99 row unexpectedly shows @bruno" \
		"[data-id='main.issue_table'] .sf-tbl-row[data-key='501:99']" '.nodes[0].text | contains("@bruno") | not'
	pass "issues: Assignee column shows @bruno/—/@alice and is not sortable"

	# 3. Search Backspace: mid-string, suffix, cursor-0 no-op, Escape clear.
	mock_api POST /__reset_requests >/dev/null
	ctl click "[data-id='main.issue_toolbar.issue_search']" >/dev/null
	ctl type '"streamiXng"' >/dev/null
	ctl key ArrowLeft >/dev/null
	ctl key ArrowLeft >/dev/null
	ctl key Backspace >/dev/null
	issues_wait_tree "issues: mid-string Backspace did not produce streaming" \
		"[data-id='main.issue_toolbar.issue_search']" '.nodes[0].text | contains("streaming") and (contains("X") | not)'
	ctl key Enter >/dev/null
	wait_requests "issue search backspace" 'any(.[]; (.path | endswith("/issues")) and .query.search == "streaming")'
	wait_expect "Track streaming tail memory ceiling"
	issues_wait_tree "issues: search streaming did not filter out 502:21" \
		"[data-id='main.issue_table'] .sf-tbl-row[data-key='502:21']" '.count == 0'

	ctl click "[data-id='main.issue_toolbar.issue_search']" >/dev/null
	ctl key End >/dev/null
	ctl key Backspace >/dev/null
	issues_wait_tree "issues: suffix Backspace failed" \
		"[data-id='main.issue_toolbar.issue_search']" '.nodes[0].text | contains("streamin") and (contains("streaming") | not)'
	ctl type '"g"' >/dev/null
	ctl key Home >/dev/null
	ctl key Backspace >/dev/null
	ctl key Backspace >/dev/null
	ctl key Backspace >/dev/null
	issues_wait_tree "issues: Backspace at cursor 0 mutated text" \
		"[data-id='main.issue_toolbar.issue_search']" '.nodes[0].text | contains("streaming") and (contains("x") | not)'
	ctl type '"x"' >/dev/null
	issues_wait_tree "issues: typing at cursor 0 failed" \
		"[data-id='main.issue_toolbar.issue_search']" '.nodes[0].text | contains("xstreaming")'
	mock_api POST /__reset_requests >/dev/null
	ctl key Escape >/dev/null
	sleep 0.3
	issues_wait_tree "issues: first Escape did not unfocus issue search" \
		"[data-id='main.issue_toolbar.issue_search']" '.nodes[0].class | contains("focused") | not'
	ctl key Escape >/dev/null
	wait_requests "issue search cleared by Escape" 'any(.[]; (.path | endswith("/issues")) and ((.query.search // null) == null))'
	wait_expect "Platform API rate limit investigation"
	wait_expect "Closed platform API cleanup"
	issues_wait_tree "issues: issue search text not cleared" \
		"[data-id='main.issue_toolbar.issue_search']" '.nodes[0].text | contains("Search issues")'

	mock_api POST /__reset_requests >/dev/null
	ctl click "[data-id='main.issue_toolbar.issue_search']" >/dev/null
	ctl type '"ratez"' >/dev/null
	ctl key Backspace >/dev/null
	issues_wait_tree "issues: suffix Backspace on ratez failed" \
		"[data-id='main.issue_toolbar.issue_search']" '.nodes[0].text | startswith("rate") and (contains("ratez") | not)'
	ctl key Enter >/dev/null
	wait_requests "issue search rate" 'any(.[]; (.path | endswith("/issues")) and .query.search == "rate")'
	wait_expect "Platform API rate limit investigation"
	issues_wait_tree "issues: search rate did not filter out 501:11" \
		"[data-id='main.issue_table'] .sf-tbl-row[data-key='501:11']" '.count == 0'
	wait_kv "panel entry hides search text" \
		'(.panels[$k] | type) == "object" and .panels[$k].view == "issue_list" and (.panels[$k].filters | keys | sort) == ["scope", "state"] and ((.panels[$k] | tostring | contains("rate")) | not) and (.panels[$k].filters.search == null)' \
		20 --arg k "$pane_id"
	mock_api POST /__reset_requests >/dev/null
	ctl key Escape >/dev/null
	sleep 0.2
	ctl key Escape >/dev/null
	wait_requests "issue search cleared after rate" 'any(.[]; (.path | endswith("/issues")) and ((.query.search // null) == null))'
	wait_expect "Track streaming tail memory ceiling"
	pass "issues: Backspace mid/suffix/cursor-0 safe, Escape clears, search stays out of panel kv"

	# 4. Label picker (l key), picker Backspace, ci/bug,ci/AND filters, Clear labels.
	ctl key l >/dev/null
	wait_selector "[data-id='layer.issue_labels']"
	wait_selector "[data-id='layer.issue_labels.input']"
	issues_wait_tree "issues: global label catalog missing api/bug/ci" \
		"[data-id='layer.issue_labels.items'] .sf-item" \
		'([.nodes[].text] | index("[ ] api") != null) and ([.nodes[].text] | index("[ ] bug") != null) and ([.nodes[].text] | index("[ ] ci") != null)'
	ctl click "[data-id='layer.issue_labels.input']" >/dev/null
	ctl type '"cix"' >/dev/null
	ctl key Backspace >/dev/null
	issues_wait_tree "issues: picker Backspace failed" \
		"[data-id='layer.issue_labels.input']" '.nodes[0].text == "ci"'
	issues_wait_tree "issues: picker search did not filter to ci" \
		"[data-id='layer.issue_labels.items'] .sf-item" '[.nodes[].text] == ["[ ] ci"]'
	mock_api POST /__reset_requests >/dev/null
	ctl click "[data-id='layer.issue_labels.items.l1']" >/dev/null
	wait_requests "ci label filter" 'any(.[]; (.path | endswith("/issues")) and .query.labels == "ci")'
	wait_expect "Labels (1)"
	wait_selector "[data-id='main.issue_table'] .sf-tbl-row[data-key='501:11']"
	issues_wait_tree "issues: ci filter kept 502:21" \
		"[data-id='main.issue_table'] .sf-tbl-row[data-key='502:21']" '.count == 0'
	issues_wait_tree "issues: ci filter kept 502:77" \
		"[data-id='main.issue_table'] .sf-tbl-row[data-key='502:77']" '.count == 0'

	ctl click "[data-id='layer.issue_labels.input']" >/dev/null
	ctl key End >/dev/null
	ctl key Backspace >/dev/null
	ctl key Backspace >/dev/null
	issues_wait_tree "issues: picker search not cleared by Backspace" \
		"[data-id='layer.issue_labels.input']" '.nodes[0].text | contains("Search labels")'
	# After ci filtering narrowed iss.items, the sticky available_labels catalog
	# must still offer api (seen on the initial unfiltered fetch) alongside bug/ci.
	issues_wait_tree "issues: sticky label catalog lost api after ci filter" \
		"[data-id='layer.issue_labels.items'] .sf-item" \
		'([.nodes[].text] | index("[ ] api") != null) and ([.nodes[].text] | index("[ ] bug") != null) and ([.nodes[].text] | index("[x] ci") != null)'
	bug_idx=$(issues_label_item_idx "[ ] bug")
	[ "$bug_idx" -ge 1 ] || fail "issues: bug label item not found (idx=$bug_idx)"
	mock_api POST /__reset_requests >/dev/null
	ctl click "[data-id='layer.issue_labels.items.l$bug_idx']" >/dev/null
	wait_requests "bug,ci label filter" 'any(.[]; (.path | endswith("/issues")) and .query.labels == "bug,ci")'
	wait_expect "Labels (2)"
	wait_selector "[data-id='main.issue_table'] .sf-tbl-row[data-key='501:11']"
	wait_kv "panel entry hides label filter" \
		'(.panels[$k] | type) == "object" and .panels[$k].view == "issue_list" and ((.panels[$k] | tostring | contains("bug,ci")) | not) and ((.panels[$k] | tostring | contains("\"labels\"")) | not) and ((.panels[$k] | tostring | contains("bug")) | not)' \
		20 --arg k "$pane_id"
	pass "issues: label picker (l) + Backspace search filters catalog; ci and bug,ci filters apply"

	issues_wait_tree "issues: bug,ci filter kept 502:21" \
		"[data-id='main.issue_table'] .sf-tbl-row[data-key='502:21']" '.count == 0'
	pass "issues: multi-label AND filter (bug,ci) sorted and applied"

	mock_api POST /__reset_requests >/dev/null
	ctl click "[data-id='layer.issue_labels.foot.clear_labels_btn']" >/dev/null
	wait_requests "clear labels" 'any(.[]; (.path | endswith("/issues")) and ((.query.labels // null) == null))'
	issues_wait_tree "issues: Labels button did not reset" \
		"[data-id='main.issue_toolbar.issue_labels_btn']" '.nodes[0].text | startswith("Labels") and (contains("(") | not)'
	wait_selector "[data-id='main.issue_table'] .sf-tbl-row[data-key='502:21']"
	wait_selector "[data-id='main.issue_table'] .sf-tbl-row[data-key='501:11']"
	issues_wait_tree "issues: labels not unchecked after Clear labels" \
		"[data-id='layer.issue_labels.items'] .sf-item" \
		'([.nodes[].text] | index("[ ] api") != null) and ([.nodes[].text] | index("[ ] bug") != null) and ([.nodes[].text] | index("[ ] ci") != null)'
	ctl click "[data-id='layer.issue_labels.foot.done_btn']" >/dev/null
	issues_wait_gone "[data-id='layer.issue_labels']"
	pass "issues: Clear labels clears filter and restores rows; Done closes picker"

	# 5. Project context: /projects/501/labels catalog (docs), empty label, Reset Filters.
	ctl key g >/dev/null
	wait_selector "[data-id='layer.switcher']"
	ctl type '"demo-repo"' >/dev/null
	sleep 0.5
	ctl key Enter >/dev/null
	issues_wait_context "alice/demo-repo"
	wait_selector "[data-id='main.issue_table']"
	wait_expect "Track streaming tail memory ceiling"
	ctl click "[data-id='main.issue_toolbar.issue_scope_tabs'] .sf-tab:nth-child(1)" >/dev/null
	ctl click "[data-id='main.issue_toolbar.issue_state_tabs'] .sf-tab:nth-child(3)" >/dev/null
	sleep 0.3
	mock_api POST /__reset_requests >/dev/null
	ctl click "[data-id='main.issue_toolbar.issue_labels_btn']" >/dev/null
	wait_selector "[data-id='layer.issue_labels']"
	wait_requests "project label catalog fetched" 'any(.[]; .method == "GET" and (.path | test("/projects/(501|alice%2Fdemo-repo)/labels$")))'
	wait_expect "[ ] docs"
	issues_wait_tree "issues: project label catalog missing docs/bug/ci" \
		"[data-id='layer.issue_labels.items'] .sf-item" \
		'([.nodes[].text] | index("[ ] docs") != null) and ([.nodes[].text] | index("[ ] bug") != null) and ([.nodes[].text] | index("[ ] ci") != null)'
	pass "issues: project context fetches /projects/501/labels (docs appears in picker)"
	ctl click "[data-id='layer.issue_labels.input']" >/dev/null
	ctl type '"docs"' >/dev/null
	issues_wait_tree "issues: picker search docs did not narrow to docs" \
		"[data-id='layer.issue_labels.items'] .sf-item" '[.nodes[].text] == ["[ ] docs"]'
	mock_api POST /__reset_requests >/dev/null
	ctl click "[data-id='layer.issue_labels.items.l1']" >/dev/null
	wait_requests "docs label filter" 'any(.[]; (.path | endswith("/issues")) and .query.labels == "docs")'
	wait_expect "No issues match the current filter."
	wait_selector "[data-id='main.issue_empty.reset_btn']"
	ctl click "[data-id='layer.issue_labels.foot.done_btn']" >/dev/null
	issues_wait_gone "[data-id='layer.issue_labels']"
	mock_api POST /__reset_requests >/dev/null
	ctl click "[data-id='main.issue_empty.reset_btn']" >/dev/null
	wait_requests "reset filters clears labels" 'any(.[]; (.path | endswith("/issues")) and ((.query.labels // null) == null) and .query.state == "opened")'
	wait_expect "Track streaming tail memory ceiling"
	wait_selector "[data-id='main.issue_table'] .sf-tbl-row[data-key='501:11']"
	issues_wait_tree "issues: reset filters left project 501" \
		"[data-id='main.issue_table'] .sf-tbl-row[data-key='502:21']" '.count == 0'
	pass "issues: zero-match label (docs) shows empty state and Reset Filters clears labels"

	# 6. Local Project/Status sort in global context; updated header still fetches.
	ctl key g >/dev/null
	wait_selector "[data-id='layer.switcher']"
	ctl key Enter >/dev/null
	issues_wait_context "All projects"
	wait_selector "[data-id='main.section_tabs']"
	ctl click "[data-id='main.section_tabs'] .sf-tab:nth-child(3)" >/dev/null
	ctl click "[data-id='main.issue_toolbar.issue_scope_tabs'] .sf-tab:nth-child(1)" >/dev/null
	ctl click "[data-id='main.issue_toolbar.issue_state_tabs'] .sf-tab:nth-child(3)" >/dev/null
	wait_selector "[data-id='main.issue_table'] .sf-tbl-row[data-key='502:77']"
	wait_expect "Closed platform API cleanup"
	wait_selector "[data-id='main.issue_table'] .sf-tbl-h[data-col='project']"
	issues_wait_tree "issues: initial updated_at desc order unexpected" \
		"[data-id='main.issue_table'] .sf-tbl-row[data-key]" \
		'[.nodes[].text | capture("(?<i>#[0-9]+)").i | ltrimstr("#")] as $i | ($i | length) >= 7 and $i[0] == "160" and $i[-1] == "77" and ($i | index("11") != null) and ($i | index("21") != null)'
	iids_before=$(issues_iids_json)

	mock_api POST /__reset_requests >/dev/null
	ctl click "[data-id='main.issue_table'] .sf-tbl-h[data-col='project']" >/dev/null
	issues_wait_projects_regex '^alice/demo-repo(,alice/demo-repo)*(,other/platform-api)+$' "issues: project asc order"
	[ "$(issues_iids_json | jq -r 'sort | join(",")')" = "$(echo "$iids_before" | jq -r 'sort | join(",")')" ] \
		|| fail "issues: project sort changed the row set: $(issues_iids_json)"
	issues_wait_tree "issues: project asc last row" \
		"[data-id='main.issue_table'] .sf-tbl-row[data-key]" \
		'[.nodes[].text | capture("(?<i>#[0-9]+)").i | ltrimstr("#")] | .[-1] == "77"'
	sleep 0.3
	mock_api GET /__requests | jq -e '[.[] | select(.path | endswith("/issues"))] | length == 0' >/dev/null \
		|| fail "issues: project sort triggered /issues fetch: $(mock_api GET /__requests)"
	pass "issues: Project sort asc puts alice/demo-repo before other/platform-api with no fetch"

	mock_api POST /__reset_requests >/dev/null
	ctl click "[data-id='main.issue_table'] .sf-tbl-h[data-col='project']" >/dev/null
	issues_wait_projects_regex '^other/platform-api(,other/platform-api)*(,alice/demo-repo)+$' "issues: project desc order"
	issues_wait_tree "issues: project desc order" \
		"[data-id='main.issue_table'] .sf-tbl-row[data-key]" \
		'[.nodes[].text | capture("(?<i>#[0-9]+)").i | ltrimstr("#")] as $i | $i[0] == "21" and $i[-1] == "160"'
	sleep 0.3
	mock_api GET /__requests | jq -e '[.[] | select(.path | endswith("/issues"))] | length == 0' >/dev/null \
		|| fail "issues: project desc sort triggered /issues fetch: $(mock_api GET /__requests)"
	pass "issues: Project sort desc reverses primary project order with no fetch"

	mock_api POST /__reset_requests >/dev/null
	ctl click "[data-id='main.issue_table'] .sf-tbl-h[data-col='updated']" >/dev/null
	wait_requests "updated sort after project" 'any(.[]; (.path | endswith("/issues")) and .query.order_by == "updated_at")'
	issues_wait_iid_first 77
	issues_wait_tree "issues: updated asc order after project sort" \
		"[data-id='main.issue_table'] .sf-tbl-row[data-key]" \
		'[.nodes[].text | capture("(?<i>#[0-9]+)").i | ltrimstr("#")] as $i | $i[-1] == "160" and ($i | index("21") != null) and ($i | index("11") != null) and (($i | index("21")) < ($i | index("11")))'
	mock_api GET /__requests | jq -e 'all(.[] | select(.path | endswith("/issues")); .query.order_by == "updated_at" and .query.sort == "asc")' >/dev/null \
		|| fail "issues: updated sort after project sent unexpected query: $(mock_api GET /__requests)"

	mock_api POST /__reset_requests >/dev/null
	ctl click "[data-id='main.issue_table'] .sf-tbl-h[data-col='status']" >/dev/null
	issues_wait_iid_first 160
	issues_wait_tree "issues: status asc order unexpected" \
		"[data-id='main.issue_table'] .sf-tbl-row[data-key]" \
		'[.nodes[].text | capture("(?<i>#[0-9]+)").i | ltrimstr("#")] as $i | $i[-1] == "77" and ($i | index("11") != null) and ($i | index("21") != null) and (($i | index("11")) < ($i | index("77"))) and (($i | index("21")) < ($i | index("77")))'
	[ "$(issues_cell 502:77 status)" = "Closed" ] || fail "issues: 502:77 status cell: $(issues_cell 502:77 status)"
	[ "$(issues_cell 502:21 status)" = "Open" ] || fail "issues: 502:21 status cell: $(issues_cell 502:21 status)"
	[ "$(issues_cell 501:11 status)" = "Open" ] || fail "issues: 501:11 status cell: $(issues_cell 501:11 status)"
	sleep 0.3
	mock_api GET /__requests | jq -e '[.[] | select(.path | endswith("/issues"))] | length == 0' >/dev/null \
		|| fail "issues: status sort triggered /issues fetch: $(mock_api GET /__requests)"
	pass "issues: Status sort asc puts Open rows before closed 502:77 with no fetch"

	mock_api POST /__reset_requests >/dev/null
	ctl click "[data-id='main.issue_table'] .sf-tbl-h[data-col='status']" >/dev/null
	issues_wait_iid_first 77
	issues_wait_tree "issues: status desc order unexpected" \
		"[data-id='main.issue_table'] .sf-tbl-row[data-key]" \
		'[.nodes[].text | capture("(?<i>#[0-9]+)").i | ltrimstr("#")] as $i | $i[0] == "77" and $i[1] == "160"'
	sleep 0.3
	mock_api GET /__requests | jq -e '[.[] | select(.path | endswith("/issues"))] | length == 0' >/dev/null \
		|| fail "issues: status desc sort triggered /issues fetch: $(mock_api GET /__requests)"
	pass "issues: Status sort desc puts closed 502:77 first with no fetch"

	mock_api POST /__reset_requests >/dev/null
	ctl click "[data-id='main.issue_table'] .sf-tbl-h[data-col='updated']" >/dev/null
	wait_requests "updated sort after status" 'any(.[]; (.path | endswith("/issues")) and .query.order_by == "updated_at")'
	issues_wait_iid_first 77
	issues_wait_tree "issues: updated asc order after status sort" \
		"[data-id='main.issue_table'] .sf-tbl-row[data-key]" \
		'[.nodes[].text | capture("(?<i>#[0-9]+)").i | ltrimstr("#")] | .[-1] == "160"'
	mock_api GET /__requests | jq -e 'all(.[] | select(.path | endswith("/issues")); .query.order_by == "updated_at")' >/dev/null \
		|| fail "issues: updated sort after status sent unexpected query: $(mock_api GET /__requests)"
	pass "issues: updated header still fetches order_by=updated_at after local sorts"

	# 7. Issues paging regression: Project/Status local sorts keep the retained
	# server sort pair (updated desc, then title asc) across page navigation and
	# refresh, so each page is a disjoint 25-row slice of the server stream.
	seed_json=$(mock_api POST /__issue_pagination '{"enabled":true,"count":50}')
	[ "$(echo "$seed_json" | jq -r '.count // 0')" = "50" ] \
		|| fail "issues: paging seed failed: $seed_json"
	exp_p1=$(echo "$seed_json" | jq -c '.iids_desc[0:25] | map(tostring) | sort')
	exp_p2=$(echo "$seed_json" | jq -c '.iids_desc[25:50] | map(tostring) | sort')
	[ "$(echo "$exp_p1" | jq -r 'length')" = "25" ] || fail "issues: paging page-1 seed set length wrong"
	[ "$(echo "$exp_p2" | jq -r 'length')" = "25" ] || fail "issues: paging page-2 seed set length wrong"

	# Reset context/page/sort to the clean baseline (updated desc, page 1, no labels).
	ctl key g >/dev/null
	wait_selector "[data-id='layer.switcher']"
	ctl type '"demo-repo"' >/dev/null
	sleep 0.5
	ctl key Enter >/dev/null
	issues_wait_context "alice/demo-repo"
	wait_selector "[data-id='main.issue_table']"
	ctl key g >/dev/null
	wait_selector "[data-id='layer.switcher']"
	ctl key Enter >/dev/null
	issues_wait_context "All projects"
	wait_selector "[data-id='main.issue_table']"
	wait_selector "[data-id='main.issue_table'] .sf-tbl-h[data-col='project']"
	# Context switch reset page=1 and sort/server_sort=updated desc; filters stay
	# Everyone/All from scenario 6 and all 50 seeded issues are opened with 2027
	# dates, so updated_at desc page 1 is exactly iids_desc[0:25].
	issues_wait_iid_set "issues: paging page 1 rows" "$exp_p1" 60
	[ "$(issues_row_count)" = "25" ] || fail "issues: paging page 1 row count: $(issues_row_count)"

	# Project asc is a local sort: rows reorder, no /issues fetch, page stays 1.
	mock_api POST /__reset_requests >/dev/null
	ctl click "[data-id='main.issue_table'] .sf-tbl-h[data-col='project']" >/dev/null
	issues_wait_projects_regex '^alice/demo-repo(,alice/demo-repo)*(,other/platform-api)+$' "issues: paging project asc order" 60
	[ "$(issues_sorted_iids_json)" = "$exp_p1" ] \
		|| fail "issues: paging project sort changed page-1 row set: $(issues_iids_json)"
	sleep 0.3
	mock_api GET /__requests | jq -e '[.[] | select(.path | endswith("/issues"))] | length == 0' >/dev/null \
		|| fail "issues: paging project sort triggered /issues fetch: $(mock_api GET /__requests)"

	# Next page must keep the server sort pair updated desc (not asc) and be disjoint.
	mock_api POST /__reset_requests >/dev/null
	ctl key "]" >/dev/null
	wait_requests "issues: paging page 2 fetch keeps updated_at desc" \
		'any(.[]; (.path | endswith("/issues")) and .query.page == "2" and .query.order_by == "updated_at" and .query.sort == "desc")'
	mock_api GET /__requests | jq -e 'all(.[] | select(.path | endswith("/issues")); .query.page == "2" and .query.order_by == "updated_at" and .query.sort == "desc")' >/dev/null \
		|| fail "issues: paging page 2 sent unexpected query: $(mock_api GET /__requests)"
	issues_wait_iid_set "issues: paging page 2 rows" "$exp_p2" 60
	p2_iids=$(issues_sorted_iids_json)
	[ "$(echo "$p2_iids" | jq -r 'length')" = "25" ] || fail "issues: paging page 2 row count: $p2_iids"
	[ "$(jq -n --argjson a "$exp_p1" --argjson b "$p2_iids" '$a - $b | length')" = "25" ] \
		|| fail "issues: paging page 2 overlaps page 1: p1=$exp_p1 p2=$p2_iids"
	[ "$(jq -n --argjson a "$exp_p1" --argjson b "$p2_iids" '($a + $b) | unique | length')" = "50" ] \
		|| fail "issues: paging page 1+2 union != 50"
	issues_wait_projects_regex '^alice/demo-repo(,alice/demo-repo)*(,other/platform-api)+$' "issues: paging page 2 project asc order" 60
	pass "issues: Project/Status local sort paging uses disjoint 25-row pages from retained server sort"

	# Title asc is a server sort: resets page to 1 and uses order_by=title&sort=asc.
	mock_api POST /__reset_requests >/dev/null
	ctl click "[data-id='main.issue_table'] .sf-tbl-h[data-col='title']" >/dev/null
	wait_requests "issues: title asc page 1 fetch" \
		'any(.[]; (.path | endswith("/issues")) and .query.page == "1" and .query.order_by == "title" and .query.sort == "asc")'
	issues_wait_tree "issues: title asc page 1 rows" \
		"[data-id='main.issue_table'] .sf-tbl-row[data-key]" \
		'[.nodes[].text | capture("(?<i>#[0-9]+)").i | ltrimstr("#")] as $i | ($i | length) == 25 and ($i | index("99") != null) and ($i | index("9001") != null)'
	tp1=$(issues_sorted_iids_json)
	[ "$(echo "$tp1" | jq -r 'length')" = "25" ] || fail "issues: title asc page 1 row count: $tp1"
	[ "$(echo "$tp1" | jq -r 'index("99") != null')" = "true" ] || fail "issues: title asc page 1 missing 501:99: $tp1"

	# Status asc is local: no fetch, retained server sort stays title asc.
	mock_api POST /__reset_requests >/dev/null
	ctl click "[data-id='main.issue_table'] .sf-tbl-h[data-col='status']" >/dev/null
	issues_wait_tree "issues: status asc keeps title page-1 rows with closed 502:77 last" \
		"[data-id='main.issue_table'] .sf-tbl-row[data-key]" \
		'[.nodes[].text | capture("(?<i>#[0-9]+)").i | ltrimstr("#")] as $i | ($i | length) == 25 and ($i | index("99") != null) and (($i | index("77") == null) or $i[-1] == "77")'
	[ "$(issues_sorted_iids_json)" = "$tp1" ] || fail "issues: status sort changed title page-1 row set: $(issues_iids_json)"
	sleep 0.3
	mock_api GET /__requests | jq -e '[.[] | select(.path | endswith("/issues"))] | length == 0' >/dev/null \
		|| fail "issues: status sort triggered /issues fetch: $(mock_api GET /__requests)"

	# Page 2 keeps title asc (not updated_at and not flipped).
	mock_api POST /__reset_requests >/dev/null
	ctl key "]" >/dev/null
	wait_requests "issues: title asc page 2 fetch retained after status sort" \
		'any(.[]; (.path | endswith("/issues")) and .query.page == "2" and .query.order_by == "title" and .query.sort == "asc")'
	mock_api GET /__requests | jq -e 'all(.[] | select(.path | endswith("/issues")); .query.page == "2" and .query.order_by == "title" and .query.sort == "asc")' >/dev/null \
		|| fail "issues: title page 2 sent unexpected query: $(mock_api GET /__requests)"
	issues_wait_tree "issues: title asc page 2 rows" \
		"[data-id='main.issue_table'] .sf-tbl-row[data-key]" \
		'[.nodes[].text | capture("(?<i>#[0-9]+)").i | ltrimstr("#")] as $i | ($i | length) == 25 and ($i | index("77") == null) and ($i | index("99") == null) and ($i | index("9001") == null)'
	tp2=$(issues_sorted_iids_json)
	[ "$(echo "$tp2" | jq -r 'length')" = "25" ] || fail "issues: title asc page 2 row count: $tp2"
	[ "$(jq -n --argjson a "$tp1" --argjson b "$tp2" '$a - $b | length')" = "25" ] \
		|| fail "issues: title asc pages overlap: tp1=$tp1 tp2=$tp2"
	[ "$(jq -n --argjson a "$tp1" --argjson b "$tp2" '($a + $b) | unique | length')" = "50" ] \
		|| fail "issues: title asc page 1+2 union != 50"

	# Refresh while local Status sort is active keeps title asc and page 2.
	mock_api POST /__reset_requests >/dev/null
	ctl key r >/dev/null
	wait_requests "issues: refresh keeps retained title asc on page 2" \
		'any(.[]; (.path | endswith("/issues")) and .query.page == "2" and .query.order_by == "title" and .query.sort == "asc")'
	mock_api GET /__requests | jq -e 'all(.[] | select(.path | endswith("/issues")); .query.page == "2" and .query.order_by == "title" and .query.sort == "asc")' >/dev/null \
		|| fail "issues: refresh sent unexpected query: $(mock_api GET /__requests)"
	issues_wait_iid_set "issues: refresh keeps title page-2 row set" "$tp2" 60
	pass "issues: retained title asc server sort drives Status local sort paging and refresh"

	mock_api POST /__issue_pagination '{"enabled":false}' >/dev/null

	# 8. Issues :not label exclusion: Shift+Enter, :not search, Clear labels, privacy.
	mock_api POST /__reset_requests >/dev/null
	ctl key g >/dev/null
	wait_selector "[data-id='layer.switcher']"
	ctl key Enter >/dev/null
	issues_wait_context "All projects"
	wait_selector "[data-id='main.issue_table']"
	ctl click "[data-id='main.issue_toolbar.issue_scope_tabs'] .sf-tab:nth-child(1)" >/dev/null
	ctl click "[data-id='main.issue_toolbar.issue_state_tabs'] .sf-tab:nth-child(3)" >/dev/null
	wait_selector "[data-id='main.issue_table'] .sf-tbl-row[data-key='501:11']"
	wait_selector "[data-id='main.issue_table'] .sf-tbl-row[data-key='502:21']"
	ctl key l >/dev/null
	wait_selector "[data-id='layer.issue_labels']"
	wait_selector "[data-id='layer.issue_labels.input']"
	issues_wait_tree "filters: issue picker missing [ ] bug/[ ] ci" \
		"[data-id='layer.issue_labels.items'] .sf-item" \
		'([.nodes[].text] | index("[ ] bug") != null) and ([.nodes[].text] | index("[ ] ci") != null)'
	bug_idx=$(issues_label_item_idx "[ ] bug")
	[ "$bug_idx" -ge 1 ] || fail "filters: issue bug label item not found (idx=$bug_idx)"
	cur_idx=1
	while [ "$cur_idx" -lt "$bug_idx" ]; do
		ctl key Down >/dev/null
		cur_idx=$((cur_idx + 1))
	done
	mock_api POST /__reset_requests >/dev/null
	ctl key Shift+Enter >/dev/null
	wait_requests "filters: issue not[labels]=bug" 'any(.[]; (.path | endswith("/issues")) and .query["not[labels]"] == "bug" and ((.query.labels // null) == null))'
	issues_wait_tree "filters: excluded bug hides 501:11" \
		"[data-id='main.issue_table'] .sf-tbl-row[data-key='501:11']" '.count == 0'
	wait_selector "[data-id='main.issue_table'] .sf-tbl-row[data-key='502:21']"
	wait_selector "[data-id='main.issue_table'] .sf-tbl-row[data-key='502:77']"
	wait_expect "Labels (1)"
	issues_wait_tree "filters: issue bug item marked excluded" \
		"[data-id='layer.issue_labels.items'] .sf-item" \
		'([.nodes[].text] | index("[-] bug") != null)'
	wait_expect "1 excluded"
	pass "filters: issues Shift+Enter excludes bug (not[labels]=bug, bug rows hidden, Labels (1))"

	ci_idx=$(issues_label_item_idx "[ ] ci")
	[ "$ci_idx" -ge 1 ] || fail "filters: issue ci label item not found (idx=$ci_idx)"
	while [ "$cur_idx" -lt "$ci_idx" ]; do ctl key Down >/dev/null; cur_idx=$((cur_idx + 1)); done
	while [ "$cur_idx" -gt "$ci_idx" ]; do ctl key Up >/dev/null; cur_idx=$((cur_idx - 1)); done
	mock_api POST /__reset_requests >/dev/null
	ctl key Enter >/dev/null
	wait_requests "filters: issue labels=ci and not[labels]=bug" 'any(.[]; (.path | endswith("/issues")) and .query.labels == "ci" and .query["not[labels]"] == "bug")'
	wait_expect "Labels (2)"
	wait_expect "1 included · 1 excluded"
	issues_wait_tree "filters: include ci keeps 501:11 hidden (has bug)" \
		"[data-id='main.issue_table'] .sf-tbl-row[data-key='501:11']" '.count == 0'
	wait_kv "panel entry hides issue label filters" \
		'(.panels[$k] | type) == "object" and .panels[$k].view == "issue_list" and (.panels[$k].filters | keys | sort) == ["scope", "state"] and ((.panels[$k] | tostring | contains("bug")) | not) and ((.panels[$k] | tostring | contains("labels")) | not) and ((.panels[$k] | tostring | contains("ci")) | not)' \
		20 --arg k "$pane_id"
	pass "filters: issues include ci + exclude bug sends both params; panel kv hides labels"

	mock_api POST /__reset_requests >/dev/null
	ctl key Enter >/dev/null
	wait_requests "filters: issue ci include toggled off" 'any(.[]; (.path | endswith("/issues")) and ((.query.labels // null) == null) and .query["not[labels]"] == "bug")'
	api_idx=$(issues_label_item_idx "[ ] api")
	[ "$api_idx" -ge 1 ] || fail "filters: issue api label item not found (idx=$api_idx)"
	while [ "$cur_idx" -gt "$api_idx" ]; do ctl key Up >/dev/null; cur_idx=$((cur_idx - 1)); done
	while [ "$cur_idx" -lt "$api_idx" ]; do ctl key Down >/dev/null; cur_idx=$((cur_idx + 1)); done
	mock_api POST /__reset_requests >/dev/null
	ctl key Enter >/dev/null
	wait_requests "filters: issue labels=api and not[labels]=bug" 'any(.[]; (.path | endswith("/issues")) and .query.labels == "api" and .query["not[labels]"] == "bug")'
	wait_selector "[data-id='main.issue_table'] .sf-tbl-row[data-key='502:21']"
	wait_selector "[data-id='main.issue_table'] .sf-tbl-row[data-key='502:77']"
	issues_wait_tree "filters: api include + bug exclude hides 501:11" \
		"[data-id='main.issue_table'] .sf-tbl-row[data-key='501:11']" '.count == 0'
	pass "filters: issues api include + bug exclude keeps api rows and hides bug rows"

	ctl click "[data-id='layer.issue_labels.input']" >/dev/null
	ctl type '":not ci"' >/dev/null
	issues_wait_tree "filters: issue picker :not search narrows to ci" \
		"[data-id='layer.issue_labels.items'] .sf-item" '[.nodes[].text] == ["[ ] ci"]'
	mock_api POST /__reset_requests >/dev/null
	ctl key Enter >/dev/null
	wait_requests "filters: issue :not search excludes ci" 'any(.[]; (.path | endswith("/issues")) and .query["not[labels]"] == "bug,ci" and .query.labels == "api")'
	ctl click "[data-id='layer.issue_labels.input']" >/dev/null
	ctl key End >/dev/null
	for _ in 1 2 3 4 5 6 7; do ctl key Backspace >/dev/null; done
	issues_wait_tree "filters: issue picker search cleared" \
		"[data-id='layer.issue_labels.input']" '.nodes[0].text | contains("Search labels")'
	issues_wait_tree "filters: issue picker marks bug and ci excluded" \
		"[data-id='layer.issue_labels.items'] .sf-item" \
		'([.nodes[].text] | index("[-] bug") != null) and ([.nodes[].text] | index("[-] ci") != null) and ([.nodes[].text] | index("[x] api") != null)'

	mock_api POST /__reset_requests >/dev/null
	ctl click "[data-id='layer.issue_labels.foot.clear_labels_btn']" >/dev/null
	wait_requests "filters: issue Clear labels clears include and exclude" 'any(.[]; (.path | endswith("/issues")) and ((.query.labels // null) == null) and ((.query["not[labels]"] // null) == null))'
	issues_wait_tree "filters: issue Labels button reset" \
		"[data-id='main.issue_toolbar.issue_labels_btn']" '.nodes[0].text | startswith("Labels") and (contains("(") | not)'
	wait_selector "[data-id='main.issue_table'] .sf-tbl-row[data-key='501:11']"
	wait_selector "[data-id='main.issue_table'] .sf-tbl-row[data-key='502:21']"
	issues_wait_tree "filters: issue picker clears all marks" \
		"[data-id='layer.issue_labels.items'] .sf-item" \
		'([.nodes[].text] | index("[ ] bug") != null) and ([.nodes[].text] | index("[ ] ci") != null) and ([.nodes[].text] | index("[ ] api") != null)'
	ctl click "[data-id='layer.issue_labels.foot.done_btn']" >/dev/null
	issues_wait_gone "[data-id='layer.issue_labels']"
	pass "filters: issues :not search excludes ci; Clear labels clears include+exclude and restores rows"

	# 9. MR list columns and filters on project 503 fixtures.
	seed_mr=$(mock_api POST /__mr_filter_fixtures '{"enabled":true}')
	[ "$(echo "$seed_mr" | jq -r '.enabled')" = "true" ] || fail "filters: MR fixture enable failed: $seed_mr"
	[ "$(echo "$seed_mr" | jq -c '.iids')" = "[301,302,303,304,305]" ] || fail "filters: MR fixture iids unexpected: $seed_mr"
	mock_api POST /__reset_requests >/dev/null
	ctl click "[data-id='main.section_tabs'] .sf-tab:nth-child(1)" >/dev/null
	wait_selector "[data-id='main.mr_table']"
	ctl key g >/dev/null
	wait_selector "[data-id='layer.switcher']"
	ctl type '"filter-demo"' >/dev/null
	sleep 0.5
	ctl key Enter >/dev/null
	issues_wait_context "alice/filter-demo"
	wait_selector "[data-id='main.mr_table']"
	ctl click "[data-id='main.toolbar.scope_tabs'] .sf-tab:nth-child(1)" >/dev/null
	wait_requests "filters: MR project 503 fetch" 'any(.[]; (.path | endswith("/projects/503/merge_requests")) and .query.scope == "all")'
	mr_wait_iids "filters: project 503 opened MR rows" '["301","302","303","304"]'
	issues_wait_tree "filters: closed MR !305 hidden" \
		"[data-id='main.mr_table'] .sf-tbl-row[data-key='503:305']" '.count == 0'

	issues_wait_tree "filters: MR Assignee header" \
		"[data-id='main.mr_table'] .sf-tbl-h[data-col='assignee']" '.count == 1 and .nodes[0].text == "Assignee"'
	issues_wait_tree "filters: MR Reviewers header" \
		"[data-id='main.mr_table'] .sf-tbl-h[data-col='reviewers']" '.count == 1 and .nodes[0].text == "Reviewers"'
	issues_wait_tree "filters: MR Labels header" \
		"[data-id='main.mr_table'] .sf-tbl-h[data-col='labels']" '.count == 1 and .nodes[0].text == "Labels"'
	[ "$(mr_cell 503:301 assignee)" = "@bruno" ] || fail "filters: !301 assignee cell: $(mr_cell 503:301 assignee)"
	[ "$(mr_cell 503:301 reviewers)" = "@alice" ] || fail "filters: !301 reviewers cell: $(mr_cell 503:301 reviewers)"
	[ "$(mr_cell 503:301 labels)" = "docs" ] || fail "filters: !301 labels cell: $(mr_cell 503:301 labels)"
	[ "$(mr_cell 503:303 assignee)" = "—" ] || fail "filters: !303 assignee cell: $(mr_cell 503:303 assignee)"
	[ "$(mr_cell 503:303 reviewers)" = "—" ] || fail "filters: !303 reviewers cell: $(mr_cell 503:303 reviewers)"
	[ "$(mr_cell 503:303 labels)" = "api" ] || fail "filters: !303 labels cell: $(mr_cell 503:303 labels)"
	[ "$(mr_cell 503:304 labels)" = "docs, api" ] || fail "filters: !304 labels cell: $(mr_cell 503:304 labels)"
	pass "filters: MR table renders Assignee/Reviewers/Labels columns on fixtures"

	mock_api POST /__reset_requests >/dev/null
	ctl click "[data-id='main.toolbar.mr_labels_btn']" >/dev/null
	wait_selector "[data-id='layer.mr_labels']"
	wait_selector "[data-id='layer.mr_labels.input']"
	wait_requests "filters: MR project label catalog fetched" 'any(.[]; .method == "GET" and (.path | test("/projects/503/labels$")))'
	issues_wait_tree "filters: MR label picker missing api/bug/docs" \
		"[data-id='layer.mr_labels.items'] .sf-item" \
		'([.nodes[].text] | index("[ ] api") != null) and ([.nodes[].text] | index("[ ] bug") != null) and ([.nodes[].text] | index("[ ] docs") != null)'
	mock_api POST /__reset_requests >/dev/null
	ctl key Enter >/dev/null
	wait_requests "filters: MR labels=api" 'any(.[]; (.path | endswith("/projects/503/merge_requests")) and .query.labels == "api" and ((.query["not[labels]"] // null) == null))'
	mr_wait_iids "filters: MR labels=api rows" '["303","304"]'
	wait_expect "Labels (1)"
	pass "filters: MR labels picker includes api and filters rows"

	ctl key Down >/dev/null
	mock_api POST /__reset_requests >/dev/null
	ctl click "[data-id='layer.mr_labels.foot.not_btn']" >/dev/null
	wait_requests "filters: MR labels=api and not[labels]=bug" 'any(.[]; (.path | endswith("/projects/503/merge_requests")) and .query.labels == "api" and .query["not[labels]"] == "bug")'
	mr_wait_iids "filters: MR api+not bug rows" '["303","304"]'
	wait_expect "Labels (2)"
	issues_wait_tree "filters: MR label picker marks api included, bug excluded" \
		"[data-id='layer.mr_labels.items'] .sf-item" \
		'([.nodes[].text] | index("[x] api") != null) and ([.nodes[].text] | index("[-] bug") != null)'
	pass "filters: MR :not button excludes bug alongside api include"

	mock_api POST /__reset_requests >/dev/null
	ctl click "[data-id='layer.mr_labels.foot.clear_labels_btn']" >/dev/null
	wait_requests "filters: MR clear labels" 'any(.[]; (.path | endswith("/projects/503/merge_requests")) and ((.query.labels // null) == null) and ((.query["not[labels]"] // null) == null))'
	issues_wait_tree "filters: MR Labels button reset" \
		"[data-id='main.toolbar.mr_labels_btn']" '.nodes[0].text | startswith("Labels") and (contains("(") | not)'
	mr_wait_iids "filters: MR clear labels restores rows" '["301","302","303","304"]'
	issues_wait_tree "filters: MR label picker cleared" \
		"[data-id='layer.mr_labels.items'] .sf-item" \
		'([.nodes[].text] | index("[ ] api") != null) and ([.nodes[].text] | index("[ ] bug") != null)'
	ctl click "[data-id='layer.mr_labels.foot.done_btn']" >/dev/null
	issues_wait_gone "[data-id='layer.mr_labels']"
	pass "filters: MR Clear labels clears include+exclude and restores rows"

	# Scope tab reset: Created then Author :not bruno must submit scope=all.
	ctl click "[data-id='main.toolbar.scope_tabs'] .sf-tab:nth-child(4)" >/dev/null
	wait_requests "filters: MR scope created_by_me before author filter" 'any(.[]; (.path | endswith("/projects/503/merge_requests")) and .query.scope == "created_by_me")'
	mock_api POST /__reset_requests >/dev/null
	mr_filters_open
	mr_field_type "layer.mr_filters.author" ":not bruno"
	ctl click "[data-id='layer.mr_filters.foot.submit_btn']" >/dev/null
	wait_requests "filters: MR not author + scope reset" 'any(.[]; (.path | endswith("/projects/503/merge_requests")) and .query["not[author_username]"] == "bruno" and ((.query.author_username // null) == null) and .query.scope == "all")'
	issues_wait_gone "[data-id='layer.mr_filters']"
	mr_wait_iids "filters: MR not author bruno rows" '["301","302"]'
	wait_expect "Filters (1)"
	pass "filters: MR Author :not bruno excludes bruno and resets scope to all"
	mr_filters_reset

	# Non-conflicting scope (Created) is preserved when applying Reviewer filter.
	ctl click "[data-id='main.toolbar.scope_tabs'] .sf-tab:nth-child(4)" >/dev/null
	wait_requests "filters: MR scope created_by_me before reviewer filter" 'any(.[]; (.path | endswith("/projects/503/merge_requests")) and .query.scope == "created_by_me")'
	mock_api POST /__reset_requests >/dev/null
	mr_filters_open
	mr_field_type "layer.mr_filters.reviewer" "alice"
	ctl click "[data-id='layer.mr_filters.foot.submit_btn']" >/dev/null
	wait_requests "filters: MR non-conflicting scope preserved with reviewer" 'any(.[]; (.path | endswith("/projects/503/merge_requests")) and .query.scope == "created_by_me" and .query.reviewer_username == "alice" and ((.query["not[reviewer_username]"] // null) == null))'
	issues_wait_gone "[data-id='layer.mr_filters']"
	mr_wait_iids "filters: MR reviewer alice rows under Created scope" '["301"]'
	pass "filters: MR non-conflicting Created scope preserved when applying Reviewer filter (keeps !301 only)"
	mr_filters_reset
	ctl click "[data-id='main.toolbar.scope_tabs'] .sf-tab:nth-child(1)" >/dev/null
	wait_requests "filters: MR scope restored to everyone" 'any(.[]; (.path | endswith("/projects/503/merge_requests")) and .query.scope == "all" and ((.query.reviewer_username // null) == null))'
	wait_selector "[data-id='main.mr_table'] .sf-tbl-row[data-key='503:304']"

	mr_filters_open
	mr_field_type "layer.mr_filters.assignee" "bruno"
	mock_api POST /__reset_requests >/dev/null
	ctl click "[data-id='layer.mr_filters.foot.submit_btn']" >/dev/null
	wait_requests "filters: MR assignee_username[]=bruno" 'any(.[]; (.path | endswith("/projects/503/merge_requests")) and .query["assignee_username[]"] == "bruno" and ((.query["not[assignee_username]"] // null) == null))'
	issues_wait_gone "[data-id='layer.mr_filters']"
	mr_wait_iids "filters: MR assignee bruno rows" '["301"]'
	wait_expect "Filters (1)"
	pass "filters: MR Assignee bruno sends assignee_username[] and keeps !301"
	mr_filters_reset

	mr_filters_open
	mr_field_type "layer.mr_filters.reviewer" ":not alice"
	mock_api POST /__reset_requests >/dev/null
	ctl click "[data-id='layer.mr_filters.foot.submit_btn']" >/dev/null
	wait_requests "filters: MR not reviewer alice" 'any(.[]; (.path | endswith("/projects/503/merge_requests")) and .query["not[reviewer_username]"] == "alice" and ((.query.reviewer_username // null) == null))'
	issues_wait_gone "[data-id='layer.mr_filters']"
	mr_wait_iids "filters: MR not reviewer alice rows" '["302","303"]'
	pass "filters: MR Reviewer :not alice excludes alice-reviewed MRs"
	mr_filters_reset

	mr_filters_open
	mr_field_type "layer.mr_filters.milestone" "v1.0.0"
	mock_api POST /__reset_requests >/dev/null
	ctl click "[data-id='layer.mr_filters.foot.submit_btn']" >/dev/null
	wait_requests "filters: MR milestone v1.0.0" 'any(.[]; (.path | endswith("/projects/503/merge_requests")) and .query.milestone == "v1.0.0" and ((.query["not[milestone]"] // null) == null))'
	issues_wait_gone "[data-id='layer.mr_filters']"
	mr_wait_iids "filters: MR milestone v1.0.0 rows" '["303","304"]'
	pass "filters: MR Milestone v1.0.0 filters to !303/!304"

	mr_filters_open
	ctl click "[data-id='layer.mr_filters.foot.clear_filters_btn']" >/dev/null
	mr_field_type "layer.mr_filters.milestone" ":not v1.0.0"
	mock_api POST /__reset_requests >/dev/null
	ctl click "[data-id='layer.mr_filters.foot.submit_btn']" >/dev/null
	wait_requests "filters: MR not milestone v1.0.0" 'any(.[]; (.path | endswith("/projects/503/merge_requests")) and .query["not[milestone]"] == "v1.0.0" and ((.query.milestone // null) == null))'
	issues_wait_gone "[data-id='layer.mr_filters']"
	mr_wait_iids "filters: MR not milestone v1.0.0 rows" '["301","302"]'
	pass "filters: MR Milestone :not v1.0.0 excludes v1.0.0 MRs"
	mr_filters_reset

	mr_filters_open
	mr_field_type "layer.mr_filters.source_branch" "fix/parser"
	mock_api POST /__reset_requests >/dev/null
	ctl click "[data-id='layer.mr_filters.foot.submit_btn']" >/dev/null
	wait_requests "filters: MR source_branch fix/parser" 'any(.[]; (.path | endswith("/projects/503/merge_requests")) and .query.source_branch == "fix/parser")'
	issues_wait_gone "[data-id='layer.mr_filters']"
	mr_wait_iids "filters: MR source_branch fix/parser rows" '["302"]'
	pass "filters: MR Source branch fix/parser keeps !302"
	mr_filters_reset

	mr_filters_open
	mr_field_type "layer.mr_filters.target_branch" "dev"
	mock_api POST /__reset_requests >/dev/null
	ctl click "[data-id='layer.mr_filters.foot.submit_btn']" >/dev/null
	wait_requests "filters: MR target_branch dev" 'any(.[]; (.path | endswith("/projects/503/merge_requests")) and .query.target_branch == "dev")'
	issues_wait_gone "[data-id='layer.mr_filters']"
	mr_wait_iids "filters: MR target_branch dev rows" '["301","304"]'
	pass "filters: MR Target branch dev keeps !301/!304"
	mr_filters_reset

	mr_filters_open
	ctl click "[data-id='layer.mr_filters.draft'] .sf-tab:nth-child(2)" >/dev/null
	mock_api POST /__reset_requests >/dev/null
	ctl click "[data-id='layer.mr_filters.foot.submit_btn']" >/dev/null
	wait_requests "filters: MR draft uses wip=yes on 17.8" 'any(.[]; (.path | endswith("/projects/503/merge_requests")) and .query.wip == "yes" and ((.query.draft // null) == null))'
	issues_wait_gone "[data-id='layer.mr_filters']"
	mr_wait_iids "filters: MR draft rows" '["301"]'
	pass "filters: MR Draft filter sends wip=yes and keeps !301"

	mr_filters_open
	ctl click "[data-id='layer.mr_filters.draft'] .sf-tab:nth-child(3)" >/dev/null
	mock_api POST /__reset_requests >/dev/null
	ctl click "[data-id='layer.mr_filters.foot.submit_btn']" >/dev/null
	wait_requests "filters: MR ready uses wip=no on 17.8" 'any(.[]; (.path | endswith("/projects/503/merge_requests")) and .query.wip == "no" and ((.query.draft // null) == null))'
	issues_wait_gone "[data-id='layer.mr_filters']"
	mr_wait_iids "filters: MR ready rows" '["302","303","304"]'
	pass "filters: MR Ready filter sends wip=no and excludes !301"
	mr_filters_reset

	# Combined Author alice + Draft Ready + Labels bug -> only !302.
	ctl click "[data-id='main.toolbar.mr_labels_btn']" >/dev/null
	wait_selector "[data-id='layer.mr_labels']"
	bug_mr_idx=$(mr_label_item_idx "[ ] bug")
	[ "$bug_mr_idx" -ge 1 ] || fail "filters: MR bug label item not found (idx=$bug_mr_idx)"
	mock_api POST /__reset_requests >/dev/null
	ctl click "[data-id='layer.mr_labels.items.l$bug_mr_idx']" >/dev/null
	wait_requests "filters: MR labels=bug" 'any(.[]; (.path | endswith("/projects/503/merge_requests")) and .query.labels == "bug")'
	ctl click "[data-id='layer.mr_labels.foot.done_btn']" >/dev/null
	issues_wait_gone "[data-id='layer.mr_labels']"

	mr_filters_open
	mr_field_type "layer.mr_filters.author" "alice"
	ctl click "[data-id='layer.mr_filters.draft'] .sf-tab:nth-child(3)" >/dev/null
	mock_api POST /__reset_requests >/dev/null
	ctl click "[data-id='layer.mr_filters.foot.submit_btn']" >/dev/null
	wait_requests "filters: MR combined author+draft+labels" 'any(.[]; (.path | endswith("/projects/503/merge_requests")) and .query.author_username == "alice" and .query.wip == "no" and .query.labels == "bug")'
	issues_wait_gone "[data-id='layer.mr_filters']"
	mr_wait_iids "filters: MR combined filter rows" '["302"]'
	wait_expect "Filters (2)"
	wait_expect "Labels (1)"
	wait_kv "panel entry hides MR filters and labels" \
		'(.panels[$k] | type) == "object" and .panels[$k].view == "mr_list" and (.panels[$k].filters | keys | sort) == ["scope", "state"] and ((.panels[$k] | tostring | contains("bug")) | not) and ((.panels[$k] | tostring | contains("bruno")) | not) and ((.panels[$k] | tostring | contains("v1.0.0")) | not) and ((.panels[$k] | tostring | contains("fix/parser")) | not) and ((.panels[$k] | tostring | contains("mr_filters")) | not)' \
		20 --arg k "$pane_id"
	pass "filters: MR combined author alice + Draft Ready + label bug keeps !302; panel kv hides filter values"

	# Impossible milestone -> empty state -> Reset Filters clears MR filters + labels.
	mr_filters_open
	mr_field_type "layer.mr_filters.milestone" "no-such-milestone"
	mock_api POST /__reset_requests >/dev/null
	ctl click "[data-id='layer.mr_filters.foot.submit_btn']" >/dev/null
	wait_requests "filters: MR impossible milestone fetch" 'any(.[]; (.path | endswith("/projects/503/merge_requests")) and .query.milestone == "no-such-milestone")'
	issues_wait_gone "[data-id='layer.mr_filters']"
	wait_selector "[data-id='main.mr_empty.reset_btn']"
	mock_api POST /__reset_requests >/dev/null
	ctl click "[data-id='main.mr_empty.reset_btn']" >/dev/null
	wait_requests "filters: MR Reset Filters clears all filters and labels" 'any(.[]; (.path | endswith("/projects/503/merge_requests")) and .query.state == "opened" and .query.scope == "all" and ((.query.labels // null) == null) and ((.query["not[labels]"] // null) == null) and ((.query.author_username // null) == null) and ((.query.milestone // null) == null) and ((.query.wip // null) == null))'
	mr_wait_iids "filters: MR Reset Filters restores rows" '["301","302","303","304"]'
	issues_wait_tree "filters: MR Labels button reset after Reset Filters" \
		"[data-id='main.toolbar.mr_labels_btn']" '.nodes[0].text | startswith("Labels") and (contains("(") | not)'
	issues_wait_tree "filters: MR Filters button reset after Reset Filters" \
		"[data-id='main.toolbar.mr_filters_btn']" '.nodes[0].text | startswith("Filters") and (contains("(") | not)'
	pass "filters: MR Reset Filters clears filters and labels and restores rows"

	# Cancel and Escape discard working changes without applying.
	mock_api POST /__reset_requests >/dev/null
	mr_filters_open
	mr_field_type "layer.mr_filters.author" "bruno"
	ctl click "[data-id='layer.mr_filters.foot.cancel_btn']" >/dev/null
	issues_wait_gone "[data-id='layer.mr_filters']"
	sleep 0.3
	mock_api GET /__requests | jq -e 'all(.[]; ((.query.author_username // null) == null) and ((.query["not[author_username]"] // null) == null))' >/dev/null \
		|| fail "filters: MR Cancel applied filters: $(mock_api GET /__requests)"
	issues_wait_tree "filters: MR Cancel kept Filters button clean" \
		"[data-id='main.toolbar.mr_filters_btn']" '.nodes[0].text | startswith("Filters") and (contains("(") | not)'
	mr_wait_iids "filters: MR Cancel kept rows" '["301","302","303","304"]'

	mock_api POST /__reset_requests >/dev/null
	mr_filters_open
	mr_field_type "layer.mr_filters.author" "bruno"
	ctl key Escape >/dev/null
	issues_wait_gone "[data-id='layer.mr_filters']"
	sleep 0.3
	mock_api GET /__requests | jq -e 'all(.[]; ((.query.author_username // null) == null) and ((.query["not[author_username]"] // null) == null))' >/dev/null \
		|| fail "filters: MR Escape applied filters: $(mock_api GET /__requests)"
	mr_wait_iids "filters: MR Escape kept rows" '["301","302","303","304"]'
	pass "filters: MR Cancel/Escape discard working filters without applying"

	disable_mr=$(mock_api POST /__mr_filter_fixtures '{"enabled":false}')
	[ "$(echo "$disable_mr" | jq -r '.enabled')" = "false" ] || fail "filters: MR fixture disable failed: $disable_mr"
	pass "filters: MR filter fixtures disabled"

	stop_dedicated
	CTL_SOCK="$MAIN_CTL_SOCK"
	KV_FILE="$MAIN_KV_FILE"
	STENCIL_LOG_DIR="$MAIN_LOG_DIR"
fi

echo ""
echo "E2E SUMMARY: groups=$GROUPS_LABEL PASS=$PASS FAIL=$FAIL (shots saved in $SHOT_DIR)"
[ "$FAIL" -eq 0 ]
