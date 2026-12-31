# Sourced by run.sh; the only remote is a bare repository under this sandbox.
export GIT_ALLOW_PROTOCOL=file:https MANAGED_HELPER_DIR="$SANDBOX/helpers"
export MANAGED_FIXTURE_ORIGIN="$SANDBOX/origin.git" MANAGED_FIXTURE_LOG="$SANDBOX/transport"
export MANAGED_FIXTURE_URL=https://gitlab.mock.local/alice/demo-repo.git
export GIT_AUTHOR_NAME=Fixture GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=$GIT_AUTHOR_NAME GIT_COMMITTER_EMAIL=$GIT_AUTHOR_EMAIL
mkdir -p "$MANAGED_HELPER_DIR" "$SANDBOX/seed/src/sub"
install -m 755 "$ROOT/tests/managed_checkout_check/git-remote-https" "$MANAGED_HELPER_DIR/"
cp "$ROOT/tests/managed_checkout_check/plugin/cleanup.luau" "$PLUGIN/plugin/host.luau"
# Advance the shared monotonic clock at a real Git process boundary. Leave
# process spawning, timeouts, disk, KV and all launch callbacks unmodified.
cat >"$PLUGIN/plugin/lib/maintenance_clock.luau" <<'EOF'
local report = assert(tern.getenv("MANAGED_CHECKOUT_FIXTURE"))
local offset = 0
return setmetatable({
	now = function()
		if offset == 0 and tern.fs.exists(report .. "/deadline-hit") then offset = 16000 end
		return tern.now() + offset
	end,
}, { __index = tern })
EOF
for module in checkout_cleanup checkout_disposal managed_checkout; do
	{
		printf '%s\n' 'local tern = require("./maintenance_clock")'
		cat "$ROOT/plugin/lib/$module.luau"
	} >"$PLUGIN/plugin/lib/$module.luau"
done
install -m 755 "$ROOT/tests/managed_checkout_check/cleanup-case.sh" "$SANDBOX/bin/cleanup-case"
git init -qb main "$SANDBOX/seed"
printf 'tracked\n' >"$SANDBOX/seed/src/sub/file.txt"
printf 'ignored\n' >"$SANDBOX/seed/.gitignore"
git -C "$SANDBOX/seed" add .
git -C "$SANDBOX/seed" commit -qm initial
git clone -q --bare "$SANDBOX/seed" "$MANAGED_FIXTURE_ORIGIN"
cat >"$SANDBOX/bin/git" <<'EOF'
#!/bin/sh
set -eu
export GIT_EXEC_PATH="$MANAGED_HELPER_DIR"
report=$MANAGED_CHECKOUT_FIXTURE
mode=$(cat "$report/inject" 2>/dev/null || :)
if [ "$mode" = deadline ]; then
	if [ -e "$report/deadline-hit" ]; then
		: >"$report/late-git"
	else
		/usr/bin/git "$@"
		: >"$report/deadline-hit"
		exit 0
	fi
fi
case " $* " in
	*' status '*)
		if [ "$mode" = competing ] && [ ! -e "$report/entered" ]; then
			: >"$report/entered"
			until [ -e "$report/resume" ]; do sleep 0.02; done
		fi ;;
	*' rev-list --objects '*)
		case "$mode" in
			substitute|insert)
				/usr/bin/git "$@"
				if [ ! -e "$report/$mode.hit" ]; then
					root=$(cat "$report/root")
					file="$root/repo.worktrees/issue-1/src/sub/file.txt"
					if [ "$mode" = substitute ]; then
						/bin/mv "$file" "$report/original"
						cp -p "$report/original" "$file"
					else printf 'mine\n' >"$file.new"; fi
					: >"$report/$mode.hit"
				fi
				exit 0 ;;
		esac ;;
	*' worktree remove '*)
		case " $* " in *' -f '*|*' --force '*) exit 91 ;; esac
		/usr/bin/git "$@"
		printf 'remove\n' >>"$report/removals"
		if [ "$mode" = interrupted ]; then
			for removed do :; done
			printf '%s' "$removed" >"$report/removed-tree"
			exit 92
		fi
		exit 0 ;;
esac
exec /usr/bin/git "$@"
EOF
# Pause the *guarded* stream comparison, not a preflight Git command.
# A foreground lease must finish before we release the comparison.
cat >"$SANDBOX/bin/cmp" <<'EOF'
#!/bin/sh
set -eu
report=$MANAGED_CHECKOUT_FIXTURE
if [ "${2-}" = /dev/fd/3 ] && [ "$(cat "$report/inject" 2>/dev/null || :)" = guarded ] &&
   [ ! -e "$report/guarded-entered" ]; then
	: >"$report/guarded-entered"
	until [ -e "$report/guarded-resume" ]; do sleep 0.02; done
fi
exec /usr/bin/cmp "$@"
EOF
# Even a valid-looking prefix ending on a record boundary is incomplete
# if find itself failed. Do not let the final pipe consumer hide its exit.
cat >"$SANDBOX/bin/find" <<'EOF'
#!/bin/sh
set -eu
if [ -f "$MANAGED_CHECKOUT_FIXTURE/refuse-inventory" ]; then
	: >"$MANAGED_CHECKOUT_FIXTURE/find-failed"
	/usr/bin/find "$@"
	exit 1
fi
exec /usr/bin/find "$@"
EOF
# Controlled identity faults on the actual nested entry's stat batch. No
# mount, chown, second filesystem, or special permissions are needed.
cat >"$SANDBOX/bin/stat" <<'EOF'
#!/bin/bash
set -eu
report=$MANAGED_CHECKOUT_FIXTURE
# The pre-fence announcement has happened, but a foreground filesystem
# identity read may finish later than the already dispatched claim.
if [[ $MANAGED_CHECKOUT_PHASE == late && -e $report/late-entered && ${!#} == "$HOME" && $* == *'%h'* ]]; then
	until [[ -s $report/late-slot ]]; do sleep 0.02; done
fi
if [[ " $* " == *'/oversized/'* ]]; then : >"$report/oversized-stat"; fi
if [[ -s $report/identity && " $* " == *'/issue-1/src/sub/file.txt '* ]]; then
	mode=$(<"$report/identity")
	args=()
	for arg do
		case $mode:$arg in
			device:*%d*) arg=${arg//%d/18446744073709551615} ;;
			owner:*%u*) arg=${arg//%u/18446744073709551615} ;;
			mount:*%m*) arg=${arg//%m/\/fixture-mount} ;;
			*) args+=("$arg"); continue ;;
		esac
		: >"$report/$mode.hit"
		args+=("$arg")
	done
	exec /usr/bin/stat "${args[@]}"
fi
exec /usr/bin/stat "$@"
EOF
cat >"$SANDBOX/bin/mv" <<'EOF'
#!/bin/sh
set -eu
if [ "$1" = --no-copy ] && [ "$MANAGED_CHECKOUT_PHASE" = quarantine ]; then
	/bin/mv "$@"
	for dest do :; done
	case "$dest" in "$HOME"/.tern-glab/control/prune.*/unit) ;; *) exit 93 ;; esac
	# A successful rename is not authorization for the tree now at its
	# destination. Change both inode and contents before returning success.
	file=$dest/repo/src/sub/file.txt
	/bin/mv "$file" "$MANAGED_CHECKOUT_FIXTURE/prior-file"
	printf 'foreign\n' >"$file"
	printf '%s' "$dest" >"$MANAGED_CHECKOUT_FIXTURE/quarantine"
	exit 0
fi
exec /bin/mv "$@"
EOF
chmod +x "$SANDBOX/bin/"{git,stat,mv,cmp,find}
