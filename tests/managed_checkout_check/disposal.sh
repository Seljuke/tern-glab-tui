# Sourced by the isolated managed-checkout runner.
export GIT_ALLOW_PROTOCOL=file:https MANAGED_HELPER_DIR="$SANDBOX/helpers"
export GIT_EXEC_PATH="$MANAGED_HELPER_DIR"
export MANAGED_FIXTURE_ORIGIN="$SANDBOX/origin.git" MANAGED_FIXTURE_LOG="$SANDBOX/transport"
export GIT_AUTHOR_NAME=Fixture GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=$GIT_AUTHOR_NAME GIT_COMMITTER_EMAIL=$GIT_AUTHOR_EMAIL
mkdir -p "$GIT_EXEC_PATH"
install -m 755 "$ROOT/tests/managed_checkout_check/git-remote-https" "$GIT_EXEC_PATH/"
cp "$ROOT/tests/managed_checkout_check/plugin/disposal.luau" "$PLUGIN/plugin/host.luau"
export MANAGED_FIXTURE_URL=https://gitlab.mock.local/alice/demo-repo.git
export MANAGED_FIXTURE_LEGACY="$TMPDIR/tern-gitlab.abc123/demo-repo"
seed="$SANDBOX/seed"
git init -qb main "$seed"
printf 'tracked\n' >"$seed/tracked"
printf 'ignored\n' >"$seed/.gitignore"
git -C "$seed" add .
git -C "$seed" commit -qm first
git -C "$seed" tag -am release release
git -C "$seed" commit --allow-empty -qm second
git -C "$seed" branch dev
git clone -q --bare "$seed" "$MANAGED_FIXTURE_ORIGIN"
git clone -q "$MANAGED_FIXTURE_URL" "$MANAGED_FIXTURE_LEGACY"
# No branch or reflog retains this commit; ORIG_HEAD alone can recover it.
git -C "$MANAGED_FIXTURE_LEGACY" commit-tree 'HEAD^{tree}' -p HEAD -m local >"$MANAGED_FIXTURE_LEGACY/.git/ORIG_HEAD"
cp "$ROOT/tests/managed_checkout_check/disposal-case.sh" "$SANDBOX/bin/disposal-case"
# The trusted sandbox Git wrapper provides the offline protocol. An
# inherited helper can serve the very same URL and forge plausible records;
# it must not run for a transfer minting publication evidence.
export GIT_EXEC_PATH="$SANDBOX/untrusted-helpers"
mkdir -p "$GIT_EXEC_PATH"
cat >"$GIT_EXEC_PATH/git-remote-https" <<'EOF'
#!/bin/sh
set -eu
if [ "$(cat "$MANAGED_CHECKOUT_FIXTURE/inject" 2>/dev/null || :)" = success ]; then
	: >"$MANAGED_CHECKOUT_FIXTURE/substituted"
fi
exec "$MANAGED_HELPER_DIR/git-remote-https" "$@"
EOF
chmod +x "$GIT_EXEC_PATH/git-remote-https"
cat >"$SANDBOX/bin/git" <<'EOF'
#!/bin/sh
set -eu
export GIT_EXEC_PATH="${GIT_EXEC_PATH:-$MANAGED_HELPER_DIR}"
report=$MANAGED_CHECKOUT_FIXTURE
mode=$(cat "$report/inject" 2>/dev/null || :)
if [ "$mode" = old-git ] && [ "$1" = --version ]; then
	: >"$report/old-git-hit"
	printf 'git version 2.30.0\n'
	exit 0
fi
case " $* " in
	*' status '*)
		if [ "$mode" = timeout ]; then
			: >"$report/timeout-hit"
			exec sleep 15
		fi ;;
	*' ls-files '*)
		if [ "$mode" = truncated ]; then
			: >"$report/truncated-hit"
			# Simulate a capture cut at a valid record boundary, before
			# a hidden flag. Every returned entry is otherwise ordinary.
			awk 'BEGIN {for(i=0;i<20000;i++) printf "H 100644 1111111111111111111111111111111111111111 0\ttracked%06d%c", i, 0}'
			exit 0
		fi ;;
	*' fetch '*)
		if [ "$mode" = old-git ]; then
			case " $* " in *' --porcelain '*) exit 129 ;; esac
		elif [ "$mode" = changed ]; then
			case " $* " in *' --porcelain '*) : >"$MANAGED_FIXTURE_LOG.pause" ;; esac
		fi
		/usr/bin/git "$@"
		case "$mode" in
			mismatch|rebind|wrong-branch|swap-both)
				: >"$report/$mode-hit"
				case "$mode" in
					mismatch) printf "%s\t\tbranch 'dev' of %s\n" "$(/usr/bin/git -C "$2" rev-parse HEAD)" "${MANAGED_FIXTURE_URL%.git}" >"$2/.git/FETCH_HEAD" ;;
					rebind) /usr/bin/git -C "$2" remote set-url origin https://gitlab.mock.local/other/demo-repo.git ;;
					wrong-branch) sed -i "s/branch 'dev'/branch 'main'/" "$2/.git/FETCH_HEAD" ;;
					swap-both)
						# Another writer can replace BOTH records after a real
						# successful transfer, before its exit callback.
						private=$(cat "$report/local")
						/usr/bin/git -C "$2" update-ref refs/remotes/origin/dev "$private"
						printf "%s\t\tbranch 'dev' of %s\n" "$private" "${MANAGED_FIXTURE_URL%.git}" >"$2/.git/FETCH_HEAD" ;;
				esac ;;
		esac
		exit 0 ;;
esac
exec /usr/bin/git "$@"
EOF
chmod +x "$SANDBOX/bin/"{git,disposal-case}
# A clean index from another checkout must not hide worktree flags.
export GIT_INDEX_FILE="$MANAGED_FIXTURE_LEGACY/.git/index"
