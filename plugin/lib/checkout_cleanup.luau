--!strict
-- Opportunistic maintenance. An index entry is a candidate, never a path
-- to delete. Before commitment launch wins; afterwards a durable project
-- fence prevents both adoption and a second attempt, including after unload.
local managed = require("./managed_checkout")
local disposal = require("./checkout_disposal")
local git_argv = require("./git_argv")
local M = {}

type Unit = managed.Unit
type Context = managed.CleanupContext
type Outcome = "kept" | "removed" | "interrupted"
type Done = (Outcome, string?) -> ()
type Node = { raw: string, id: string, directory: boolean, time: number, links: number }
type Inventory = { bytes: string, nodes: { [string]: Node }, latest: number, count: number, links: number }
type Claim = { record: string, id: string, fileId: string }
local MAX_OUTPUT = 96000 -- also bounds the single execdir manifest argument
local MAX_ENTRIES = 512
local MAX_WORKTREES = 4
local ROUND_MS = 15000
local INTERVAL_MS = 300000
local active = false
local stopped = false
local timer: any = nil
local idle: ((Unit) -> boolean)? = nil

function M.old_enough(now_s: number, latest_mtime_s: number): boolean
	return now_s < math.huge and latest_mtime_s >= 0 and now_s - latest_mtime_s > 172800
end

-- GNU stat's device number alone cannot distinguish a bind mount. Check
-- the actual namespace before traversing, and compare %m on every node.
-- BSD can inspect timestamps but without equivalent mount and no-copy
-- guarantees does not enter the destructive protocol.
local PLACES = [=[
set -f
umask 077
home=$1 home_id=$2 base_id=$3 control_id=$4 parent_id=$5 original=$6 root_id=$7 marker_id=$8 fence=$9
shift 9
fence_id=$1 record_id=$2 record=$3 moved=$4 platform=$5 max_entries=$6 max_bytes=$7
shift 7
base=$home/.tern-glab
parent=$base/managed
control=$base/control
root=$original
if [ "$moved" = yes ]; then root=$fence/unit; fi
identity() {
	if [ "$platform" = bsd ]; then stat -f '%d %i %u %Op' "$1"
	else stat -c '%d %i %u %f' -- "$1"; fi
}
absent() { [ ! -e "$1" ] && [ ! -L "$1" ]; }
places() {
	[ "$(identity "$home")" = "$home_id" ] && [ "$(identity "$base")" = "$base_id" ] &&
	[ "$(identity "$parent")" = "$parent_id" ] && [ "$(identity "$control")" = "$control_id" ] || return 1
	absent "$control/.use.${original##*/}.lock" || return 1
	if [ -n "$fence_id" ]; then
		[ "$(identity "$fence")" = "$fence_id" ] && [ "$(identity "$fence/record")" = "$record_id" ] &&
		[ "$(stat -c %h -- "$fence/record")" = 1 ] && printf '%s' "$record" | cmp -s "$fence/record" - || return 1
	else absent "$fence" || return 1; fi
	if [ "$platform" = bsd ]; then mount=bsd; return; fi
	mount=$(stat -c %m -- "$home") || return 1
	case "$mount" in /*) ;; *) return 1 ;; esac
	[ "$(stat -c %m -- "$control")" = "$mount" ] || return 1
	seen=0
	while IFS=' ' read -r mid pid device source point rest; do
		[ -n "$rest" ] && [ "$seen" -lt 16384 ] || return 1
		seen=$((seen+1))
		case "$point" in *\\*) point=$(printf '%b' "$point") || return 1 ;; esac
		case "$point" in "$base"|"$base"/*) return 1 ;; esac
	done </proc/self/mountinfo || return 1
	[ "$seen" -gt 0 ]
}
places || exit 1
]=]

local TREE = PLACES .. [=[
anchor() {
	[ "$(pwd -P)" = "$root" ] && [ "$(identity .)" = "$root_id" ] &&
	[ "$(identity "$root")" = "$root_id" ] && [ "$(identity ./.owner.json)" = "$marker_id" ] || return 1
	if [ "$moved" = yes ]; then
		[ "$(identity ..)" = "$fence_id" ] && absent "$original"
	else [ "$(identity ..)" = "$parent_id" ]; fi
}
anchor || exit 1
inventory() {
	# Bound enumeration *before* stat. Only find's own successful producer
	# may append the distinct final line. A real name always begins with
	# ./ (or is .); embedded newlines are rejected before framing.
	nl='
'
	names=$(
		{ find -P . -xdev \( -path "*$nl*" -exec printf 'invalid\n' \; -quit \) -o -print &&
			printf 'complete\n'; } | head -n "$((max_entries+1))" | head -c "$max_bytes"
	) || return 1
	case "$names" in *"$nl"complete) ;; *) return 1 ;; esac
	names=${names%"$nl"complete}
	case "$nl$names$nl" in *"$nl"invalid"$nl"*) return 1 ;; esac
	saved_ifs=$IFS
	IFS=$nl
	set -- $names
	IFS=$saved_ifs
	[ "$#" -gt 0 ] && [ "$#" -le "$max_entries" ] || return 1
	# Keep the NUL footer inside the capped producer too. A failed stat,
	# missing anchor or cut at a record boundary must never look complete.
	{
		printf '%s\0%s\0' "$mount" "$#"
		if [ "$platform" = bsd ]; then
			for name do
				info=$(stat -f '%d %i %u %Op %l %z %m|%m|%c|bsd' "$name") || exit 1
				printf '%s\0%s\0' "$info" "$name"
			done
		else
			stat --printf='%d %i %u %f %h %s %Y|%y|%z|%m\0%n\0' -- "$@" || exit 1
		fi
		anchor || exit 1
		printf 'end\0'
	} | head -c "$max_bytes"
}
compare() {
	# Feed the complete previously parsed NUL stream back to cmp. The end
	# record is emitted only after find, stat and all anchors succeeded.
	exec 3<&0
	inventory </dev/null | cmp -s /dev/fd/3 -
	exec 3<&-
	places && anchor || exit 1
}
]=]

local SCAN = TREE .. "inventory\n"
local CHECK_CLAIM = TREE .. [=[
lock=$1 lock_id=$2
[ "$platform" = gnu ] && [ "$(identity "$lock")" = "$lock_id" ] || exit 1
for command in sync cmp grep mv mkdir rmdir rm; do command -v "$command" >/dev/null; done
mv --help | grep -q -- '--no-copy'
[ "$(PATH=/usr/bin:/bin find -P . -xdev -maxdepth 0 -execdir /bin/sh -c 'printf ok' \;)" = ok ]
compare
[ "$(identity "$lock")" = "$lock_id" ] && absent ./.fetch.lock || exit 1
]=]

-- Prepare the complete record in the private read guard. Foreground
-- writers link an intent at this same name; only cleanup creates a
-- directory. A crash between mkdir and sealing is terminal, not a reason
-- to reclaim an empty directory on the next take.
local CLAIM = TREE .. [=[
lock=$1 lock_id=$2 journal=$3 expected=$4
state_current() {
	[ "$(stat -c '%d %i %u %f %h %s %Y|%y|%z|%m' -- "$original/.use.json")" = "$expected" ] &&
	[ "$(identity "$lock")" = "$lock_id" ] && absent "$original/.fetch.lock"
}
state_current || exit 1
stage=$lock/record
(set -C; printf '%s' "$journal" > "$stage")
[ ! -L "$stage" ] && [ -f "$stage" ] || exit 1
stage_id=$(identity "$stage")
printf '%s' "$journal" | cmp -s "$stage" -
clear_stage() {
	[ "$(identity "$lock")" = "$lock_id" ] && [ "$(identity "$stage")" = "$stage_id" ] || return 1
	rm "$stage"
}
cd -P "$control"
[ "$(pwd -P)" = "$control" ] && [ "$(identity .)" = "$control_id" ] || exit 1
if ! mkdir -m 700 "./${fence##*/}"; then clear_stage; exit 1; fi
cd -P "./${fence##*/}"
[ "$(pwd -P)" = "$fence" ] && [ "$(identity ..)" = "$control_id" ] || exit 1
link "$stage" ./record
[ -f ./record ] && [ ! -L ./record ] && [ "$stage" -ef ./record ] || exit 1
clear_stage
state_current && [ "$(identity ./record)" = "$stage_id" ] && [ "$(stat -c %h ./record)" = 1 ] || exit 1
printf '%s' "$journal" | cmp -s ./record -
sync ./record . ..
identity .
identity ./record
]=]

local REMOVE_WORKTREE = TREE .. [=[
compare
absent ./.fetch.lock || exit 1
exec git --no-optional-locks --no-replace-objects -c core.fsmonitor=false -c core.hooksPath=/dev/null \
	-C ./repo worktree remove -- "$1"
]=]

local QUARANTINE = TREE .. [=[
compare
cd -P ..
[ "$(pwd -P)" = "$parent" ] && [ "$(identity .)" = "$parent_id" ] &&
[ "$(identity "./${original##*/}")" = "$root_id" ] && absent "$fence/unit" || exit 1
mv --no-copy -nT -- "./${original##*/}" "$fence/unit"
absent "$original" && [ "$(identity "$fence/unit")" = "$root_id" ] || exit 1
]=]

-- One checked local name at a time. Unlike {} +, the singleton form and
-- -quit stop at the first rejection. Neither the traversal nor a command
-- can grant authority for a node absent from the immutable manifest.
local REMOVE_TREE = TREE .. [=[
manifest=$1 count=$2
compare
export PATH=/usr/bin:/bin
progress=$(find -P . -xdev -depth -mindepth 1 ! -path ./.owner.json ! -path ./.use.json \( \
	-execdir /bin/sh -ec '
		root=$1 root_id=$2 manifest=$3 mount=$4 name=$5
		nl="
"
		folder=$(pwd -P)
		case "$folder" in "$root"|"$root"/*) ;; *) exit 1 ;; esac
		case "$name" in ./*) ;; *) exit 1 ;; esac
		case "${name#./}" in */*|*"$nl"*|*"|"*) exit 1 ;; esac
		dir=.${folder#"$root"}
		path=$dir/${name#./}
		identity() { stat -c "%d %i %u %f" -- "$1"; }
		[ "$(identity "$root")" = "$root_id" ] && [ ! -L "$name" ] || exit 1
		parent=$(identity .)
		case "$manifest" in *"$nl$dir|D|$parent$nl"*) ;; *) exit 1 ;; esac
		[ "$(identity "$folder")" = "$parent" ] && [ "$(stat -c %m -- "$name")" = "$mount" ] || exit 1
		if [ -d "$name" ]; then
			# Children changed the directory timestamps and link count.
			id=$(identity "$name")
			case "$manifest" in *"$nl$path|D|$id$nl"*) ;; *) exit 1 ;; esac
			rmdir -- "$name"
		elif [ -f "$name" ]; then
			info=$(stat -c "%d %i %u %f %h %s %Y|%y|%z|%m" -- "$name")
			case "$manifest" in *"$nl$path|F|$info$nl"*) ;; *) exit 1 ;; esac
			rm -- "$name"
		else exit 1; fi
		printf x
	' tern-glab-unlink "$root" "$root_id" "$manifest" "$mount" {} \; -o -printf '!' -quit \))
case "$progress" in *[!x]*) exit 1 ;; esac
[ "${#progress}" = "$count" ] && places && anchor || exit 1
nl='
'
for name in ./.use.json ./.owner.json; do
	info=$(stat -c '%d %i %u %f %h %s %Y|%y|%z|%m' -- "$name")
	case "$manifest" in *"$nl$name|F|$info$nl"*) ;; *) exit 1 ;; esac
	rm -- "$name"
done
cd -P ..
[ "$(pwd -P)" = "$fence" ] && [ "$(identity .)" = "$fence_id" ] &&
[ "$(identity ./unit)" = "$root_id" ] || exit 1
rmdir ./unit
places && absent ./unit && absent "$original" || exit 1
]=]

-- A provisional handoff is the only pre-effect compensation. Require the
-- full sealed record and the same guarded checkout, not just a slot name.
local RETIRE = PLACES .. [=[
[ "$(pwd -P)" = "$fence" ] && [ "$(identity .)" = "$fence_id" ] && absent ./unit || exit 1
if [ "$moved" = yes ]; then
	absent "$original" || exit 1
else
	[ "$(identity "$1")" = "$2" ] && [ "$(identity "$original")" = "$root_id" ] &&
	[ "$(identity "$original/.owner.json")" = "$marker_id" ] && absent "$original/.fetch.lock" &&
	[ "$(stat -c '%d %i %u %f %h %s %Y|%y|%z|%m' -- "$original/.use.json")" = "$3" ] || exit 1
fi
extra=$(find -P . -xdev -mindepth 1 -maxdepth 1 ! -name record -print -quit)
[ -z "$extra" ] || exit 1
rm ./record
cd -P ..
[ "$(pwd -P)" = "$control" ] && [ "$(identity .)" = "$control_id" ] &&
[ "$(identity "./${fence##*/}")" = "$fence_id" ] || exit 1
rmdir "./${fence##*/}"
absent "$fence" || exit 1
if [ "$moved" = yes ]; then absent "$original" || exit 1; fi
]=]

local function run(c: Context, claim: Claim?, moved: boolean, deadline: number, script: string, args: { string },
	stdin: string?, cb: (string?) -> ())
	local remaining = deadline - tern.now()
	if remaining <= 0 or stopped then cb(nil); return end
	local cwd = if moved then c.fence .. "/unit" else c.unit.root
	if script == RETIRE then cwd = c.fence end
	local argv = { "-ec", script, "tern-glab-sweep", c.home, c.homeId, c.baseId, c.controlId, c.parentId,
		c.unit.root, c.rootId, c.markerId, c.fence, if claim then claim.id else "", if claim then claim.fileId else "",
		if claim then claim.record else "", if moved then "yes" else "no", if c.bsd then "bsd" else "gnu",
		tostring(MAX_ENTRIES), tostring(MAX_OUTPUT) }
	for _, arg in args do table.insert(argv, arg) end
	local ok = pcall(tern.process.run, git_argv.trusted_argv("/bin/sh", argv), {
		cwd = cwd, stdin = stdin, timeout_ms = math.min(remaining, 4000),
		env = { LC_ALL = "C", TZ = "UTC", GIT_TERMINAL_PROMPT = "0", GIT_NO_LAZY_FETCH = "1",
			GIT_ALLOW_PROTOCOL = "", GIT_OPTIONAL_LOCKS = "0", GIT_NO_REPLACE_OBJECTS = "1" },
	}, function(r)
		cb(if not r.timed_out and r.status == 0 and r.stderr == "" and #r.stdout < MAX_OUTPUT
			and tern.now() < deadline then r.stdout else nil)
	end)
	if not ok then cb(nil) end
end

local function below(path: string, dir: string): boolean
	return path == dir or (string.sub(path, 1, #dir) == dir and string.sub(path, #dir + 1, #dir + 1) == "/")
end

-- The history proof checks objects reachable from every relevant root.
-- Do not let an opaque extra entry in the object store pass for Git data.
local function object_path(path: string, directory: boolean): boolean
	local suffix = string.match(path, "^%./repo/%.git/objects/(.+)$")
	if not suffix then return true end
	if directory then
		return suffix == "info" or suffix == "pack" or string.match(suffix, "^[0-9a-f][0-9a-f]$") ~= nil
	end
	local loose = string.match(suffix, "^[0-9a-f][0-9a-f]/([0-9a-f]+)$")
	if loose then return #loose == 38 or #loose == 62 end
	local oid, extension = string.match(suffix, "^pack/pack%-([0-9a-f]+)%.([a-z]+)$")
	return oid ~= nil and (#oid == 40 or #oid == 64)
		and (extension == "pack" or extension == "idx" or extension == "rev" or extension == "bitmap")
end

local function parse(c: Context, out: string?): Inventory?
	if not out or string.sub(out, -4) ~= "end\0" then return nil end
	local mount, total, pos = string.match(out, "^([^%z]+)%z(%d+)%z()")
	if not mount or not total or not pos or string.find(mount, "[%c|]") then return nil end
	local seen: { [string]: boolean } = {}
	local nodes: { [string]: Node } = {}
	local latest, count, linked = 0, 0, 0
	while pos < #out - 3 do
		local first, _, raw, path, next_pos = string.find(out, "([^%z]+)%z([^%z]+)%z()", pos)
		if first ~= pos or not next_pos or not raw or not path or nodes[path] or count >= MAX_ENTRIES then return nil end
		pos = next_pos
		if string.find(path, "[%c|]") or string.find(path, "{}", 1, true) or string.find(path, "//", 1, true)
			or string.find(path .. "/", "/%.%.?/") or string.find(raw, "%c") then return nil end
		if path ~= "." and path ~= "./.owner.json" and path ~= "./.use.json" and not below(path, "./repo")
			and not below(path, "./repo.worktrees") then return nil end
		local dev, ino, owner, mode, links, size, sec, stamp, changed, volume = string.match(raw,
			"^(%d+) (%d+) (%d+) (%x+) (%d+) (%d+) (%d+)|([^|]+)|([^|]+)|(.+)$")
		if dev ~= c.unit.deviceId or not ino or seen[ino] or owner ~= c.uid or volume ~= mount or not mode or not size
			or not links or not stamp or not changed or not sec then return nil end
		local kind = math.floor((tonumber(mode, if c.bsd then 8 else 16) or 0) / 4096)
		local time = tonumber(sec)
		if not time or (kind ~= 4 and (kind ~= 8 or links ~= "1")) or not object_path(path, kind == 4) then return nil end
		local id = dev .. " " .. ino .. " " .. owner .. " " .. mode
		if path == "./repo/.git" and dev .. ":" .. ino ~= c.gitIdentity then return nil end
		if string.match(path, "^%./repo%.worktrees/[^/]+$") then
			linked += 1
			if kind ~= 4 or linked > MAX_WORKTREES then return nil end
		end
		seen[ino] = true
		nodes[path] = { raw = raw, id = id, directory = kind == 4, time = time, links = tonumber(links) :: number }
		count += 1
		latest = math.max(latest, time)
	end
	if pos ~= #out - 3 or count ~= tonumber(total) or not nodes["."] or nodes["."].id ~= c.rootId or not nodes["./.owner.json"]
		or nodes["./.owner.json"].id ~= c.markerId or not nodes["./.use.json"] or nodes["./.use.json"].directory
		or not nodes["./repo"] or not nodes["./repo"].directory or not nodes["./repo/.git"]
		or not nodes["./repo/.git"].directory then return nil end
	return { bytes = out, nodes = nodes, latest = latest, count = count, links = linked }
end

local function scan(c: Context, claim: Claim?, moved: boolean, deadline: number, cb: (Inventory?) -> ())
	run(c, claim, moved, deadline, SCAN, {}, nil, function(out) cb(parse(c, out)) end)
end

function M.inspect_mtime(unit: Unit, cb: (number?, string?) -> ())
	local deadline = tern.now() + ROUND_MS
	managed.cleanup_context(unit, deadline, function(c)
		if not c then cb(nil, "ownership_unknown"); return end
		scan(c, nil, false, deadline, function(tree)
			if tree then cb(tree.latest) else cb(nil, "inventory_unknown") end
		end)
	end)
end

-- After Git succeeds, only the named tree, its matching administration
-- directory and their immediate directory-entry changes may differ. Never
-- refresh a baseline with a new file or a modified surviving work file.
local function after_git(before: Inventory, after: Inventory, name: string, since: number): boolean
	local worktrees, admins = "./repo.worktrees", "./repo/.git/worktrees"
	local tree, admin = worktrees .. "/" .. name, admins .. "/" .. name
	if not before.nodes[tree] or not before.nodes[admin] or after.links ~= before.links - 1 then return false end
	local last = after.links == 0 and not after.nodes[admins]
	local remaining = 0
	for path, old in before.nodes do
		local current = after.nodes[path]
		if below(path, tree) or below(path, admin) or (path == admins and last) then
			if current then return false end
			continue
		end
		if not current then return false end
		remaining += 1
		if old.raw == current.raw then continue end
		if path ~= worktrees and path ~= admins and not (last and path == "./repo/.git") then return false end
		if old.id ~= current.id or not old.directory or current.time < since - 1 or current.time > os.time() + 1
			or (old.links ~= current.links + 1 and old.links ~= 1) then return false end
	end
	return remaining == after.count
end

local function after_move(before: Inventory, after: Inventory): boolean
	if before.count ~= after.count then return false end
	for path, old in before.nodes do
		local current = after.nodes[path]
		if not current then return false end
		if path == "." then
			-- rename changes ctime, not mtime, mode, inode, links or size.
			if string.match(old.raw, "^[^|]+|[^|]+|") ~= string.match(current.raw, "^[^|]+|[^|]+|") then return false end
		elseif old.raw ~= current.raw then return false end
	end
	return true
end

local function manifest(tree: Inventory): string
	local rows = { "" }
	for path, node in tree.nodes do
		table.insert(rows, path .. (if node.directory then "|D|" .. node.id else "|F|" .. node.raw))
	end
	table.insert(rows, "")
	return table.concat(rows, "\n")
end

local function available(unit: Unit, deadline: number): boolean
	return not stopped and tern.now() < deadline and (not idle or idle(unit))
end

-- A committed operation never resumes. Every branch from here either
-- verifies the next *specific* effect, or permanently blocks the project.
local function prune(c: Context, claim: Claim, initial: Inventory, bytes: string, published: disposal.Published,
	deadline: number, done: Done)
	local function interrupt(why: string)
		-- A stranded pruning record is already terminal. Never start a KV
		-- publication subprocess after the round has run out of time.
		if stopped or tern.now() >= deadline then done("interrupted", why); return end
		managed.publish_cleanup(c, "interrupted", deadline, function() done("interrupted", why) end)
	end
	local function live(): boolean
		return not stopped and tern.now() < deadline and managed.pruning_registered(c)
	end
	local function remove_main(tree: Inventory)
		local target = { root = c.fence .. "/unit", host = c.unit.host, project = c.unit.project }
		disposal.inspect(target, published, function(proof)
			if not proof or proof.gitIdentity ~= c.gitIdentity or #proof.worktrees ~= 0 or not live() then interrupt("quarantine_changed"); return end
			local list = manifest(tree)
			if #list >= MAX_OUTPUT then interrupt("inventory_limit"); return end
			run(c, claim, true, deadline, REMOVE_TREE, { list, tostring(tree.count - 3) }, tree.bytes, function(out)
				if out ~= "" or not live() then interrupt("removal_unconfirmed"); return end
				managed.publish_cleanup(c, "removed", deadline, function(saved)
					if not saved then interrupt("registry_conflict"); return end
					run(c, claim, true, deadline, RETIRE, {}, nil, function(retired)
						if retired == "" then done("removed") else done("interrupted", "retirement_unconfirmed") end
					end)
				end)
			end)
		end, deadline)
	end
	local function step(tree: Inventory)
		if not live() then interrupt("pruning_unconfirmed"); return end
		-- Re-prove under the durable fence, including effective origin and
		-- configuration outside the inventory. No admission lock spans Git.
		disposal.inspect(c.unit, published, function(proof)
			if not proof or not live() then interrupt("proof_changed"); return end
			local _, current = managed.cleanup_state(c, "pruning")
			if proof.gitIdentity ~= c.gitIdentity or #proof.worktrees ~= tree.links or current ~= bytes then
				interrupt("proof_changed"); return
			end
			local path = proof.worktrees[1]
			if not path then
				run(c, claim, false, deadline, QUARANTINE, {}, tree.bytes, function(out)
					if out ~= "" then interrupt("quarantine_unconfirmed"); return end
					scan(c, claim, true, deadline, function(moved)
						if not moved or not after_move(tree, moved) or not live() then interrupt("quarantine_changed"); return end
						remove_main(moved)
					end)
				end)
				return
			end
			local name = string.match(path, "/([A-Za-z0-9_+%-]+)$")
			if not name or path ~= c.unit.root .. "/repo.worktrees/" .. name then interrupt("worktree_changed"); return end
			local since = os.time()
			run(c, claim, false, deadline, REMOVE_WORKTREE, { path }, tree.bytes, function(out)
				if out ~= "" then interrupt("worktree_unconfirmed"); return end
				scan(c, claim, false, deadline, function(after)
					if not after or not after_git(tree, after, name, since) then interrupt("remaining_tree_changed"); return end
					step(after)
				end)
			end)
		end, deadline)
	end
	step(initial)
end

local function commit(c: Context, tree: Inventory, proof: disposal.DisposalProof, published: disposal.Published,
	bytes: string, deadline: number, done: Done)
	local journal = tern.json.encode({ status = "pruning", unit = c.unit, gitIdentity = proof.gitIdentity,
		quarantine = c.fence .. "/unit", worktrees = proof.worktrees })
	managed.guard_cleanup(c, bytes, deadline, function(lock, lockId, release, current)
		if not lock or not lockId or not release or not current then done("kept", "busy"); return end
		local stateId = tree.nodes["./.use.json"].raw
		local function committed(result: string?, pending: ((boolean) -> ())?)
			local id, fileId
			if result then id, fileId = string.match(result, "^(%d+ %d+ %d+ 41c0)\n(%d+ %d+ %d+ 8180)\n$") end
			local prefix = c.unit.deviceId .. " %d+ " .. c.uid .. " "
			if not id or not fileId or not string.match(id, "^" .. prefix) or not string.match(fileId, "^" .. prefix) then
				release(function(released)
					local interrupted = managed.cleanup_interrupted(c.unit)
					if pending then pending(released and not interrupted) end
					if interrupted then done("interrupted", "claim_unconfirmed") else done("kept", "claim_unavailable") end
				end)
				return
			end
			local claim = { record = journal, id = id, fileId = fileId }
			if pending then
				run(c, claim, false, deadline, RETIRE, { lock, lockId, stateId }, nil, function(retired)
					release(function(released)
						local yielded = retired == "" and released
						pending(yielded)
						if yielded then done("kept", "foreground") else done("interrupted", "handoff_unconfirmed") end
					end)
				end)
				return
			end
			release(function(released)
				if not released or stopped or tern.now() >= deadline then done("interrupted", "claim_unconfirmed"); return end
				managed.publish_cleanup(c, "pruning", deadline, function(saved)
					if not saved then done("interrupted", "registry_conflict"); return end
					prune(c, claim, tree, bytes, published, deadline, done)
				end)
			end)
		end
		run(c, nil, false, deadline, CHECK_CLAIM, { lock, lockId }, tree.bytes, function(out)
			if out ~= "" or not available(c.unit, deadline) or not current() then
				release(function() done("kept", "busy") end)
				return
			end
			-- The VM owns this provisional attempt until the callback. A
			-- take announced anywhere in that interval wins the handoff.
			local finish = managed.arm_claim(c)
			run(c, nil, false, deadline, CLAIM, { lock, lockId, journal, stateId }, nil, function(result)
				committed(result, finish())
			end)
		end)
	end)
end

function M.sweep_one(now_s: number, cb: Done)
	if active or stopped then cb("kept", "busy"); return end
	local deadline = tern.now() + ROUND_MS
	local unit = managed.sweep_candidate()
	if unit and managed.cleanup_interrupted(unit) then cb("interrupted", "claim_unconfirmed"); return end
	if not unit or not available(unit, deadline) then cb("kept", "idle"); return end
	active = true
	local function done(status: Outcome, why: string?)
		active = false
		cb(status, why)
	end
	managed.cleanup_context(unit, deadline, function(c)
		if not c or c.bsd then done("kept", "ownership_unknown"); return end
		scan(c, nil, false, deadline, function(before)
			if not before or not M.old_enough(now_s, before.latest) then done("kept", "age_unknown"); return end
			local published, bytes = managed.cleanup_state(c, "ready")
			if not published or not bytes or not available(unit, deadline) then done("kept", "protected"); return end
			disposal.inspect(unit, published, function(proof, why)
				if not proof or proof.gitIdentity ~= c.gitIdentity or #proof.worktrees ~= before.links or not available(unit, deadline) then
					done("kept", why or "proof_unknown"); return
				end
				scan(c, nil, false, deadline, function(after)
					if not after or before.bytes ~= after.bytes or not M.old_enough(now_s, after.latest) or not available(unit, deadline) then
						done("kept", "changed"); return
					end
					commit(c, after, proof, published, bytes, deadline, done)
				end)
			end, deadline)
		end)
	end)
end

function M.start(available_for: (Unit) -> boolean)
	idle = available_for
	stopped = false
	local function schedule()
		if stopped then return end
		timer = tern.timer(INTERVAL_MS, function()
			timer = nil
			M.sweep_one(os.time(), function() schedule() end)
		end)
	end
	schedule()
end

function M.stop()
	stopped = true
	if timer then timer:cancel(); timer = nil end
end

return M
