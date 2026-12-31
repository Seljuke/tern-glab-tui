#!/bin/bash
# Change one fact at a time in this test's owned sandbox. Leave the
# unpublished object dangling except for the exact ref/log under test.
set -euo pipefail
unset GIT_INDEX_FILE GIT_EXEC_PATH
report=$MANAGED_CHECKOUT_FIXTURE
mode=$1
repo=$2
[[ $repo == "$HOME/.tern-glab/managed/"*/repo ]]
cd "$repo"
wt=$repo.worktrees/issue-5
linked=.git/worktrees/issue-5
detached=.git/worktrees/verify-6-abcdef
if [[ $mode == setup ]]; then
	git worktree add -qb issue/5 "$wt" HEAD
	git worktree add -q --detach "$repo.worktrees/verify-6-abcdef" HEAD
	git commit-tree 'HEAD^{tree}' -p HEAD -m unpublished >"$report/local"
	exit
fi
exclusive=$(<"$report/local")
undo=${3:-}
put() {
	if [[ $undo == undo ]]; then rm -- "$1"; else printf '%s\n' "$2" >"$1"; fi
}
replace() {
	if [[ $undo == undo ]]; then mv "$report/original" "$1"; else
		mv "$1" "$report/original"
		printf '%s\n' "$2" >"$1"
	fi
}
case "$mode" in
	other-remote|tracking-edit)
		if [[ $mode == other-remote ]]; then
			remote=fork
			if [[ $undo != undo ]]; then git remote add fork https://gitlab.mock.local/fork/demo-repo.git; mkdir .git/refs/remotes/fork; fi
		else remote=origin; fi
		put ".git/refs/remotes/$remote/dev" "$exclusive"
		if [[ $mode == other-remote && $undo == undo ]]; then git remote remove fork; fi ;;
	local-branch) put .git/refs/heads/local "$exclusive" ;;
	tag) put .git/refs/tags/release "$(git rev-parse HEAD)" ;;
	worktree-head) replace "$detached/HEAD" "$exclusive" ;;
	main-reflog|linked-reflog|old-reflog|malformed)
		log=$linked/logs/HEAD
		if [[ $mode == main-reflog ]]; then log=.git/logs/HEAD; fi
		if [[ $undo == undo ]]; then mv "$report/original" "$log"; else
			cp "$log" "$report/original"
			old=$(git rev-parse HEAD)
			new=$exclusive
			if [[ $mode == old-reflog ]]; then old=$exclusive; new=$(git rev-parse HEAD); fi
			if [[ $mode == malformed ]]; then printf 'truncated row\n' >>"$log"; else
				printf '%s %s Fixture <test@example.invalid> 1700000000 +0000\tcommit: local\n' "$old" "$new" >>"$log"
			fi
		fi ;;
	sentinel)
		log=.git/logs/refs/heads/main
		if [[ $undo == undo ]]; then mv "$report/original" "$log"; else
			mv "$log" "$report/original"
			printf directory >"$log"
		fi ;;
	history)
		if [[ $undo == undo ]]; then mv "$report/original" .git/logs/HEAD; exit; fi
		# A historical branch with its own blob, imported into the real
		# object store but no longer pointed to by any ref in this clone.
		origin=$MANAGED_FIXTURE_ORIGIN
		blob=$(printf 'old release\n' | git -C "$origin" hash-object -w --stdin)
		tree=$(printf '100644 blob %s\told\n' "$blob" | git -C "$origin" mktree)
		tip=$(git -C "$origin" commit-tree "$tree" -p main -m historical)
		git -C "$origin" update-ref refs/heads/history "$tip"
		git -c fetch.unpackLimit=100 fetch -q --no-write-fetch-head --no-tags "$origin" refs/heads/history
		printf '%s\n' "$tip" >"$report/historical"
		printf '.git/objects/%s/%s\n' "${blob:0:2}" "${blob:2}" >"$report/blob"
		cp .git/logs/HEAD "$report/original"
		printf '%s %s Fixture <test@example.invalid> 1700000000 +0000\tcheckout: back\n' "$tip" "$(git rev-parse HEAD)" >>.git/logs/HEAD ;;
	missing-blob)
		blob=$(<"$report/blob")
		if [[ $undo == undo ]]; then mv "$report/old-blob" "$blob"; else mv "$blob" "$report/old-blob"; fi ;;
	swap-both) git update-ref refs/remotes/origin/dev "$(<"$report/new")" ;;
	unreadable)
		if [[ $undo == undo ]]; then chmod 600 "$linked/logs/HEAD"; else chmod 000 "$linked/logs/HEAD"; fi ;;
	pseudo)
		if [[ $undo == undo ]]; then
			if [[ -e $report/original ]]; then mv "$report/original" "$detached/ORIG_HEAD"; else rm "$detached/ORIG_HEAD"; fi
		else
			if [[ -e $detached/ORIG_HEAD ]]; then mv "$detached/ORIG_HEAD" "$report/original"; fi
			printf '%s\n' "$exclusive" >"$detached/ORIG_HEAD"
		fi ;;
	fetch-head) put .git/FETCH_HEAD "$exclusive"$'\t\t'"branch 'main' of ${MANAGED_FIXTURE_URL%.git}" ;;
	pending) put "$linked/MERGE_HEAD" "$(git rev-parse HEAD)" ;;
	locked) put "$detached/locked" in-use ;;
	orphan)
		if [[ $undo == undo ]]; then rmdir .git/worktrees/orphan; else mkdir .git/worktrees/orphan; fi ;;
	index-missing)
		if [[ $undo == undo ]]; then mv "$report/original" "$linked/index"; else mv "$linked/index" "$report/original"; fi ;;
	skip-worktree|assume-unchanged)
		if [[ $undo == undo ]]; then git -C "$wt" update-index "--no-$mode" tracked; else git -C "$wt" update-index "--$mode" tracked; fi ;;
	ignored|untracked) put "$wt/$mode" private ;;
	staged)
		if [[ $undo == undo ]]; then mv "$report/original" "$linked/index"; else
			cp "$linked/index" "$report/original"
			git -C "$wt" rm -q --cached tracked
		fi ;;
	rewrite)
		key="url.$MANAGED_FIXTURE_ORIGIN.insteadOf"
		if [[ $undo == undo ]]; then git config --unset-all "$key"; else git config "$key" "$MANAGED_FIXTURE_URL"; fi ;;
	substitution)
		if [[ $undo == undo ]]; then git config --unset remote.origin.vcs; else git config remote.origin.vcs different; fi ;;
	rebound)
		if [[ $undo == undo ]]; then git remote set-url origin "$MANAGED_FIXTURE_URL"; else git remote set-url origin https://gitlab.mock.local/other/demo-repo.git; fi ;;
	timeout|truncated) put "$report/inject" "$mode" ;;
	advance)
		# Only this branch will be fetched. A locally forged remote-tracking
		# ref must not ride along in the publication evidence.
		git -C "$MANAGED_FIXTURE_ORIGIN" commit-tree 'dev^{tree}' -p dev -m new >"$report/new"
		git -C "$MANAGED_FIXTURE_ORIGIN" update-ref refs/heads/dev "$(<"$report/new")"
		put .git/refs/remotes/origin/forged "$exclusive" ;;
	stash) printf 'private\n' >>tracked; git stash push -q ;;
	*) exit 1 ;;
esac
