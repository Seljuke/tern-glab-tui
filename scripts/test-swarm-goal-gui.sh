#!/usr/bin/env bash
# Real Linux desktop on a private virtual output. No external browser/agent.
set -euo pipefail
umask 077
# Do not echo preflight paths, subprocess arguments or a Python traceback.
# Product diagnostics are exported separately from the disposable desktop.
exec 3>&2 2>/dev/null
box= runtime= supervisor=
remove_case() {
	if [[ -n $box || -n $runtime ]]; then
		cd "$root"
		rm -rf -- "$box" "$runtime"
		[[ ! -e $box && ! -e $runtime ]] || exit 1
		box= runtime=
		echo '{"removed": true}'
	fi
}
finish() {
	local status=$?
	trap '' INT TERM
	if [[ -n $supervisor ]]; then
		kill -TERM "$supervisor" || :
		wait "$supervisor" || :
	fi
	remove_case
	if ((status != 0)); then echo "Private desktop check failed ($status)" >&3; fi
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
root=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
source_dir=${SWARM_GUI_PACKAGE:-$root}
fixture=$root/tests/swarm_goal_gui
tern=$(command -v "${TERN_BIN:-tern}") || { echo 'Tern required' >&3; exit 2; }
bun=$(command -v "${BUN_BIN:-bun}") || { echo 'Bun required by the fixture' >&3; exit 2; }
[[ -f ${SWARM_TEST_ZOD:-} ]] || { echo 'Set SWARM_TEST_ZOD to an isolated SDK schema module' >&3; exit 2; }
evidence=${SWARM_GUI_EVIDENCE:-}
if [[ -n $evidence ]]; then
	[[ $evidence == /* && $evidence == "$(realpath -m -- "$evidence")" ]] || exit 2
	mkdir -p "$evidence"
	[[ -O $evidence && $(stat -c '%a' "$evidence") == 700 ]] || exit 2
fi
if [[ ${SWARM_GUI_CASE:-} == interrupt ]]; then
	exec env -i PATH=/usr/bin:/bin TMPDIR=/var/tmp TERN_BIN="$tern" BUN_BIN="$bun" \
		SWARM_TEST_ZOD="$SWARM_TEST_ZOD" SWARM_GUI_EVIDENCE="$evidence" SWARM_GUI_PACKAGE="$source_dir" \
		TERN_GLAB_DISABLE_OMP_SWARM_INSTALL=1 \
		python3 -I "$fixture/interrupt.py" "$root/scripts/test-swarm-goal-gui.sh"
fi
case ${SWARM_GUI_CASE:-all} in
	all) cases=(one six eight reload hot-reload managed-resume recovery twentyfour reduced standalone standalone-external chat panel-close panel-reused unavailable late-loading late-origin resolved) ;;
	one|six|eight|reload|hot-reload|managed-resume|recovery|twentyfour|controls|reduced|standalone|standalone-external|chat|panel-close|panel-reused|unavailable|late-loading|late-origin|resolved) cases=("$SWARM_GUI_CASE") ;;
	*) exit 2 ;;
esac
run_case() {
local case_name=$1 status=0 interrupted=0 pin_id=501
box=$(mktemp -d /var/tmp/goal.XXXXXXXX)
# WebKitGTK's bwrap creates /var/tmp as a symlink; the bind-mounted
# private bus and compositor must be outside that subtree. Prefer
# /dev/shm: /tmp can accept mktemp but reject the daemon's files (EDQUOT).
runtime=$(mktemp -d /dev/shm/goal.XXXXXXXX || mktemp -d /tmp/goal.XXXXXXXX)
mkdir -p "$box"/{home,cache,config/glab-cli,data,state,tmp,cfg/plugins,logs,shell,bin,package/omp/swarm/viewer/dist}
chmod 700 "$runtime"
cp -R "$source_dir/plugin" "$box/package/"
cat "$source_dir/plugin.toml" "$fixture/plugin.toml" >"$box/package/plugin.toml"
for half in host window; do cat "$fixture/plugin/$half.luau" >>"$box/package/plugin/$half.luau"; done
cp "$source_dir/omp/swarm/index.ts" "$box/package/omp/swarm/"
cp -R "$source_dir/omp/swarm/logic" "$box/package/omp/swarm/"
cp "$source_dir"/omp/swarm/viewer/dist/{index.html,app.js,app.css,a73bd4e1.mjs} "$box/package/omp/swarm/viewer/dist/"
if [[ $case_name == chat ]]; then
	# A normal local agent starts a standalone /swarm chat. Tern itself must
	# create its plugin data directory under this isolated TERN_CONFIG_DIR.
	touch "$box/chat-case"
elif [[ $case_name == managed-resume ]]; then
	# Old managed leases identify a project by host and path, not numeric ID.
	pin_id=
	touch "$box/managed-resume"
elif [[ $case_name == unavailable ]]; then
	# Remove a runtime prerequisite from this disposable copy, before Tern
	# loads the plugin (never change a live installation or the source).
	rm "$box/package/omp/swarm/viewer/dist/a73bd4e1.mjs"
elif [[ $case_name == reduced ]]; then
	# The GTK Wayland backend reads this through GSettings. Use only
	# our private keyfile, never the user's dconf daemon or its defaults.
	mkdir -p "$box/config/glib-2.0/settings"
	printf '[org/gnome/desktop/interface]\nenable-animations=false\n' >"$box/config/glib-2.0/settings/keyfile"
	for gtk in gtk-3.0 gtk-4.0; do
		mkdir -p "$box/config/$gtk"
		printf '[Settings]\ngtk-enable-animations=false\n' >"$box/config/$gtk/settings.ini"
	done
fi
cp "$fixture/fixture.ts" "$box/fixture.test.ts"
printf %s "$SWARM_TEST_ZOD" >"$box/schema"
printf '%s\n' "$box/package" >"$box/cfg/plugins/tern-glab-tui.path"
case $case_name in
	eight|recovery|standalone-external|panel-*) printf '{"agent_command":"%s/bin/omp","link_target":"Browser"}\n' "$box" ;;
	*) printf '{"agent_command":"%s/bin/omp"}\n' "$box" ;;
esac >"$box/cfg/settings.json"
ln -s "$tern" "$box/bin/tern"
ln -s "$bun" "$box/bin/bun"
printf 'hosts:\n  gitlab.invalid:\n    api_protocol: https\n' >"$box/config/glab-cli/config.yml"
cat >"$box/shell/bash" <<EOF
#!/bin/sh
export HOME='$box/home' PATH='$box/bin:/usr/bin:/bin'
exec /bin/bash --noprofile --norc "\$@"
EOF
cat >"$box/bin/omp" <<'EOF'
#!/bin/bash
set -eu
if [[ ${1:-} == --version ]]; then echo 19.8.15; exit; fi
box=${0%/bin/omp}
stty -echo -icanon min 0 time 1
printf 'Swarm\r\n'
# Pass only the typed flags to the fake SDK. Tern's normal CLI input and
# any prompt arguments never enter a log, actor command or screenshot.
while (($#)); do
	case $1 in
		--swarm-triaged) printf '%s\n' "$1" >>"$box/flags" ;;
		--swarm-*|--extension) printf '%s\n' "$1" "$2" >>"$box/flags"; shift ;;
	esac
	shift
done
export HOME="$box/home" TMPDIR="$box/tmp" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_ALLOW_PROTOCOL=file GIT_TERMINAL_PROMPT=0
export BUN_CONFIG_NO_INSTALL=1
# FD 3 is this disposable agent's terminal. Only the explicit user-input
# checkpoint reads it; keep it out of the runner's stdin and output.
exec "$box/bin/bun" test --timeout 240000 "$box/fixture.test.ts" 3<&0 </dev/null >/dev/null 2>&1
EOF
chmod 700 "$box/shell/bash" "$box/bin/omp"
# A session bus with no system service directories: no activation of desktop
# portals, login keyrings or other agents from the workstation installation.
cat >"$box/session.conf" <<EOF
<busconfig>
  <type>session</type>
  <listen>unix:path=$runtime/dbus</listen>
  <auth>EXTERNAL</auth>
  <policy context="default">
    <allow user="*"/><allow send_destination="*"/><allow receive_sender="*"/><allow own="*"/>
  </policy>
</busconfig>
EOF
cd "$box"
# Defer only across fork + PID assignment, so an interrupt in this gap
# cannot strand a just-started private child outside the EXIT trap.
trap 'interrupted=130' INT
trap 'interrupted=143' TERM
env -i PATH="$box/bin:/usr/bin:/bin" HOME="$box/home" SHELL="$box/shell/bash" LANG=C.UTF-8 \
	XDG_RUNTIME_DIR="$runtime" XDG_DATA_HOME="$box/data" XDG_STATE_HOME="$box/state" TMPDIR="$box/tmp" \
	XDG_CONFIG_HOME="$box/config" XDG_CACHE_HOME="$box/cache" XDG_SESSION_TYPE=wayland GDK_BACKEND=wayland \
	DBUS_SYSTEM_BUS_ADDRESS="unix:path=$runtime/no-system" DBUS_SESSION_BUS_ADDRESS="unix:path=$runtime/dbus" \
	GSETTINGS_BACKEND=keyfile NO_AT_BRIDGE=1 \
	LIBGL_ALWAYS_SOFTWARE=1 WEBKIT_DISABLE_DMABUF_RENDERER=1 \
	TERN_CONFIG_DIR="$box/cfg" TERN_DAEMON_SOCKET="$runtime/daemon" STENCIL_LOG_DIR="$box/logs" \
	TERN_GLAB_PIN_PROJECT=demo/fluxo TERN_GLAB_PIN_PROJECT_ID="$pin_id" TERN_GLAB_DISABLE_OMP_SWARM_INSTALL=1 GOAL_BOX="$box" SWARM_GUI_FRAMES="${SWARM_GUI_FRAMES:-0}" \
	GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_ALLOW_PROTOCOL=file GIT_TERMINAL_PROMPT=0 \
	python3 -B "$fixture/desktop.py" "${evidence:-$box}/$case_name" "$case_name" 3>&- &
# Wait on the subreaper directly: Bash can run traps during a wait builtin,
# but not while a foreground intermediary still owns the desktop.
supervisor=$!
trap 'exit 130' INT
trap 'exit 143' TERM
if ((interrupted)); then exit "$interrupted"; fi
wait "$supervisor" || status=$?
supervisor=
remove_case
return "$status"
}
for variant in "${cases[@]}"; do run_case "$variant"; done
if [[ ${SWARM_GUI_CASE:-all} == all ]]; then echo 'PASS swarm-goal-gui'; fi
