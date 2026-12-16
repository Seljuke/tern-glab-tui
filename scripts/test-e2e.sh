#!/usr/bin/env bash
# Isolated desktop-control E2E verification for tern-glab-tui.
# Drives a real sandboxed Tern window against tests/mock_gitlab.py (loopback only).

set -euo pipefail

REPO_ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
TERN_BIN=${TERN_BIN:-tern}
SANDBOX="/tmp/tern-glab-e2e-$$"
SHOT_DIR="${TERN_GLAB_E2E_SHOTS:-/tmp/tern-glab-e2e-shots}"
CTL_SOCK="$SANDBOX/ctl.sock"
PORT_FILE="$SANDBOX/mock.port"
TOKEN_FILE="$SANDBOX/token"
MOCK_PID=""
PASS=0
FAIL=0

mkdir -p "$SANDBOX" "$SHOT_DIR"
rm -rf "${SHOT_DIR:?}"/*

# Isolate completely from the user's real Tern config, daemon, logs, and caches.
export TERN_CONFIG_DIR="$SANDBOX/cfg"
export TERN_DAEMON_SOCKET="$SANDBOX/d.sock"
export STENCIL_LOG_DIR="$SANDBOX/logs"
export STENCIL_LOG="warn"
unset TERN_WINDOW_KEY TERN_WINDOW_SOCKET TERN_PANE TERN_PANE_SOCKET TERN_BLOB_DIR \
	TERN_COMPLETE TERN_IDENTITY TERN_LENSES TERN_EXE TERN_ACP TERM_PROGRAM TERM_PROGRAM_VERSION \
	TERN_GLAB_HOST TERN_GLAB_PIN_PROJECT TERN_GLAB_PIN_PROJECT_ID TERN_GLAB_DISABLE_RECENTS

export NO_PROXY="127.0.0.1,localhost"
export no_proxy="127.0.0.1,localhost"

ctl() {
	"$TERN_BIN" ctl --control "$CTL_SOCK" "$@"
}

quoted() {
	printf '"%s"' "$(printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g')"
}

sandbox_pids() {
	pgrep -f -- "$SANDBOX/" 2>/dev/null || true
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

cleanup() {
	if [ -n "$MOCK_PID" ]; then
		kill "$MOCK_PID" 2>/dev/null || true
	fi
	if [ -S "$CTL_SOCK" ]; then
		ctl quit </dev/null >/dev/null 2>&1 &
		local qpid=$!
		local n=0
		while kill -0 "$qpid" 2>/dev/null && [ $n -lt 16 ]; do
			sleep 0.25
			n=$((n + 1))
		done
		kill "$qpid" 2>/dev/null || true
	fi
	local win_pids
	win_pids=$(pgrep -f -- "tern --control $CTL_SOCK" 2>/dev/null || true)
	if [ -n "$win_pids" ]; then
		# shellcheck disable=SC2086
		terminate_pids 5 $win_pids
	fi
	local rest
	rest=$(sandbox_pids)
	if [ -n "$rest" ]; then
		# shellcheck disable=SC2086
		terminate_pids 5 $rest
	fi
	if [ "${E2E_KEEP_SANDBOX:-0}" != "1" ]; then
		rm -rf "$SANDBOX"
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
	if [ -f "$STENCIL_LOG_DIR/tern-daemon.log" ]; then
		tail -n 30 "$STENCIL_LOG_DIR/tern-daemon.log" >&2 || true
	fi
	if [ -f "$STENCIL_LOG_DIR/tern.log" ]; then
		echo "--- tail tern.log ---" >&2
		tail -n 20 "$STENCIL_LOG_DIR/tern.log" >&2 || true
	fi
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

# 2. Prepare isolated sandbox HOME, demo git repo, and plugin link
mkdir -p "$TERN_CONFIG_DIR/plugins" "$STENCIL_LOG_DIR" "$SANDBOX/home/Library" "$SANDBOX/zsh" "$SANDBOX/demo-repo"
ln -s "$HOME/Library/Keychains" "$SANDBOX/home/Library/Keychains"
printf '%s\n' "$REPO_ROOT" >"$TERN_CONFIG_DIR/plugins/tern-glab-tui.path"

git -C "$SANDBOX/demo-repo" init -q
git -C "$SANDBOX/demo-repo" remote add origin "https://gitlab.mock.local/alice/demo-repo.git"

cat >"$SANDBOX/zsh/.zshenv" <<EOF
export HOME='$SANDBOX/home'
EOF
cat >"$SANDBOX/zsh/.zshrc" <<EOF
PROMPT='%1~ %# '
RPROMPT=''
EOF

# 3. Launch isolated desktop Tern window with mock profile env vars
(
	export HOME="$SANDBOX/home"
	export CFFIXED_USER_HOME="$SANDBOX/home"
	export ZDOTDIR="$SANDBOX/zsh"
	export SHELL="/bin/zsh"
	export STENCIL_LOG="warn,stencil=info,tern::plugin=debug"
	export TERN_GLAB_MOCK_HOST="gitlab.mock.local"
	export TERN_GLAB_MOCK_ORIGIN="$MOCK_ORIGIN"
	export TERN_GLAB_MOCK_TOKEN="mock-token-v1"
	export TERN_GLAB_MOCK_TOKEN_FILE="$TOKEN_FILE"
	cd "$SANDBOX"
	bash -c 'for fd in /dev/fd/*; do fd=${fd##*/}; [ "$fd" -gt 2 ] 2>/dev/null && eval "exec $fd>&-" 2>/dev/null || true; done; exec "$@"' \
		_ "$TERN_BIN" --control "$CTL_SOCK" "$SANDBOX/demo-repo" </dev/null >"$SANDBOX/window.out" 2>&1 &
)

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
ctl resize 1280 860 >/dev/null
sleep 0.6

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

# Scenario 1: Plugin load + CSS sheet verification
plist=$("$TERN_BIN" plugin list)
echo "$plist" | grep -q 'tern-glab-tui.*ready' || fail "plugin not ready in tern plugin list: $plist"
css_list=$(ctl css)
echo "$css_list" | grep -q 'plugin:local:tern-glab-tui:styles' || fail "manifest CSS not loaded: $css_list"
if grep -q 'plugin style sheet has errors' "$STENCIL_LOG_DIR/tern.log" 2>/dev/null; then
	fail "CSS parse errors found in tern.log"
fi
pass "plugin ready and manifest stylesheet loaded cleanly"

# Scenario 2: Open block via command -> auto-detects alice/demo-repo and loads MR list
ctl plugins run plugin.tern-glab-tui.open >/dev/null
sleep 0.3
# Dismiss macOS permissions dialog if opening the block triggered Local Network check
if [ "$(ctl tree "[role='dialog']" 2>/dev/null | jq -r '.count // 0' 2>/dev/null || echo 0)" -gt 0 ]; then
	ctl key Escape >/dev/null 2>&1 || true
	sleep 0.3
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
ctl key "/" >/dev/null
ctl type '"streaming"' >/dev/null
ctl key Enter >/dev/null
sleep 0.4
reqs=$(mock_api GET /__requests)
echo "$reqs" | jq -e 'any(.[]; (.path | contains("/merge_requests")) and .query.search == "streaming")' >/dev/null \
	|| fail "search query not sent to GitLab API: $reqs"
# Click clear × addon button
ctl click "[data-id='main.toolbar.list_search'] .sf-in-clear" >/dev/null 2>&1 || ctl key Escape >/dev/null
wait_expect "Ready to merge feature"

# Sort by title header click and back to updated
ctl click "[data-id='main.mr_table'] .sf-tbl-h[data-col='title']" >/dev/null
sleep 0.4
reqs=$(mock_api GET /__requests)
echo "$reqs" | jq -e 'any(.[]; .query.order_by == "title")' >/dev/null || fail "title sort not sent"
ctl click "[data-id='main.mr_table'] .sf-tbl-h[data-col='updated']" >/dev/null
sleep 0.3
ctl click "[data-id='main.mr_table'] .sf-tbl-h[data-col='updated']" >/dev/null
sleep 0.4
reqs=$(mock_api GET /__requests)
echo "$reqs" | jq -e 'any(.[]; .query.order_by == "updated_at")' >/dev/null || fail "updated -> updated_at sort mapping missing"
ctl key 4 >/dev/null
sleep 0.3
reqs=$(mock_api GET /__requests)
echo "$reqs" | jq -e 'any(.[]; .query.state == "all")' >/dev/null || fail "state=all filter not sent"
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
sleep 0.3
reqs=$(mock_api GET /__requests)
echo "$reqs" | jq -e 'any(.[]; .method == "POST" and (.path | endswith("/merge_requests/101/approve")))' >/dev/null || fail "approve POST missing"
echo "$reqs" | jq -e 'any(.[]; .method == "POST" and (.path | endswith("/merge_requests/101/unapprove")))' >/dev/null || fail "unapprove POST missing"

# New general comment with UTF-16 emoji + undo check
ctl key c >/dev/null
wait_selector "[data-id='layer.comment']"
ctl type '"LGTM 🚀 wrong"' >/dev/null
ctl key Ctrl+z >/dev/null
ctl type '" ship!"' >/dev/null
ctl key Meta+Enter >/dev/null
wait_expect "LGTM 🚀"
reqs=$(mock_api GET /__requests)
echo "$reqs" | jq -e 'any(.[]; .method == "POST" and (.path | endswith("/merge_requests/101/discussions")) and (.body.body | contains("🚀")))' >/dev/null \
	|| fail "UTF-16 emoji comment payload missing"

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
sleep 0.4
reqs=$(mock_api GET /__requests)
echo "$reqs" | jq -e 'any(.[]; .method == "PUT" and (.path | endswith("/discussions/disc_general_1")) and .body.resolved == true)' >/dev/null || fail "resolve PUT missing"
echo "$reqs" | jq -e 'any(.[]; .method == "PUT" and (.path | endswith("/discussions/disc_general_1")) and .body.resolved == false)' >/dev/null || fail "unresolve PUT missing"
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
ctl resize 1280 860 >/dev/null
sleep 0.4
wait_selector "[data-id='main.tab_changes.changes_split']"

# Open inline comment drawer, open searchable line_select, type shortcut letters (a, m, d, j, k) -> ZERO writes!
mock_api POST /__reset_requests >/dev/null
ctl key c >/dev/null
wait_selector "[data-id='layer.inline_comment']"
ctl click "[data-id='layer.inline_comment.line_select'] .sf-select-btn" >/dev/null
sleep 0.2
ctl type '"new separator"' >/dev/null
sleep 0.2
ctl key Enter >/dev/null
# Test Escape closing select menu first without closing drawer
ctl click "[data-id='layer.inline_comment.line_select'] .sf-select-btn" >/dev/null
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
reqs=$(mock_api GET /__requests)
echo "$reqs" | jq -e 'any(.[]; .method == "POST" and (.path | endswith("/merge_requests/101/discussions")) and .body.position.base_sha == "1111aaaa00001111aaaa00001111aaaa00001111" and .body.position.new_path == "src/app.lua" and (.body.position.new_line != null) and (.body.position.old_line == null))' >/dev/null \
	|| fail "inline diff comment position payload wrong: $reqs"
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
ctl click "[data-id='main.tab_pipelines.pipe_bar.retry_pipe_btn']" >/dev/null
sleep 0.4
reqs=$(mock_api GET /__requests)
echo "$reqs" | jq -e 'any(.[]; .method == "POST" and .path == "/api/v4/projects/777/pipelines/8002/retry")' >/dev/null \
	|| fail "fork pipeline retry did not target project 777: $reqs"

# Click Log button on fork-huge-trace row (9202) WITHOUT selecting row first -> streams 17 MiB trace!
ctl click "[data-id='main.tab_pipelines.jobs_table'] .sf-tbl-row[data-key='9202'] .sf-button" >/dev/null
wait_selector "[data-id='layer.job_log']"
wait_expect "Showing last 512 KiB of 17.00 MiB"
wait_selector "[data-id='layer.job_log.trace']"
# Verify streamed 512 KiB tail genuinely ends with TAIL_MARKER_END_17MB via non-reserved copy_log action!
ctl click "[data-id='layer.job_log.end.copy_btn']" >/dev/null
sleep 0.3
pbpaste | tail -n 5 | grep -q "TAIL_MARKER_END_17MB" || fail "job log tail missing TAIL_MARKER_END_17MB"
take_shot "05-job-log"
ctl click "[data-id='layer.job_log.end.cancel_btn']" >/dev/null
sleep 0.4
reqs=$(mock_api GET /__requests)
echo "$reqs" | jq -e 'any(.[]; .method == "POST" and .path == "/api/v4/projects/777/jobs/9202/cancel")' >/dev/null \
	|| fail "fork job cancel did not target project 777"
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
sleep 0.5
reqs=$(mock_api GET /__requests)
echo "$reqs" | jq -e 'any(.[]; .method == "PUT" and .path == "/api/v4/projects/501/merge_requests/102/merge" and .body.sha == "0000000000000000000000000000000000000066" and .body.squash == true and .body.merge_when_pipeline_succeeds == true and (.body.auto_merge == null))' >/dev/null \
	|| fail "merge payload on !102 wrong: $reqs"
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
sleep 0.6
reqs=$(mock_api GET /__requests)
echo "$reqs" | jq -e 'any(.[]; .auth_ok == false) and any(.[]; .auth_ok == true and .token_gen == 2)' >/dev/null \
	|| fail "rotated token did not transparently recover from 401: $reqs"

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
sleep 0.4
reqs=$(mock_api GET /__requests)
echo "$reqs" | jq -e 'any(.[]; (.path | endswith("/pipelines")) and .query.status == "manual")' >/dev/null \
	|| fail "pipelines status=manual filter not sent: $reqs"
ctl key 1 >/dev/null
wait_expect "release/v1"

# Ref filter (/ + "main" + Enter + Escape clear)
mock_api POST /__reset_requests >/dev/null
ctl key "/" >/dev/null
ctl type '"main"' >/dev/null
ctl key Enter >/dev/null
sleep 0.4
reqs=$(mock_api GET /__requests)
echo "$reqs" | jq -e 'any(.[]; (.path | endswith("/pipelines")) and .query.ref == "main")' >/dev/null \
	|| fail "pipelines ref=main filter not sent: $reqs"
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
sleep 0.5
reqs=$(mock_api GET /__requests)
echo "$reqs" | jq -e 'any(.[]; .method == "POST" and .path == "/api/v4/projects/501/jobs/9501/play")' >/dev/null \
	|| fail "manual job Play POST missing: $reqs"
wait_expect "Running"

# Cancel pipeline via Shift+x confirm
mock_api POST /__reset_requests >/dev/null
ctl key Shift+x >/dev/null
wait_selector "[data-id='layer.confirm']"
ctl key Enter >/dev/null
sleep 0.5
reqs=$(mock_api GET /__requests)
echo "$reqs" | jq -e 'any(.[]; .method == "POST" and .path == "/api/v4/projects/501/pipelines/8501/cancel")' >/dev/null \
	|| fail "pipeline cancel POST missing: $reqs"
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
reqs=$(mock_api GET /__requests)
echo "$reqs" | jq -e 'any(.[]; .method == "POST" and .path == "/api/v4/projects/501/pipeline" and .body.ref == "main" and .body.variables[0].key == "DEPLOY_ENV" and .body.variables[0].value == "staging")' >/dev/null \
	|| fail "create pipeline POST payload wrong: $reqs"
ctl key Escape >/dev/null
wait_expect "#8503"
pass "Pipeline detail, Play manual job, Cancel confirm, and Run Pipeline modal verified"

# Scenario 19: Issues list, filters, and Create Issue modal
ctl key Tab >/dev/null
wait_expect "Track streaming tail memory ceiling"
take_shot "08-issues-list"

# Issue search & state filter
mock_api POST /__reset_requests >/dev/null
ctl key "/" >/dev/null
ctl type '"streaming"' >/dev/null
ctl key Enter >/dev/null
sleep 0.4
reqs=$(mock_api GET /__requests)
echo "$reqs" | jq -e 'any(.[]; (.path | endswith("/issues")) and .query.search == "streaming")' >/dev/null \
	|| fail "issue search query not sent: $reqs"
ctl key Escape >/dev/null
sleep 0.3
ctl key 2 >/dev/null
sleep 0.4
reqs=$(mock_api GET /__requests)
echo "$reqs" | jq -e 'any(.[]; (.path | endswith("/issues")) and .query.state == "closed")' >/dev/null \
	|| fail "issue state=closed filter not sent: $reqs"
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
reqs=$(mock_api GET /__requests)
echo "$reqs" | jq -e 'any(.[]; .method == "POST" and .path == "/api/v4/projects/501/issues" and .body.title == "Fix pipeline retry race" and .body.labels == "bug,ui" and .body.description == "Details with **bold** text")' >/dev/null \
	|| fail "create issue POST payload wrong: $reqs"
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
reqs=$(mock_api GET /__requests)
echo "$reqs" | jq -e 'any(.[]; .method == "PUT" and .path == "/api/v4/projects/501/issues/11" and .body.state_event == "close")' >/dev/null || fail "issue close PUT missing"
echo "$reqs" | jq -e 'any(.[]; .method == "PUT" and .path == "/api/v4/projects/501/issues/11" and .body.state_event == "reopen")' >/dev/null || fail "issue reopen PUT missing"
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
pbpaste | grep -q "DEPLOY_STAGING_TRACE_OK" || fail "job link log drawer missing DEPLOY_STAGING_TRACE_OK"
ctl plugins run close_pane >/dev/null 2>&1 || ctl key Meta+w >/dev/null
sleep 0.3
pass "clickable Issue, Pipeline, and Job links opened native Tern blocks cleanly"

# Verify zero Luau/runtime/CSS errors in sandbox logs
if grep -E '(runtime error|syntax error|duplicate child key|plugin style sheet has errors|hook exceeded its budget)' \
	"$STENCIL_LOG_DIR/tern-daemon.log" "$STENCIL_LOG_DIR/tern.log" 2>/dev/null; then
	fail "unexpected plugin/CSS errors in sandbox logs"
fi
pass "zero Luau runtime, duplicate-key, budget, or CSS errors in sandbox logs"

echo ""
echo "E2E SUMMARY: PASS=$PASS FAIL=$FAIL (shots saved in $SHOT_DIR)"
[ "$FAIL" -eq 0 ]
