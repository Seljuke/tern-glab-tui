--!strict
local temporary_checkout = require("./temporary_checkout")
local disposal = require("./checkout_disposal")

local M = {}
local MARKER = ".owner.json"
local ID_LENGTH = 12
local PROBE = string.rep(" ", 4096)
local TIMEOUT_MS = 3000
local INVENTORY_MAX = 1048576

export type Unit = {
	id: string,
	host: string,
	project: string,
	root: string,
	deviceId: string,
	inode: string,
}

type Live = () -> boolean
type Identity = { deviceId: string, inode: string, uid: string, mode: number, modeText: string, links: string }
type Reservation = { home: string, live: Live }

-- Only this VM's exact in-flight reservations are eligible for discard.
local reservations: { [Unit]: Reservation } = {}
local current_uid: string? = nil
local bsd_stat: boolean? = nil

local function run(argv: { string }, cb: (string?) -> (), cwd: string?, stdin: string?, deadline: number?)
	local timeout = if deadline then math.min(TIMEOUT_MS, deadline - tern.now()) else TIMEOUT_MS
	if timeout <= 0 then cb(nil); return end
	local ok = pcall(tern.process.run, argv, {
		cwd = cwd or tern.plugin.data,
		timeout_ms = timeout,
		env = { LC_ALL = "C" },
		stdin = stdin,
	}, function(result)
		cb(if not result.timed_out and result.status == 0 and result.stderr == "" then result.stdout else nil)
	end)
	if not ok then cb(nil) end
end

local function parse_stat(line: string, bsd: boolean): Identity?
	local deviceId, inode, uid, modeText, links = string.match(line, "^(%d+) (%d+) (%d+) (%x+) (%d+)$")
	local mode = if modeText then tonumber(modeText, if bsd then 8 else 16) else nil
	if not deviceId or not inode or not uid or not mode or not modeText or not links then return nil end
	return { deviceId = deviceId, inode = inode, uid = uid, mode = mode, modeText = modeText, links = links }
end

local function parse_stats(out: string?, count: number, bsd: boolean): { Identity }?
	if not out then return nil end
	local infos: { Identity } = {}
	for line in string.gmatch(out, "([^\n]+)\n") do
		local info = parse_stat(line, bsd)
		if not info then return nil end
		table.insert(infos, info)
	end
	return if #infos == count then infos else nil
end

local function stat(paths: { string }, cb: ({ Identity }?) -> (), deadline: number?)
	local function read(bsd: boolean, alternate: boolean)
		local argv = if bsd then { "stat", "-f", "%d %i %u %Op %l" }
			else { "stat", "-c", "%d %i %u %f %h", "--" }
		for _, path in paths do table.insert(argv, path) end
		run(argv, function(out)
			local infos = parse_stats(out, #paths, bsd)
			if infos then
				bsd_stat = bsd
				cb(infos)
			elseif alternate then
				read(not bsd, false)
			else
				cb(nil)
			end
		end, nil, nil, deadline)
	end
	read(bsd_stat == true, bsd_stat == nil)
end

local function is_dir(info: Identity, uid: string, deviceId: string?, private: boolean): boolean
	return math.floor(info.mode / 4096) == 4 and info.uid == uid
		and (deviceId == nil or info.deviceId == deviceId)
		and (not private or info.mode % 4096 == 448) -- 0700
end

local function same_identity(a: Identity, b: Identity): boolean
	return a.deviceId == b.deviceId and a.inode == b.inode
end

-- Filesystem actions run relative to a checked working directory. In
-- particular, do not chdir through a path again between checking the
-- parent and creating a reservation or an exclusive index lock.
local SHELL_STAT = [[
format=$1
shift
set -f
dir_stat() {
	if [ "$format" = bsd ]; then stat -f '%d %i %u %Op %l' "$@"
	else stat -c '%d %i %u %f %h' -- "$@"; fi
}
identity() {
	record=$(dir_stat "$1") || return 1
	set -- $record
	[ "$#" = 5 ] || return 1
	printf '%s %s %s %s' "$1" "$2" "$3" "$4"
}
anchor() {
	[ "$(pwd -P)" = "$1" ] &&
	[ "$(identity .)" = "$2" ] &&
	[ "$(identity "$1")" = "$2" ]
}
]]

local function shell(script: string, args: { string }): { string }
	local argv = { "/bin/sh", "-ec", SHELL_STAT .. script, "tern-glab-checkout", if bsd_stat then "bsd" else "gnu" }
	for _, arg in args do table.insert(argv, arg) end
	return argv
end

local function identity_key(info: Identity): string
	return info.deviceId .. " " .. info.inode .. " " .. info.uid .. " " .. info.modeText
end

function M.home_path(value: any): string?
	if type(value) ~= "string" then return nil end
	local home = string.gsub(value, "/+$", "")
	if not string.match(home, "^/[^%z\r\n]+$") or string.find(home, "//", 1, true)
		or string.find(home .. "/", "/%.%.?/") then return nil end
	return home
end

local function base_path(home: string): string
	return home .. "/.tern-glab"
end

-- Lease writers link their already-owned regular intent into the project
-- slot. Pruning competes on the same name with mkdir. Even an empty
-- directory is therefore an interrupted claim, never a healthy writer.
local function prune_path(home: string, host: string, project: string): string?
	local key = string.gsub(host .. "/" .. project, "[^%w_.%-]", function(byte)
		return string.format("%%%02X", string.byte(byte))
	end)
	if #key > 200 then return nil end -- no portable single-component fence
	return base_path(home) .. "/control/prune." .. key
end

local function fenced(home: string, host: string, project: string): boolean
	local path = prune_path(home, host, project)
	return path ~= nil and tern.fs.exists(path)
end

local function pruning(home: string, host: string, project: string): boolean
	local path = prune_path(home, host, project)
	if not path or not tern.fs.exists(path) then return false end
	-- This distinction is for reporting only. Writers and pruning must
	-- still win the physical slot; reading the token never grants access.
	local ok, bytes = pcall(tern.fs.read, path, 128)
	local id = if ok and type(bytes) == "string" then string.match(bytes, "^writer:([A-Za-z0-9]+)\n$") else nil
	if id and #id == ID_LENGTH then
		local owner = base_path(home) .. "/control/.use." .. id .. ".lock/intent"
		local read, token = pcall(tern.fs.read, owner, 128)
		if read and token == bytes then return false end
	end
	return tern.fs.exists(path)
end

function M.cleanup_interrupted(unit: Unit): boolean
	local home = M.home_path(tern.getenv("HOME"))
	return home ~= nil and pruning(home, unit.host, unit.project)
end

local function within(path: string, root: string): boolean
	return path == root or string.sub(path, 1, #root + 1) == root .. "/"
end

function M.contains(home: string, path: string): boolean
	local physical = M.home_path(home)
	return physical ~= nil and within(path, base_path(physical))
end

function M.contains_reserved(home: string, path: string): boolean
	local physical = M.home_path(home)
	if not physical then return false end
	local base = base_path(physical)
	return within(path, base .. "/managed") or within(path, base .. "/control")
end

local function check_home(home: string, cb: (Identity?) -> (), deadline: number?)
	local function owned(uid: string)
		run({ "pwd", "-P" }, function(physical)
			if physical ~= home .. "\n" then cb(nil); return end
			stat({ home }, function(infos)
				local info = if infos then infos[1] else nil
				-- Group/other write access would let someone replace the cache.
				cb(if info and is_dir(info, uid, nil, false) and bit32.band(info.mode, 18) == 0 then info else nil)
			end, deadline)
		end, home, nil, deadline)
	end
	if current_uid then owned(current_uid); return end
	run({ "id", "-u" }, function(out)
		local uid = if out then string.match(out, "^(%d+)\n$") else nil
		if not uid then cb(nil); return end
		current_uid = uid
		owned(uid)
	end, nil, nil, deadline)
end

local function private_dir(path: string, home: Identity, cb: (Identity?) -> ())
	local function verify()
		stat({ path }, function(infos)
			local info = if infos then infos[1] else nil
			cb(if info and is_dir(info, home.uid, home.deviceId, true) then info else nil)
		end)
	end
	if tern.fs.exists(path) then
		verify()
	else
		-- No -p: never create through a replaced or symlinked ancestor.
		run({ "mkdir", "-m", "700", path }, verify)
	end
end

local function valid_id(id: string): boolean
	return #id == ID_LENGTH and string.match(id, "^[A-Za-z0-9]+$") ~= nil
end

local function matches_unit(record: any, unit: Unit): boolean
	return type(record) == "table" and record.id == unit.id and record.host == unit.host
		and record.project == unit.project and record.root == unit.root
		and record.deviceId == unit.deviceId and record.inode == unit.inode
end

function M.repo_path(unit: Unit): string
	return unit.root .. "/repo"
end

function M.repo_from_common(home: string, common: string): string?
	local physical = M.home_path(home)
	if not physical then return nil end
	local prefix = base_path(physical) .. "/managed/"
	if string.sub(common, 1, #prefix) ~= prefix then return nil end
	local id = string.match(string.sub(common, #prefix + 1), "^([A-Za-z0-9]+)/repo/%.git$")
	return if id and valid_id(id) then prefix .. id .. "/repo" else nil
end

local function valid_marker(unit: Unit, path: string, info: Identity, home_id: Identity): boolean
	if math.floor(info.mode / 4096) ~= 8 or info.links ~= "1"
		or info.uid ~= home_id.uid or info.deviceId ~= home_id.deviceId then return false end
	local ok_read, bytes = pcall(tern.fs.read, path, 8192)
	if not ok_read or type(bytes) ~= "string" or #bytes >= 8192 then return false end
	local ok_decode, record = pcall(tern.json.decode, bytes)
	return ok_decode and matches_unit(record, unit)
end

local function verify_unit(unit: Unit, home: string, require_repo: boolean, cb: (boolean, Identity?, Identity?, Identity?, Identity?, Identity?) -> (), deadline: number?)
	local base = base_path(home)
	local managed = base .. "/managed"
	if not valid_id(unit.id) or unit.root ~= managed .. "/" .. unit.id then cb(false); return end
	check_home(home, function(home_id)
		if not home_id or (deadline and tern.now() >= deadline) then cb(false); return end
		local marker = unit.root .. "/" .. MARKER
		local paths = { base, managed, unit.root, marker }
		if require_repo then
			local repo = M.repo_path(unit)
			table.insert(paths, repo)
			table.insert(paths, repo .. "/.git")
			-- Maintenance validates every sibling in its bounded inventory.
			-- Do not first materialize an unbounded root listing in the VM.
			if not deadline then
				local ok, names = pcall(tern.fs.list, unit.root)
				if not ok then cb(false); return end
				if table.find(names, "repo.worktrees") then table.insert(paths, repo .. ".worktrees") end
			end
		end
		stat(paths, function(infos)
			if not infos then cb(false); return end
			for i, info in infos do
				if i ~= 4 and not is_dir(info, home_id.uid, home_id.deviceId, i < 4) then cb(false); return end
			end
			if infos[3].deviceId ~= unit.deviceId or infos[3].inode ~= unit.inode then cb(false); return end
			if deadline and tern.now() >= deadline then cb(false); return end
			cb(valid_marker(unit, marker, infos[4], home_id), home_id, infos[2], infos[3], infos[4], infos[6])
		end, deadline)
	end, deadline)
end

-- The creator captures the inode and writes its binding before returning
-- the reservation. A pathname alone is never proof, even on probe failure.
local RESERVE = [[
parent=$1
parent_id=$2
device=$3
uid=$4
mode=$5
template=$6
host=$7
project=$8
root_json_prefix=$9
shift 9
anchor "$parent" "$parent_id" || exit 1
umask 077
id=$(mktemp -d "$template")
case "$id" in *[!a-zA-Z0-9]*) exit 1 ;; esac
[ "${#id}" = "${#template}" ] && [ ! -L "./$id" ] || exit 1
cd -P "./$id"
[ "$(pwd -P)" = "$parent/$id" ]
record=$(dir_stat .)
set -- "$1" $record
[ "$#" = 6 ] && [ "$2" = "$device" ] && [ "$4" = "$uid" ] && [ "$5" = "$mode" ] || exit 1
# In a fresh empty directory, the noclobber write is the first claim.
# Do not touch an unexpected entry, including a symlink at the marker.
set +f
for entry in .[!.]* ..?* *; do
	if [ -e "$entry" ] || [ -L "$entry" ]; then exit 1; fi
done
set -C
printf '{"id":"%s","host":%s,"project":%s,"root":%s%s","deviceId":"%s","inode":"%s"}%s' \
	"$id" "$host" "$project" "$root_json_prefix" "$id" "$2" "$3" "$1" > .owner.json
anchor "$parent/$id" "$2 $3 $4 $5" || exit 1
[ "$(identity ..)" = "$parent_id" ]
printf '%s\n%s\n' "$id" "$record"
]]

function M.reserve(value: string, host: string, project: string, live: Live, cb: (Unit?, string?) -> ())
	local home = M.home_path(value)
	if not home then cb(nil, "home_unavailable"); return end
	if fenced(home, host, project) then cb(nil, "cleanup_interrupted"); return end
	local base = base_path(home)
	local managed = base .. "/managed"
	check_home(home, function(home_id)
		if not live() then cb(nil, "cancelled"); return end
		if not home_id then cb(nil, "home_unavailable"); return end
		private_dir(base, home_id, function(base_id)
			if not live() then cb(nil, "cancelled"); return end
			if not base_id then cb(nil, "home_unavailable"); return end
			private_dir(managed, home_id, function(managed_id)
				if not live() then cb(nil, "cancelled"); return end
				if not managed_id then cb(nil, "home_unavailable"); return end
				local root_json_prefix = string.sub(tern.json.encode(managed .. "/"), 1, -2)
				run(shell(RESERVE, {
					managed, identity_key(managed_id), home_id.deviceId, home_id.uid, managed_id.modeText,
					string.rep("X", ID_LENGTH), tern.json.encode(host), tern.json.encode(project), root_json_prefix, PROBE,
				}), function(out)
					local id: string?, record: string?
					if out then id, record = string.match(out, "^([A-Za-z0-9]+)\n([^\n]+)\n$") end
					local info = if record then parse_stat(record, bsd_stat == true) else nil
					if not id or not valid_id(id) or not info or not is_dir(info, home_id.uid, home_id.deviceId, true) then
						cb(nil, if live() then "home_unavailable" else "cancelled")
						return
					end
					local unit: Unit = table.freeze({ id = id, host = host, project = project, root = managed .. "/" .. id,
						deviceId = info.deviceId, inode = info.inode })
					reservations[unit] = { home = home, live = live }
					verify_unit(unit, home, false, function(owned)
						if not owned then
							reservations[unit] = nil
							cb(nil, "identity_unknown")
						elseif not live() then
							M.discard(unit)
							cb(nil, "cancelled")
						else
							cb(unit)
						end
					end)
				end, managed)
			end)
		end)
	end)
end

-- Each helper works below an identity-checked cwd. The read-only pass
-- bounds the deletion list; the destructive pass cannot discover new
-- entries or follow symlinks, and only unlinks files / rmdirs directories.
local RECLAIM_ROOT = [[
root=$1
root_id=$2
parent=$3
parent_id=$4
proof=$5
set -- $root_id
device=$1
uid=$3

check_root() {
	anchor "$root" "$root_id" &&
	[ "$(identity ..)" = "$parent_id" ] &&
	[ "$(identity "$parent")" = "$parent_id" ]
}
check_marker() {
	[ ! -L ./.owner.json ] && [ -f ./.owner.json ] || return 1
	record=$(dir_stat ./.owner.json) || return 1
	set -- $record
	[ "$#" = 5 ] && [ "$1" = "$device" ] && [ "$3" = "$uid" ] && [ "$5" = 1 ] || return 1
	printf '%s' "$proof" | cmp -s ./.owner.json - || return 1
	[ "$(dir_stat ./.owner.json)" = "$record" ] && check_root
}
check_root && check_marker || exit 1
mount=
if [ "$format" = gnu ]; then
	mount=$(stat -c '%m' -- .)
	case "$mount" in /*) ;; *) exit 1 ;; esac
fi
]]

local INVENTORY = RECLAIM_ROOT .. [[
find -P . -xdev -depth -mindepth 1 -exec /bin/sh -ec '
	format=$1
	mount=$2
	shift 2
	nl="
"
	cr=$(printf "\r")
	for path do
		case "$path" in *"$nl"*|*"$cr"*) exit 1 ;; esac
	done
	if [ "$format" = bsd ]; then exec stat -f "%d %i %u %Op %l %N" "$@"; fi
	points=$(stat -c "%m" -- "$@") || exit 1
	if printf "%s\n" "$points" | grep -Fvxq -- "$mount"; then exit 1; fi
	exec stat -c "%d %i %u %f %h %n" -- "$@"
' tern-glab-inventory "$format" "$mount" {} +
check_root || exit 1
printf 'end\n'
]]

local RECLAIM = RECLAIM_ROOT .. [[
complete=no
while IFS=' ' read -r d inode u mode links path; do
	if [ "$d" = end ]; then complete=yes; break; fi
	[ "$d" = "$device" ] && [ "$u" = "$uid" ] || exit 1
	case "$path" in
		./.owner.json) continue ;;
		./repo|./repo/*) ;;
		*) exit 1 ;;
	esac
	folder=${path%/*}
	name=./${path##*/}
	(
		cd -P "$folder"
		[ "$(pwd -P)" = "$root${folder#.}" ] && [ ! -L "$name" ] || exit 1
		if [ -n "$mount" ]; then
			[ "$(stat -c '%m' -- . "$name")" = "$mount
$mount" ] || exit 1
		fi
		current=$(dir_stat . "$name")
		set -- $current
		[ "$#" = 10 ] && [ "$1" = "$device" ] && [ "$3" = "$uid" ] &&
		[ "$6 $7 $8 $9" = "$d $inode $u $mode" ] || exit 1
		if [ -d "$name" ]; then rmdir "$name"
		elif [ -f "$name" ]; then rm "$name"
		else exit 1
		fi
	)
done
[ "$complete" = yes ] || exit 1
set +f
for top in .[!.]* ..?* *; do
	if [ "$top" != .owner.json ] && { [ -e "$top" ] || [ -L "$top" ]; }; then exit 1; fi
done
set -f
check_marker || exit 1
# Stop in the verified cwd. A parent-side rmdir could delete a replacement
# installed after the last identity check. Leave the empty, unmarked root.
rm ./.owner.json
]]

local function complete_inventory(text: string, unit: Unit, uid: string): boolean
	if #text > INVENTORY_MAX or string.sub(text, -4) ~= "end\n" then return false end
	local found_marker = false
	for line in string.gmatch(text, "([^\n]+)\n") do
		if line == "end" then break end
		local dev, _, owner, raw_mode, links, path = string.match(line, "^(%d+) (%d+) (%d+) (%x+) (%d+) (%.%/[^\r\n]+)$")
		local mode = if raw_mode then tonumber(raw_mode, if bsd_stat then 8 else 16) else nil
		if dev ~= unit.deviceId or owner ~= uid or not mode or not path then return false end
		local kind = math.floor(mode / 4096)
		if path == "./.owner.json" then
			if found_marker or kind ~= 8 or links ~= "1" then return false end
			found_marker = true
		elseif path == "./repo" then
			if kind ~= 4 then return false end
		elseif string.sub(path, 1, 7) == "./repo/" then
			if kind ~= 4 and kind ~= 8 then return false end
		else
			return false
		end
	end
	return found_marker
end

function M.discard(unit: Unit)
	local reservation = reservations[unit]
	if not reservation then return end
	reservations[unit] = nil
	verify_unit(unit, reservation.home, false, function(owned, home_id, managed_id)
		if not owned or not home_id or not managed_id then return end
		local managed = base_path(reservation.home) .. "/managed"
		local proof = string.format('{"id":"%s","host":%s,"project":%s,"root":%s,"deviceId":"%s","inode":"%s"}%s',
			unit.id, tern.json.encode(unit.host), tern.json.encode(unit.project), tern.json.encode(unit.root), unit.deviceId, unit.inode, PROBE)
		local args = {
			unit.root, unit.deviceId .. " " .. unit.inode .. " " .. home_id.uid .. " " .. managed_id.modeText,
			managed, identity_key(managed_id), proof,
		}
		run(shell(INVENTORY, args), function(out)
			if out and complete_inventory(out, unit, home_id.uid) then
				run(shell(RECLAIM, args), function() end, unit.root, out)
			end
		end, unit.root)
	end)
end

-- A legacy path and its replacement occupy the same slot. A string is
-- discovery history only; a Unit is an ownership record, given authority
-- solely by verify_unit. One KV write changes selection and provenance.
local function index(): { [string]: any }?
	local ok, value = pcall(tern.kv.get, "checkouts")
	if not ok then return nil end
	if value == nil then return {} end
	return if type(value) == "table" then value else nil
end

-- Successful removal retires the Unit, not the exclusion of the original
-- legacy checkout from persistent discovery. This hint grants no fallback.
local function displaced(value: any): boolean
	return type(value) == "table" and value.displaced == true and type(value.previousRepo) == "string"
		and value.id == nil and value.root == nil and value.status == nil
end

function M.legacy_path(host: string, project: string, include_previous: boolean?): string?
	local entries = index()
	local value = if entries then entries[host .. "/" .. project] else nil
	-- A displaced legacy checkout must not become a persistent recent
	-- or panel candidate. It is never an automatic fallback or owned.
	if include_previous and type(value) == "table" then value = value.previousRepo end
	return if type(value) == "string" and value ~= "" then value else nil
end

function M.lookup(host: string, project: string, cb: (Unit?, string?) -> ())
	local entries = index()
	if not entries then cb(nil, "registry_conflict"); return end
	local key = host .. "/" .. project
	local value = entries[key]
	local home = M.home_path(tern.getenv("HOME"))
	if (home and pruning(home, host, project)) or (type(value) == "table" and value.status ~= nil and value.status ~= "ready") then
		cb(nil, "cleanup_interrupted")
		return
	end
	if value == nil or type(value) == "string" or displaced(value) then cb(nil); return end
	if not home or type(value) ~= "table" or value.host ~= host or value.project ~= project
		or type(value.root) ~= "string" or type(value.id) ~= "string"
		or type(value.deviceId) ~= "string" or type(value.inode) ~= "string" then cb(nil, "identity_unknown"); return end
	local unit: Unit = value
	verify_unit(unit, home, true, function(owned)
		local current = index()
		if not current or not matches_unit(current[key], unit) then cb(nil, "registry_conflict"); return end
		if current[key].status ~= value.status or pruning(home, host, project) then cb(nil, "cleanup_interrupted"); return end
		cb(if owned then unit else nil, if owned then nil else "identity_unknown")
	end)
end

-- Prepare and verify a private owner inode before atomically linking it
-- at the shared name. link(1) never overwrites or enters an existing
-- directory. The child releases on explicit stdin close or VM exit.
local INDEX_GUARD = [[
control=$1
control_id=$2
token=$3
anchor "$control" "$control_id" || exit 1
umask 077
claim="./.index-owner.$token"
(set -C; printf '%s\n' "$token" > "$claim")
[ ! -L "$claim" ] && [ -f "$claim" ] || exit 1
claim_id=$(identity "$claim")
exec 3<"$claim"
reference="$claim"
if [ "$claim" -ef /dev/fd/3 ]; then reference=/dev/fd/3; fi
is_owner() {
	[ ! -L "$1" ] && [ -f "$1" ] && [ "$1" -ef "$reference" ] &&
	{ [ "$reference" != "$claim" ] || [ "$(identity "$claim")" = "$claim_id" ]; }
}
release() {
	if is_owner ./index.lock; then rm ./index.lock || return; fi
	if is_owner "$claim"; then rm "$claim"; fi
}
trap release EXIT
link "$claim" ./index.lock
is_owner ./index.lock || exit 1
printf '%s\n' "$token"
IFS= read -r _ || :
]]

local function with_index_lock(control: string, info: Identity, token: string, publish: () -> (boolean, string?), cb: (boolean, string?) -> (), deadline: number?)
	if deadline and tern.now() >= deadline then cb(false, "deadline"); return end
	local child: any
	local observed = false
	local saved, reason = false, "registry_conflict" :: string?
	local ok
	ok, child = pcall(tern.process.spawn, shell(INDEX_GUARD, { control, identity_key(info), token }), {
		cwd = control,
		env = { LC_ALL = "C" },
		stdout = function(line)
			if observed then return end
			observed = true
			if deadline and tern.now() >= deadline then
				pcall(function() child:close_stdin() end)
				return
			end
			local readable, owner = pcall(tern.fs.read, control .. "/index.lock", 128)
			if line == token and readable and owner == token .. "\n" then
				local completed, ok_save, why = pcall(publish)
				if completed then saved, reason = ok_save, why end
			end
			pcall(function() child:close_stdin() end)
		end,
		stderr = function() end,
		exit = function() cb(saved, reason) end,
	})
	if not ok then cb(false, "registry_conflict") end
end

-- Only registration of this VM's exact reservation can arm the one-shot
-- creation record. A later successful fetch may extend it, never create it.
local creating: { [Unit]: { snapshot: disposal.Published, gitIdentity: string } } = {}

function M.register(unit: Unit, previousRepo: string?, cb: (boolean, string?) -> (), initial: disposal.Published?, gitIdentity: string?)
	local reservation = reservations[unit]
	if not reservation then cb(false, "identity_unknown"); return end
	local function live(): boolean
		return reservations[unit] == reservation and reservation.live()
	end
	local home = reservation.home
	local control = base_path(home) .. "/control"
	local key = unit.host .. "/" .. unit.project
	local function inspected(safe: boolean)
		if not live() then cb(false, "cancelled"); return end
		if not safe then cb(false, "legacy_changed"); return end
		verify_unit(unit, home, true, function(owned, home_id, _, _, _, common)
			if not live() then cb(false, "cancelled"); return end
			if not owned or not home_id or (initial and (not common or gitIdentity ~= common.deviceId .. ":" .. common.inode)) then
				cb(false, "identity_unknown")
				return
			end
			private_dir(control, home_id, function(control_id)
				if not live() then cb(false, "cancelled"); return end
				if not control_id then cb(false, "home_unavailable"); return end
				-- No asynchronous inspection inside the exclusive section.
				with_index_lock(control, control_id, unit.id, function()
					if not live() then return false, "cancelled" end
					local entries = index()
					if not entries then return false, "registry_conflict" end
					local prior = entries[key]
					if prior ~= previousRepo and not (previousRepo == nil and displaced(prior)) then return false, "registry_conflict" end
					if fenced(home, unit.host, unit.project) then return false, "cleanup_interrupted" end
					local record: any = table.clone(unit)
					record.status = "ready"
					record.previousRepo = if displaced(prior) then prior.previousRepo else previousRepo
					entries[key] = record
					local saved = pcall(tern.kv.set, "checkouts", entries)
					if saved then reservations[unit] = nil end
					return saved, if saved then nil else "registry_conflict"
				end, function(saved, why)
					if not saved or not initial or not gitIdentity then cb(saved, why); return end
					-- Registration has committed: cancellation can no longer
					-- reclaim the checkout. If evidence cannot be persisted the
					-- unit remains usable but permanently ineligible.
					creating[unit] = { snapshot = initial, gitIdentity = gitIdentity }
					M.record_published(unit, initial, function() cb(true) end)
				end)
			end)
		end)
	end
	if previousRepo and live() then
		local url = "https://" .. unit.host .. "/" .. unit.project .. ".git"
		temporary_checkout.disposable(previousRepo, url, live, function(safe)
			if safe then inspected(true) else temporary_checkout.absent(previousRepo, live, inspected) end
		end, M.repo_path(unit), initial)
	else
		inspected(true)
	end
end

export type OwnerState = "active" | "closed" | "unknown"
export type Done = (boolean, string?) -> ()
export type Release = (Done) -> ()

type Guard = { root: string, args: { string }, release: Release, gitIdentity: string }
type Lease = { originPane: number, agentPane: number? }
type UseState = {
	unit: string,
	leases: { [string]: Lease },
	creation: string?,
	gitIdentity: string?,
	published: disposal.Published?,
}

local function creation(unit: Unit): string
	return "leased-clone-v1:" .. unit.deviceId .. ":" .. unit.inode
end

-- A read-only guard must not refresh the unit's root mtime. Only the
-- short state lock moves to private control; the transfer fence remains
-- independent and visible to the inventory. There is no stale-lock TTL.
local UNIT_ANCHOR = [[
lock=$1
shift
root=$1
root_id=$2
parent_id=$3
marker_id=$4
control=$5
control_id=$6
slot=$7
state=./.use.json
check_unit() {
	anchor "$root" "$root_id" &&
	[ "$(identity ..)" = "$parent_id" ] &&
	[ "$(identity "$root/..")" = "$parent_id" ] &&
	[ "$(identity ./.owner.json)" = "$marker_id" ] &&
	[ "$(identity "$control")" = "$control_id" ] &&
	[ ! -e ./.use.lock ] && [ ! -L ./.use.lock ]
}
check_unit || exit 1
]]

local ACQUIRE_UNIT = UNIT_ANCHOR .. [[
if failure=$(mkdir -m 700 "$lock" 2>&1); then
	[ -z "$failure" ] || exit 1
	[ ! -L "$lock" ] && [ -d "$lock" ] && check_unit || exit 1
	lock_id=$(identity "$lock")
	if [ -n "$slot" ]; then
		umask 077
		(set -C; printf 'writer:%s\n' "${root##*/}" > "$lock/intent")
		[ -f "$lock/intent" ] && [ ! -L "$lock/intent" ] || exit 1
		intent=$(identity "$lock/intent")
		if ! link "$lock/intent" "$slot"; then
			[ "$(identity "$lock")" = "$lock_id" ] && [ "$(identity "$lock/intent")" = "$intent" ] || exit 1
			rm "$lock/intent"
			rmdir "$lock"
			exit 1
		fi
		[ ! -L "$slot" ] && [ "$slot" -ef "$lock/intent" ] || exit 1
	fi
	printf '%s\n' "$lock_id"
else
	# Only a checked, same-owner private directory is ordinary contention.
	# A failed probe or an unexpected occupant must not become a retry.
	case "$failure" in *": File exists") ;; *) exit 1 ;; esac
	check_unit && [ ! -L "$lock" ] || exit 1
	if [ -d "$lock" ]; then
		owner=$(identity "$lock") || exit 1
		set -- $root_id $owner
		[ "$#" = 8 ] && [ "$1 $3 $4" = "$5 $7 $8" ] || exit 1
	# The legitimate contender can disappear between mkdir and this probe.
	elif [ -e "$lock" ]; then
		exit 1
	fi
	printf 'busy\n'
fi
]]

local GUARDED = UNIT_ANCHOR .. [[
[ ! -L "$lock" ] && [ -d "$lock" ] && [ "$(identity "$lock")" = "$8" ] || exit 1
if [ -n "$slot" ]; then
	[ ! -L "$slot" ] && [ ! -L "$lock/intent" ] && [ -f "$slot" ] && [ "$slot" -ef "$lock/intent" ] || exit 1
fi
usage=${9-}
set -- $root_id
device=$1
uid=$3
state_file() {
	[ ! -L "$state" ] && [ -f "$state" ] || return 1
	record=$(dir_stat "$state") || return 1
	set -- $record
	[ "$#" = 5 ] && [ "$1" = "$device" ] && [ "$3" = "$uid" ] && [ "$5" = 1 ]
}
]]

local READ_USE = GUARDED .. [[
if [ ! -e "$state" ] && [ ! -L "$state" ]; then
	printf '%s\n' -
else
	state_file
	size=$(wc -c < "$state")
	[ "$size" -le 65536 ]
	cat "$state"
fi
]]

-- The state inode's mtime is also the real-use marker. Non-use
-- transitions preserve its previous mtime (the T1 ownership marker is
-- the baseline for first use). Rename publishes both or neither.
local WRITE_USE = GUARDED .. [[
previous=./.owner.json
if [ -e "$state" ] || [ -L "$state" ]; then state_file; previous=$state; fi
umask 077
(set -C; cat > "$lock/next")
check_unit
if [ "$usage" = used ]; then
	touch "$lock/next"
else
	touch -r "$previous" "$lock/next"
fi
mv -f "$lock/next" "$state"
state_file
]]

local function with_guard(unit: Unit, acquired: (Guard?, string?) -> (), purpose: ("transfer" | "comparison")?, deadline: number?)
	local home = M.home_path(tern.getenv("HOME"))
	if not home then acquired(nil, "identity_unknown"); return end
	if pruning(home, unit.host, unit.project) then acquired(nil, "cleanup_interrupted"); return end
	verify_unit(unit, home, true, function(owned, _, parent, root, marker, common)
		if not owned or not parent or not root or not marker or not common then acquired(nil, "identity_unknown"); return end
		local control = base_path(home) .. "/control"
		stat({ control }, function(infos)
			if not infos or not is_dir(infos[1], root.uid, root.deviceId, true) then acquired(nil, "identity_unknown"); return end
			-- A maintenance comparison gets its own read guard, *never*
			-- the admission slot. Long project keys are not sweep candidates.
			local lock = if purpose == "transfer" then "./.fetch.lock"
				elseif purpose == "comparison" then control .. "/.sweep." .. unit.id .. ".lock"
				else control .. "/.use." .. unit.id .. ".lock"
			local slot = if purpose then "" else prune_path(home, unit.host, unit.project) or ""
			local args = { lock, unit.root, identity_key(root), identity_key(parent), identity_key(marker), control, identity_key(infos[1]), slot }
			run(shell(ACQUIRE_UNIT, args), function(out)
				if out == "busy\n" then acquired(nil, "lock_busy"); return end
				local lock_id = if out then string.match(out, "^(%d+ %d+ %d+ %x+)\n$") else nil
				if not lock_id then acquired(nil, "lock_unavailable"); return end
				table.insert(args, lock_id)
				local released = false
				local function release(done: Done)
					if released then done(false, "lock_already_released"); return end
					released = true
					run(shell(GUARDED .. [[
if [ -n "$slot" ]; then
	rm "$slot"
	rm "$lock/intent"
fi
rmdir "$lock"
]], args), function(result)
						done(result ~= nil, if result == nil then "lock_release_failed" else nil)
					end, unit.root)
				end
				if deadline and tern.now() >= deadline then
					release(function() acquired(nil, "deadline") end)
					return
				end
				local entries = index()
				local current = if entries then entries[unit.host .. "/" .. unit.project] else nil
				if pruning(home, unit.host, unit.project) or (type(current) == "table" and current.status ~= nil and current.status ~= "ready") then
					release(function() acquired(nil, "cleanup_interrupted") end)
					return
				end
				if not matches_unit(current, unit) then
					release(function() acquired(nil, "registry_conflict") end)
					return
				end
				acquired({ root = unit.root, args = args, release = release, gitIdentity = common.deviceId .. ":" .. common.inode })
			end, unit.root, nil, deadline)
		end, deadline)
	end, deadline)
end

function M.with_unit_lock(unit: Unit, acquired: (Release?, string?) -> ()): ()
	with_guard(unit, function(guard, reason)
		acquired(if guard then guard.release else nil, reason)
	end)
end

local function valid_pane(pane: number): boolean
	return pane > 0 and pane < 2 ^ 53 and pane == math.floor(pane)
end

local function valid_launch(id: string): boolean
	return #id > 0 and #id <= 64 and string.match(id, "^[A-Za-z0-9_-]+$") ~= nil
end

local function read_use(unit: Unit, out: string?): UseState?
	-- T1 units may never have had a state file. This is sufficient to
	-- record a new use, not proof of no prior user and never sweep eligibility.
	if out == "-\n" then return { unit = unit.id, leases = {} } end
	if not out or #out > 65536 then return nil end
	local ok, state = pcall(tern.json.decode, out)
	if not ok or type(state) ~= "table" or state.unit ~= unit.id or type(state.leases) ~= "table" then return nil end
	for key in state do
		if key ~= "unit" and key ~= "leases" and key ~= "creation" and key ~= "gitIdentity" and key ~= "published" then return nil end
	end
	if state.creation ~= nil or state.gitIdentity ~= nil or state.published ~= nil then
		if state.creation ~= creation(unit) or type(state.gitIdentity) ~= "string" or not string.match(state.gitIdentity, "^%d+:%d+$")
			or not disposal.valid_published(unit, state.published) then return nil end
	end
	for id, lease in state.leases do
		if type(id) ~= "string" or not valid_launch(id) or type(lease) ~= "table"
			or type(lease.originPane) ~= "number" or not valid_pane(lease.originPane)
			or (lease.agentPane ~= nil and (type(lease.agentPane) ~= "number"
				or not valid_pane(lease.agentPane) or lease.agentPane == lease.originPane)) then return nil end
		for key in lease do
			if key ~= "originPane" and key ~= "agentPane" then return nil end
		end
	end
	return state
end

-- The index drives round-robin selection, never a filesystem directory
-- listing. Cap even a malformed/oversized store before starting any I/O.
local REGISTRY_LIMIT = 2048
local cursor = ""
function M.sweep_candidate(): Unit?
	local entries = index()
	if not entries then return nil end
	local first, following = nil :: string?, nil :: string?
	local n = 0
	for key, record in entries do
		n += 1
		if n > REGISTRY_LIMIT then return nil end
		if type(key) ~= "string" or type(record) ~= "table" or record.status ~= "ready"
			or type(record.host) ~= "string" or type(record.project) ~= "string"
			or key ~= record.host .. "/" .. record.project or type(record.id) ~= "string" or not valid_id(record.id)
			or type(record.root) ~= "string" or type(record.deviceId) ~= "string" or type(record.inode) ~= "string" then continue end
		if not first or key < first then first = key end
		if key > cursor and (not following or key < following) then following = key end
	end
	local key = following or first
	if not key then return nil end
	cursor = key
	return entries[key]
end

local function unique_record(entries: { [string]: any }?, unit: Unit, status: string): boolean
	local key = unit.host .. "/" .. unit.project
	if not entries or not matches_unit(entries[key], unit) or entries[key].status ~= status then return false end
	local count = 0
	for other, value in entries do
		count += 1
		if count > REGISTRY_LIMIT then return false end
		if other == key then continue end
		if value == M.repo_path(unit) or (type(value) == "table" and (value.id == unit.id or value.root == unit.root
			or (value.deviceId == unit.deviceId and value.inode == unit.inode))) then return false end
	end
	return true
end

export type CleanupContext = {
	unit: Unit, home: string, control: string, fence: string, bsd: boolean, uid: string,
	homeId: string, baseId: string, controlId: string, parentId: string, rootId: string, markerId: string, gitIdentity: string,
	controlInfo: Identity,
}

function M.cleanup_context(unit: Unit, deadline: number, cb: (CleanupContext?) -> ())
	local home = M.home_path(tern.getenv("HOME"))
	if not home or not unique_record(index(), unit, "ready") then cb(nil); return end
	local fence = prune_path(home, unit.host, unit.project)
	if not fence or tern.fs.exists(fence) then cb(nil); return end
	verify_unit(unit, home, true, function(owned, owner, parent, root, marker, git)
		if not owned or not owner or not parent or not root or not marker or not git then cb(nil); return end
		local base = base_path(home)
		local control = base .. "/control"
		stat({ base, control }, function(infos)
			if not infos or not is_dir(infos[1], owner.uid, owner.deviceId, true)
				or not is_dir(infos[2], owner.uid, owner.deviceId, true) then cb(nil); return end
			cb({ unit = unit, home = home, control = control, fence = fence, bsd = bsd_stat == true, uid = owner.uid,
				homeId = identity_key(owner), baseId = identity_key(infos[1]), controlId = identity_key(infos[2]),
				parentId = identity_key(parent), rootId = identity_key(root), markerId = identity_key(marker),
				gitIdentity = git.deviceId .. ":" .. git.inode, controlInfo = infos[2] })
		end, deadline)
	end, deadline)
end

local VIEWER_STAT = [[
slot=$1
lock=$2
shift 2
available() {
	for path in "$slot" "$lock" ./.use.lock; do
		[ ! -e "$path" ] && [ ! -L "$path" ] || return 1
	done
}
available && dir_stat "$@" && available
]]

local function viewer_unit(id: string, root: string): Unit?
	local entries = index()
	if not entries then return nil end
	local count = 0
	for _, record in entries do
		count += 1
		if count > REGISTRY_LIMIT then return nil end
		if type(record) == "table" and record.status == "ready" and record.id == id and record.root == root
			and type(record.host) == "string" and type(record.project) == "string"
			and type(record.deviceId) == "string" and type(record.inode) == "string" then
			return record
		end
	end
	return nil
end

local function file_equals(path: string, expected: string): boolean
	local ok, bytes = pcall(tern.fs.read, path, #expected + 1)
	return ok and bytes == expected
end

-- A viewer can only observe an acknowledged use. It never acquires a
-- writer slot or records real use, and Git's remote is irrelevant here.
function M.viewer_lease(cwd: string, launch: string, agentPane: number, cb: (Unit?, number?) -> ()): ()
	local home = M.home_path(tern.getenv("HOME"))
	if not home or not valid_launch(launch) or not valid_pane(agentPane) then cb(nil, nil); return end
	local prefix = base_path(home) .. "/managed/"
	if string.sub(cwd, 1, #prefix) ~= prefix then cb(nil, nil); return end
	local id, tail = string.match(string.sub(cwd, #prefix + 1), "^([A-Za-z0-9]+)/([^%z\r\n]+)$")
	if not id or not valid_id(id) or not tail then cb(nil, nil); return end
	local name = string.match(tail, "^repo%.worktrees/([A-Za-z0-9_+%-]+)$")
	if tail ~= "repo" and not name then cb(nil, nil); return end
	local unit = viewer_unit(id, prefix .. id)
	if not unit then cb(nil, nil); return end
	local deadline = tern.now() + TIMEOUT_MS
	M.cleanup_context(unit, deadline, function(c)
		if not c then cb(nil, nil); return end
		local base = base_path(c.home)
		local repo = M.repo_path(unit)
		local common = repo .. "/.git"
		local marker = unit.root .. "/" .. MARKER
		local use = unit.root .. "/.use.json"
		local lock = c.control .. "/.use." .. unit.id .. ".lock"
		local args = { c.fence, lock, c.home, base, c.control, base .. "/managed", unit.root, marker, repo, common, use }
		local admin = if name then common .. "/worktrees/" .. name else nil
		if admin then
			table.insert(args, repo .. ".worktrees")
			table.insert(args, cwd)
			table.insert(args, common .. "/worktrees")
			table.insert(args, admin)
			table.insert(args, cwd .. "/.git")
			table.insert(args, admin .. "/gitdir")
			table.insert(args, admin .. "/commondir")
		end
		run(shell(VIEWER_STAT, args), function(out)
			local infos = parse_stats(out, #args - 2, c.bsd)
			if not infos or tern.now() >= deadline or not unique_record(index(), unit, "ready")
				or tern.fs.exists(c.fence) or tern.fs.exists(lock) or tern.fs.exists(unit.root .. "/.use.lock") then cb(nil, nil); return end
			for i, expected in { c.homeId, c.baseId, c.controlId, c.parentId, c.rootId, c.markerId } do
				if identity_key(infos[i]) ~= expected then cb(nil, nil); return end
			end
			local function owned_file(i: number): boolean
				local info = infos[i]
				return math.floor(info.mode / 4096) == 8 and info.links == "1"
					and info.uid == c.uid and info.deviceId == unit.deviceId
			end
			if not is_dir(infos[7], c.uid, unit.deviceId, false) or not is_dir(infos[8], c.uid, unit.deviceId, false)
				or infos[8].deviceId .. ":" .. infos[8].inode ~= c.gitIdentity
				or not owned_file(9) or infos[9].mode % 4096 ~= 384 -- 0600
				or not valid_marker(unit, marker, infos[6], infos[1]) then cb(nil, nil); return end
			if admin then
				for i = 10, 13 do
					if not is_dir(infos[i], c.uid, unit.deviceId, false) then cb(nil, nil); return end
				end
				-- Check the gitfile and its reverse link. Merely sharing a
				-- directory name or pointing at the same Git dir isn't enough.
				if not owned_file(14) or not owned_file(15) or not owned_file(16)
					or not file_equals(cwd .. "/.git", "gitdir: " .. admin .. "\n")
					or not file_equals(admin .. "/gitdir", cwd .. "/.git\n")
					or not file_equals(admin .. "/commondir", "../..\n") then cb(nil, nil); return end
			end
			local ok, bytes = pcall(tern.fs.read, use, 65537)
			local state = if ok and type(bytes) == "string" then read_use(unit, bytes) else nil
			local lease = if state then state.leases[launch] else nil
			if not state or not lease or lease.agentPane ~= agentPane
				or (state.gitIdentity ~= nil and state.gitIdentity ~= c.gitIdentity) then cb(nil, nil); return end
			for other, owned in state.leases do
				if other ~= launch and owned.agentPane == agentPane then cb(nil, nil); return end
			end
			cb(unit, lease.originPane)
		end, unit.root, nil, deadline)
	end)
end

function M.cleanup_state(c: CleanupContext, status: string): (disposal.Published?, string?)
	if not unique_record(index(), c.unit, status) then return nil end
	local ok, bytes = pcall(tern.fs.read, c.unit.root .. "/.use.json", 65537)
	if not ok or type(bytes) ~= "string" then return nil end
	local state = read_use(c.unit, bytes)
	if not state or next(state.leases) or state.creation ~= creation(c.unit) or state.gitIdentity ~= c.gitIdentity then return nil end
	return state.published, bytes
end

-- An admission announced in this VM invalidates even a comparison which
-- already has the old bytes in its pipe. Across VMs, exclusive mkdir on
-- the project slot and the state inode check arbitrate the actual commit.
local admissions = 0
function M.guard_cleanup(c: CleanupContext, expected: string, deadline: number, cb: (string?, string?, Release?, Live?) -> ())
	local observed = admissions
	local function current(): boolean
		if tern.now() >= deadline or admissions ~= observed or tern.fs.exists(c.fence) then return false end
		local published, bytes = M.cleanup_state(c, "ready")
		return published ~= nil and bytes == expected
	end
	with_guard(c.unit, function(guard)
		if not guard then cb(nil); return end
		local args = guard.args
		if not current() or guard.gitIdentity ~= c.gitIdentity
			or args[3] ~= c.rootId or args[4] ~= c.parentId or args[5] ~= c.markerId or args[7] ~= c.controlId then
			guard.release(function() cb(nil) end)
			return
		end
		cb(args[1], args[9], guard.release, current)
	end, "comparison", deadline)
end

-- A foreground take can arrive after dispatch, before the child reports
-- a sealed claim. Only that short in-flight operation may hand the slot
-- back, before KV publication or any checkout effect. The take has not
-- started its transaction yet; there is no lock retry or stale timeout.
type Admission = (boolean) -> ()
type Handoff = { unit: Unit, pending: Admission? }
local claiming: { [string]: Handoff } = {}

function M.arm_claim(c: CleanupContext): () -> Admission?
	local key = c.unit.host .. "/" .. c.unit.project
	local owner: Handoff = { unit = c.unit }
	claiming[key] = owner
	return function()
		if claiming[key] ~= owner then return nil end
		claiming[key] = nil
		return owner.pending
	end
end

function M.pruning_registered(c: CleanupContext): boolean
	return unique_record(index(), c.unit, "pruning") and tern.fs.exists(c.fence .. "/record")
end

-- The private project fence already exists on every transition here.
-- A stale or missing KV value can deny progress, never confer deletion.
function M.publish_cleanup(c: CleanupContext, status: "pruning" | "interrupted" | "removed", deadline: number, cb: Done)
	local unit = c.unit
	with_index_lock(c.control, c.controlInfo, unit.id, function()
		local entries = index()
		local key = unit.host .. "/" .. unit.project
		if not entries or not tern.fs.exists(c.fence .. "/record") then return false, "registry_conflict" end
		local expected = if status == "pruning" then "ready" else "pruning"
		if not unique_record(entries, unit, expected) then return false, "registry_conflict" end
		if status == "removed" then
			local previous = entries[key].previousRepo
			entries[key] = if type(previous) == "string" then { displaced = true, previousRepo = previous } else nil
		else
			entries[key].status = status
			entries[key].quarantine = c.fence .. "/unit"
		end
		local saved = pcall(tern.kv.set, "checkouts", entries)
		return saved, if saved then nil else "registry_conflict"
	end, cb, deadline)
end

type Update = (UseState, Lease?, boolean, string) -> (boolean, string?)
local function update_use(unit: Unit, launch: string?, mark_used: boolean, update: Update, done: Done, touch_only: boolean?)
	if launch and not valid_launch(launch) then done(false, "invalid_launch"); return end
	with_guard(unit, function(guard, reason)
		if not guard then done(false, reason); return end
		local function complete(ok: boolean, why: string?)
			guard.release(function(released, err)
				if not released then done(false, err) else done(ok, why) end
			end)
		end
		run(shell(READ_USE, guard.args), function(out)
			local state = read_use(unit, out)
			if not state then complete(false, "lease_unknown"); return end
			local changed, why = update(state, if launch then state.leases[launch] else nil, out == "-\n", guard.gitIdentity)
			if not changed then complete(false, why); return end
			if touch_only then
				run(shell(GUARDED .. "state_file && touch \"$state\"\n", guard.args), function(touched)
					complete(touched ~= nil, if touched == nil then "lease_write_failed" else nil)
				end, guard.root)
				return
			end
			local bytes = tern.json.encode(state)
			if #bytes > 65536 then complete(false, "lease_limit"); return end
			table.insert(guard.args, if mark_used then "used" else "unchanged")
			run(shell(WRITE_USE, guard.args), function(wrote)
				complete(wrote ~= nil, if wrote == nil then "lease_write_failed" else nil)
			end, guard.root, bytes)
		end, guard.root)
	end)
end

-- The unit's own lock and atomic state publication serialize this with
-- lease changes, independent of writers of other keys in the shared KV.
function M.record_published(unit: Unit, snapshot: disposal.Published, done: Done): ()
	local first = creating[unit]
	creating[unit] = nil
	update_use(unit, nil, false, function(state, _, missing, gitIdentity)
		if not disposal.valid_published(unit, snapshot) then return false, "publication_unknown" end
		if first then
			if not missing or first.snapshot ~= snapshot or first.gitIdentity ~= gitIdentity then return false, "creation_unknown" end
			state.creation = creation(unit)
			state.gitIdentity = first.gitIdentity
			state.published = snapshot
			return true
		end
		local prior = state.published
		if not prior or state.creation ~= creation(unit) or state.gitIdentity ~= gitIdentity or prior.origin ~= snapshot.origin
			or #snapshot.tips ~= 1 or next(snapshot.tags) ~= nil then return false, "creation_unknown" end
		local value = snapshot.tips[1]
		if table.find(prior.tips, value) then return false, "already_recorded" end
		table.insert(prior.tips, value)
		return true
	end, done)
end

type Fetch = ((boolean, string?) -> (), boolean?) -> ()
function M.observe_fetch(unit: Unit, trusted: Live)
	return function(root: string, remote: string, branch: string, fetch: Fetch, done: (boolean) -> ())
		if root ~= M.repo_path(unit) or remote ~= "origin" or not trusted() then fetch(done); return end
		-- Serialize attributed transfers through both post-fetch checks.
		-- A contender may fetch normally, but can't mint evidence or
		-- substitute an OID for the one in the original child's report.
		with_guard(unit, function(guard, reason)
			if reason == "cleanup_interrupted" then done(true); return end
			if not guard then fetch(done); return end
			local function release(failed: boolean)
				guard.release(function() done(failed) end)
			end
			disposal.can_observe_fetch(unit, function(bound)
				if not bound or not trusted() then
					guard.release(function() fetch(done) end)
					return
				end
				fetch(function(failed, report)
					if failed or not report or not trusted() then release(failed); return end
					disposal.fetched(unit, branch, report, function(snapshot)
						if not snapshot or not trusted() then release(false); return end
						-- Verify ownership through release before committing the
						-- immutable observation. Publication rereads current leases
						-- under the ordinary short state guard; contention skips it.
						guard.release(function(released)
							if not released or not trusted() then done(false); return end
							M.record_published(unit, snapshot, function() done(false) end)
						end)
					end)
				end, true)
			end)
		end, "transfer")
	end
end

function M.begin_use(unit: Unit, launch: string, originPane: number, done: Done): ()
	if not valid_pane(originPane) then done(false, "invalid_origin"); return end
	admissions += 1
	local function admit(available: boolean)
		if not available then done(false, "cleanup_interrupted"); return end
		update_use(unit, launch, false, function(state, lease)
			if lease then return false, "launch_already_leased" end
			state.leases[launch] = { originPane = originPane }
			return true
		end, done)
	end
	local owner = claiming[unit.host .. "/" .. unit.project]
	if owner and matches_unit(owner.unit, unit) then
		if owner.pending then done(false, "lock_busy") else owner.pending = admit end
		return
	end
	admit(true)
end

function M.bind_agent(unit: Unit, launch: string, agentPane: number, done: Done): ()
	if not valid_pane(agentPane) then done(false, "invalid_agent"); return end
	update_use(unit, launch, true, function(_, lease)
		if not lease or lease.agentPane ~= nil or lease.originPane == agentPane then return false, "owner_mismatch" end
		lease.agentPane = agentPane
		return true
	end, done)
end

function M.note_use(unit: Unit, launch: string, done: Done): ()
	update_use(unit, launch, true, function(_, lease)
		return lease ~= nil, if lease == nil then "owner_mismatch" else nil
	end, done, true)
end

local function finish_use(unit: Unit, launch: string, agentPane: number?, pending_only: boolean, mark_used: boolean, done: Done)
	update_use(unit, launch, mark_used, function(state, lease)
		if not lease or (pending_only and lease.agentPane ~= nil)
			or (agentPane ~= nil and lease.agentPane ~= agentPane) then return false, "owner_mismatch" end
		state.leases[launch] = nil
		return true
	end, done)
end

function M.end_use(unit: Unit, launch: string, observed: OwnerState, done: Done): ()
	if observed ~= "closed" then done(false, "owner_unconfirmed"); return end
	finish_use(unit, launch, nil, false, true, done)
end

-- Call only with a correlated host exit. The durable pane must also match.
function M.end_agent(unit: Unit, launch: string, agentPane: number, done: Done): ()
	finish_use(unit, launch, agentPane, false, true, done)
end

-- A confirmed no-start before handoff (or a correlated window refusal)
-- is not itself real checkout use.
function M.cancel_use(unit: Unit, launch: string, done: Done): ()
	finish_use(unit, launch, nil, true, false, done)
end

return M
