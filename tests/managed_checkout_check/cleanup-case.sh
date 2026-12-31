#!/usr/bin/env bash
set -euo pipefail
root=$1
[[ $root == "$HOME/.tern-glab/managed/"???????????? && -d $root && ! -L $root ]]
repo=$root/repo
tree=$repo.worktrees/issue-1
file=$tree/src/sub/file.txt
report=$MANAGED_CHECKOUT_FIXTURE
old=1799827199
age() { /usr/bin/find -P "$root" -xdev -depth -exec /usr/bin/touch -h -d "@$old" -- {} +; }
case $2 in
	setup)
		git -C "$repo" worktree add -qb issue/1 "$tree" HEAD
		if [[ $3 == two ]]; then git -C "$repo" worktree add -qb issue/2 "$repo.worktrees/issue-2" HEAD; fi
		age ;;
	age) age ;;
	unchanged)
		for path in "$root" "$root/.use.json" "$root/.owner.json" "$tree" "$tree/src" "$tree/src/sub"; do
			[[ $(/usr/bin/stat -c %Y "$path") == "$old" ]] || { echo "mtime changed: ${path#"$root"}" >&2; exit 1; }
		done ;;
	recent) touch -d @1799999940 "$file" ;;
	old-file) touch -d "@$old" "$file" ;;
	index) touch -d @1799999940 "$repo/.git/index" ;;
	root) touch -d @1799999940 "$root" ;;
	future) touch -d @1800000001 "$tree/src" ;;
	exact) touch -d @1799827200 "$root/.use.json" ;;
	alias) ln -s "$tree/src" "$root/repo/alias"; age ;;
	hardlink) ln "$file" "$report/external"; age ;;
	private) chmod 750 "$root" ;;
	guard) mkdir "$root/.fetch.lock"; age ;;
	ignored) printf 'mine\n' >"$tree/ignored"; age ;;
	history) git -C "$repo" commit-tree 'HEAD^{tree}' -p HEAD -m unpushed >"$repo/.git/ORIG_HEAD"; age ;;
	opaque) printf 'mine\n' >"$repo/.git/objects/private"; age ;;
	marker) cp -p "$root/.owner.json" "$report/marker"; printf '{}\n' >"$root/.owner.json"; age ;;
	missing-witness) cp -p "$root/.use.json" "$report/state"; printf '{"unit":"%s","leases":{}}' "${root##*/}" >"$root/.use.json"; age ;;
	device|owner|mount) printf '%s' "$2" >"$report/identity" ;;
	substitute|insert|competing|guarded|late|deadline|interrupted) printf '%s' "$2" >"$report/inject" ;;
	incomplete) : >"$report/refuse-inventory" ;;
	entry-limit|byte-limit)
		mkdir "$repo/oversized"
		if [[ $2 == entry-limit ]]; then n=520; width=3; else n=420; width=230; fi
		for ((i=0;i<n;i++)); do
			printf -v name '%0*d' "$width" "$i"
			: >"$repo/oversized/$name"
		done
		age ;;
	undo)
		case $3 in
			alias) unlink "$repo/alias" ;;
			hardlink) unlink "$report/external" ;;
			private) chmod 700 "$root" ;;
			guard) rmdir "$root/.fetch.lock" ;;
			ignored) grep -qx mine "$tree/ignored"; unlink "$tree/ignored" ;;
			history) unlink "$repo/.git/ORIG_HEAD" ;;
			opaque) grep -qx mine "$repo/.git/objects/private"; unlink "$repo/.git/objects/private" ;;
			marker) cp -p "$report/marker" "$root/.owner.json" ;;
			missing-witness) cp -p "$report/state" "$root/.use.json" ;;
			device|owner|mount) [[ -e $report/$3.hit ]]; : >"$report/identity" ;;
			substitute) [[ -e $report/$3.hit && -f $file && ! $file -ef $report/original ]]; : >"$report/inject" ;;
			insert) [[ -e $report/$3.hit ]]; grep -qx mine "$file.new"; unlink "$file.new"; : >"$report/inject" ;;
			competing|guarded) : >"$report/inject" ;;
			deadline) [[ -e $report/deadline-hit && ! -e $report/late-git ]]; : >"$report/inject" ;;
			incomplete) [[ -e $report/find-failed ]]; unlink "$report/refuse-inventory" ;;
			entry-limit|byte-limit)
				[[ ! -e $report/oversized-stat ]]
				rm -- "$repo/oversized/"[0-9]*
				rmdir "$repo/oversized" ;;
		esac
		age ;;
	*) exit 2 ;;
esac
