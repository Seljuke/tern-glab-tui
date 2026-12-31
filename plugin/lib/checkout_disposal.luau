--!strict
-- Publication is a fact about a completed transfer, never about a branch
-- name in an existing repository. All commands in this module are offline.
local git_argv = require("./git_argv")
local url = require("./url")
local M = {}

export type Published = { origin: string, tips: { string }, tags: { [string]: string } }
export type DisposalProof = { worktrees: { string }, gitIdentity: string }
type Unit = { root: string, host: string, project: string }
type ProofCallback = (DisposalProof?, string?) -> ()
type Output = (string?) -> ()
type Tree = { path: string, admin: string, head: string, branch: string? }
type History = { oids: { [string]: boolean }, refs: { [string]: string }, trees: { Tree }, identity: string }
local LIMIT = 1048576
local MAX_OIDS = 8192
local MAX_TREES = 64

-- Only maintenance supplies a round deadline. Carry it with this call
-- chain, never in module state shared with launches and clone/fetch proofs.
local function run(cwd: string, argv: { string }, done: Output, stdin: string?, deadline: number?)
	local timeout = if deadline then math.min(3500, deadline - tern.now()) else 3500
	if timeout <= 0 then done(nil); return end
	local ok = pcall(tern.process.run, argv, {
		cwd = cwd, timeout_ms = timeout, stdin = stdin,
		env = { LC_ALL = "C", GIT_TERMINAL_PROMPT = "0", GIT_NO_LAZY_FETCH = "1", GIT_ALLOW_PROTOCOL = "",
			GIT_OPTIONAL_LOCKS = "0", GIT_NO_REPLACE_OBJECTS = "1" },
	}, function(r)
		-- Stay well below the host's capture boundary. Git sometimes warns
		-- about a broken ref or a failed traversal but still exits zero.
		done(if r.status == 0 and not r.timed_out and r.stderr == "" and #r.stdout < LIMIT
			and (not deadline or tern.now() < deadline) then r.stdout else nil)
	end)
	if not ok then done(nil) end
end

local function git(cwd: string, args: { string }, done: Output, stdin: string?, deadline: number?)
	local options = { "--no-optional-locks", "--no-replace-objects", "-c", "core.fsmonitor=false", "-c", "core.untrackedCache=false",
		"-c", "core.commitGraph=false", "-c", "core.hooksPath=/dev/null", "-c", "core.fileMode=true" }
	for _, arg in args do table.insert(options, arg) end
	run(cwd, git_argv.trusted_argv("git", options), done, stdin, deadline)
end

local function oid(s: any): boolean
	return type(s) == "string" and (#s == 40 or #s == 64) and string.match(s, "^[0-9a-f]+$") ~= nil and not string.match(s, "^0+$")
end

local function refname(s: string): boolean
	return #s <= 1024 and string.match(s, "^refs/[A-Za-z0-9_+./%-]+$") ~= nil and not string.find(s, "..", 1, true)
		and not string.find(s, "//", 1, true) and not string.find(s, "/.", 1, true) and not string.match(s, "[./]$")
		and not string.find(s .. "/", ".lock/", 1, true)
end

local function origin(unit: Unit): string
	return "https://" .. unit.host .. "/" .. unit.project .. ".git"
end

function M.valid_published(unit: Unit, snapshot: any): boolean
	if type(snapshot) ~= "table" or snapshot.origin ~= origin(unit) or type(snapshot.tips) ~= "table"
		or type(snapshot.tags) ~= "table" or #snapshot.tips == 0 or #snapshot.tips > MAX_OIDS then return false end
	local parsed = url.parse_git_remote(snapshot.origin)
	if not parsed or parsed.host ~= unit.host or parsed.project_path ~= unit.project then return false end
	for key in snapshot do
		if key ~= "origin" and key ~= "tips" and key ~= "tags" then return false end
	end
	local count = 0
	for i, tip in snapshot.tips do
		if type(i) ~= "number" or i < 1 or i > #snapshot.tips or i % 1 ~= 0 or not oid(tip) then return false end
		count += 1
	end
	if count ~= #snapshot.tips then return false end
	for name, value in snapshot.tags do
		if type(name) ~= "string" or not refname(name) or not string.match(name, "^refs/tags/.") or not oid(value) then return false end
	end
	return true
end

-- git_argv drops repository-location overrides. Do not attest a transfer
-- made with other inherited overrides that can silently change its source,
-- graph or configuration. A rejected transfer can still serve a launch.
local function trustworthy_environment(): boolean
	for _, key in { "GIT_CONFIG", "GIT_CONFIG_COUNT", "GIT_CONFIG_PARAMETERS", "GIT_SHALLOW_FILE", "GIT_GRAFT_FILE",
		"GIT_REPLACE_REF_BASE", "GIT_TEMPLATE_DIR", "GIT_SSL_NO_VERIFY", "GIT_ATTR_SOURCE", "GIT_QUARANTINE_PATH" } do
		if tern.getenv(key) ~= nil then return false end
	end
	return true
end

-- Read unmodified effective configuration (no inspection -c overrides).
-- Reject rewrite and remote-helper substitution even if a secondary URL
-- happens to match. Never retain config values, output or diagnostics.
local function binding(cwd: string, expected: string?, legacy: boolean, done: (boolean) -> (), deadline: number?)
	if not trustworthy_environment() then done(false); return end
	local args = { "config", "--null", "--list", "--includes" }
	run(cwd, git_argv.trusted_argv("git", args), function(out)
		if not out or (out ~= "" and string.sub(out, -1) ~= "\0") then done(false); return end
		local found = false
		for item in string.gmatch(out, "([^%z]+)%z") do
			local key, value = string.match(item, "^([^\n]+)\n(.*)$")
			key = key or item
			if key == "remote.origin.url" then
				if found or value ~= expected then done(false); return end
				found = true
			elseif string.match(key, "^url%..+%.insteadof$") or key == "remote.origin.vcs" or key == "remote.origin.uploadpack"
				or key == "core.alternaterefscommand" or key == "core.worktree" or key == "core.sparsecheckout" or key == "core.ignorestat"
				or key == "core.hookspath" or key == "init.templatedir" or key == "extensions.worktreeconfig"
				or key == "extensions.refstorage" or string.match(key, "^filter%..+%.clean$") or string.match(key, "^filter%..+%.process$")
				or (string.match(key, "^http%..*sslverify$") and value ~= "true")
				or (string.match(key, "^http%..*followredirects$") and value ~= "false")
				or (not legacy and (string.match(key, "^remote%..+%.promisor$") or string.match(key, "^remote%..+%.partialclonefilter$")
					or key == "extensions.partialclone")) then done(false); return end
		end
		if not expected then done(true); return end
		if not found then done(false); return end
		git(cwd, { "remote", "get-url", "--all", "origin" }, function(effective) done(effective == expected .. "\n") end, nil, deadline)
	end, nil, deadline)
end

function M.before_clone(done: (boolean) -> ())
	binding(tern.plugin.data, nil, false, done)
end

-- A bounded files-backend inventory. Git's reflog walkers silently skip
-- unreadable, malformed and some orphaned logs. Inspect both columns of
-- every raw record, including each linked worktree's private metadata.
-- No path emitted by Git is interpolated in shell source or used as an option.
local METADATA = [[
[ "$(pwd -P)" = "$1" ] && [ -d .git ] && [ ! -L .git ] || exit 1
if stat -c '%d:%i' -- .git >/dev/null 2>&1; then
	identity() { stat -c '%d:%i' -- .git; }
else
	identity() { stat -f '%d:%i' .git; }
fi
before=$(identity)
printf '%s\0' "$before"
find -P .git -xdev \
  \( ! -type d ! -type f -o -name '*.lock' -o -name alternates -o -name http-alternates -o -name grafts -o -name shallow \) -print0 -o \
  \( -path '.git/objects/*' ! -name '*.promisor' \) -o \
  \( -exec /bin/sh -ec '
	for f do
		case "$f" in *[!a-zA-Z0-9_+./-]*) exit 1 ;; esac
		[ ! -L "$f" ] && [ -r "$f" ] || exit 1
		if [ -d "$f" ]; then printf "D %s\0" "$f"; continue; fi
		[ -f "$f" ] || exit 1
		case "$f" in
			.git/config|.git/description|.git/info/exclude|.git/info/refs|.git/hooks/*.sample|.git/index|.git/worktrees/*/index|*.promisor)
				printf "F %s\0" "$f" ;;
			*)
				size=$(wc -c <"$f")
				[ "$size" -le 1048576 ] || exit 1
				printf "R %s %d\0" "$f" "$size"
				cat "$f"
				printf "\0" ;;
		esac
	done
' tern-glab-history {} + \)
[ "$(identity)" = "$before" ] && [ "$(pwd -P)" = "$1" ] || exit 1
printf 'end\0'
]]

type Files = { [string]: { kind: string, bytes: string } }

local function contents(files: Files, path: string): string?
	local node = files[path]
	return if node and node.kind == "R" then node.bytes else nil
end
local function inventory(out: string?): (Files?, string?)
	if not out then return nil end
	local identity, p = string.match(out, "^(%d+:%d+)%z()")
	if not identity or not p then return nil end
	local files: Files = {}
	while p <= #out do
		local stop = string.find(out, "\0", p, true)
		if not stop then return nil end
		local entry = string.sub(out, p, stop - 1)
		p = stop + 1
		if entry == "end" and stop == #out then return files, identity end
		local kind, path, size = string.match(entry, "^([DFR]) %.git/([A-Za-z0-9_+./%-]+) ?(%d*)$")
		if entry == "D .git" then continue end
		if not kind or not path or files[path] then return nil end
		if kind == "R" then
			local n = tonumber(size)
			if not n or n == 0 or p + n > #out or string.find(out, "\0", p, true) ~= p + n then return nil end
			files[path] = { kind = kind, bytes = string.sub(out, p, p + n - 1) }
			p += n + 1
		else files[path] = { kind = kind, bytes = "" } end
	end
	return nil
end

local function trees(repo: string, out: string?, legacy: boolean): { Tree }?
	if not out then return nil end
	local result: { Tree } = {}
	local seen: { [string]: boolean } = {}
	local p = 1
	while p <= #out do
		local first, last, path, head, mode = string.find(out, "worktree ([^%z]+)%zHEAD ([0-9a-f]+)%z([^%z]+)%z%z", p)
		if first ~= p or not last or not path or not oid(head) or seen[path] or #result >= MAX_TREES then return nil end
		local branch = string.match(mode, "^branch (refs/heads/.+)$")
		if (not branch or not refname(branch)) and mode ~= "detached" then return nil end
		local admin = ""
		if #result == 0 then
			if path ~= repo or (legacy and not branch) then return nil end
		else
			local name = string.match(path, "/([A-Za-z0-9_+%-]+)$")
			if legacy or not name or path ~= repo .. ".worktrees/" .. name then return nil end
			admin = "worktrees/" .. name .. "/"
		end
		seen[path] = true
		table.insert(result, { path = path, head = head, branch = branch, admin = admin })
		p = last + 1
	end
	return if #result > 0 then result else nil
end

local function reflog(bytes: string, oids: { [string]: boolean }): boolean
	if string.sub(bytes, -1) ~= "\n" then return false end
	for line in string.gmatch(bytes, "([^\n]*)\n") do
		local old, new, message = string.match(line, "^([0-9a-f]+) ([0-9a-f]+) [^<>\r\n]* <[^<>\r\n]*> %d+ [+-]%d%d%d%d([^\r]*)$")
		if not old or not new or #old ~= #new or not oid(new) or (message ~= "" and string.sub(message, 1, 1) ~= "\t") then return false end
		if not string.match(old, "^0+$") then oids[old] = true end
		oids[new] = true
	end
	return true
end

local function add_ref(history: History, name: string, value: string, tags: { [string]: string }?): boolean
	if not oid(value) or not refname(name) then return false end
	if string.match(name, "^refs/tags/.") then
		if tags and tags[name] ~= value then return false end
	elseif string.match(name, "^refs/heads/.") or string.match(name, "^refs/remotes/origin/.") then
		history.oids[value] = true
	else return false end
	history.refs[name] = value
	return true
end

local function parse_metadata(files: Files, h: History, published: Published?, legacy: boolean): boolean
	local tags = if published then published.tags else nil
	local packed = contents(files, "packed-refs")
	if packed then
		if string.sub(packed, -1) ~= "\n" then return false end
		for line in string.gmatch(packed, "([^\n]*)\n") do
			if string.match(line, "^# pack%-refs with: ") then continue end
			if string.sub(line, 1, 1) == "^" and oid(string.sub(line, 2)) then continue end
			local value, name = string.match(line, "^([0-9a-f]+) (refs/.+)$")
			if not name or h.refs[name] or not add_ref(h, name, value, tags) then return false end
		end
	end
	-- Dissociation can generate info/refs for dumb transports. It is a
	-- derived cache, not a ref store: never read it into the witness.
	local allowed = { config = true, description = true, ["info/exclude"] = true, ["info/refs"] = true, ["packed-refs"] = true }
	local dirs = { refs = true, logs = true, objects = true, hooks = true, info = true, worktrees = true }
	for _, tree in h.trees do
		local base = tree.admin
		local head = if tree.branch then "ref: " .. tree.branch else tree.head
		local index = files[base .. "index"]
		if contents(files, base .. "HEAD") ~= head .. "\n" or not index or index.kind ~= "F"
			or not contents(files, base .. "logs/HEAD") then return false end
		h.oids[tree.head] = true
		allowed[base .. "HEAD"] = true
		allowed[base .. "index"] = true
		if base ~= "" then
			if contents(files, base .. "gitdir") ~= tree.path .. "/.git\n" or contents(files, base .. "commondir") ~= "../..\n" then return false end
			allowed[base .. "gitdir"] = true
			allowed[base .. "commondir"] = true
			dirs[string.sub(base, 1, -2)] = true
			dirs[base .. "logs"] = true
			dirs[base .. "refs"] = true
		end
		for _, name in { "ORIG_HEAD", "FETCH_HEAD" } do
			local bytes = contents(files, base .. name)
			if not bytes then continue end
			if string.sub(bytes, -1) ~= "\n" then return false end
			for line in string.gmatch(bytes, "([^\n]*)\n") do
				local value = if name == "ORIG_HEAD" then line else string.match(line, "^([0-9a-f]+)\t[^\t]*\t.+$")
				if not value or not oid(value) then return false end
				h.oids[value] = true
			end
			allowed[base .. name] = true
		end
	end
	local origin_head: string? = nil
	for path, node in files do
		local bytes = node.bytes
		if node.kind == "D" then
			if not dirs[path] and not string.match(path, "^refs/") and not string.match(path, "^logs/refs") then return false end
		elseif allowed[path] or string.match(path, "^hooks/[^/]+%.sample$") then continue
		elseif legacy and string.match(path, "^objects/pack/pack%-[0-9a-f]+%.promisor$") then continue
		elseif string.match(path, "^logs/") or string.match(path, "^worktrees/[^/]+/logs/HEAD$") then
			if not reflog(bytes, h.oids) then return false end
		elseif path == "refs/remotes/origin/HEAD" then
			origin_head = string.match(bytes, "^ref: (refs/remotes/origin/[^\n]+)\n$")
			if not origin_head or not refname(origin_head) then return false end
		elseif string.match(path, "^refs/") then
			local value = string.match(bytes, "^([0-9a-f]+)\n$")
			if not value or not add_ref(h, path, value, tags) then return false end
		else return false end
	end
	if origin_head then
		if not h.refs[origin_head] then return false end
		h.refs["refs/remotes/origin/HEAD"] = h.refs[origin_head]
	end
	for _, tree in h.trees do
		if tree.branch and h.refs[tree.branch] ~= tree.head then return false end
	end
	return true
end

local REFS = { "for-each-ref", "--format=%(refname)%09%(objectname)%09%(objecttype)%09%(symref)" }
local function refs_match(h: History, out: string?): boolean
	if not out or string.sub(out, -1) ~= "\n" then return false end
	local seen: { [string]: boolean } = {}
	for line in string.gmatch(out, "([^\n]*)\n") do
		local name, value, kind, target = string.match(line, "^([^\t]+)\t([0-9a-f]+)\t([a-z]+)\t([^\t]*)$")
		if not name or seen[name] or h.refs[name] ~= value then return false end
		if kind ~= "commit" and (kind ~= "tag" or not string.match(name, "^refs/tags/")) then return false end
		if target ~= "" and (name ~= "refs/remotes/origin/HEAD" or h.refs[target] ~= value) then return false end
		seen[name] = true
	end
	for name in h.refs do if not seen[name] then return false end end
	return true
end

local function inspect_history(repo: string, expected: string, published: Published?, legacy: boolean, done: (History?) -> (), deadline: number?)
	binding(repo, expected, legacy, function(bound)
		if not bound then done(nil); return end
		git(repo, { "worktree", "list", "--porcelain", "-z" }, function(out)
			local list = trees(repo, out, legacy)
			if not list then done(nil); return end
			run(repo, { "/bin/sh", "-ec", METADATA, "tern-glab-inventory", repo }, function(raw)
				local files, identity = inventory(raw)
				if not files or not identity then done(nil); return end
				local h: History = { oids = {}, refs = {}, trees = list, identity = identity }
				if not parse_metadata(files, h, published, legacy) then done(nil); return end
				if not legacy and not published then
					-- clone installs the advertised heads and tags in packed-refs.
					-- A later loose tracking/tag override or extra history is not
					-- the initial transfer, even inside the reserved directory.
					local first, source = string.match(files["logs/HEAD"].bytes, "^0+ ([0-9a-f]+) [^\n]+\tclone: from ([^\n]+)\n$")
					if first ~= list[1].head or source ~= expected or not contents(files, "packed-refs") then done(nil); return end
					for name, node in files do
						if node.kind ~= "D" and (string.match(name, "^refs/tags/") or
							(string.match(name, "^refs/remotes/") and name ~= "refs/remotes/origin/HEAD")) then done(nil); return end
					end
				end
				git(repo, REFS, function(refs) done(if refs_match(h, refs) then h else nil) end, nil, deadline)
			end, nil, deadline)
		end, nil, deadline)
	end, deadline)
end

-- Capture only while the private initial clone is still unpublished. This
-- path is never called by lookup, fetch, or disposal of a managed unit.
local function snapshot(expected: string, h: History): Published?
	local tips: { string } = {}
	local tags: { [string]: string } = {}
	local seen: { [string]: boolean } = {}
	for name, value in h.refs do
		if string.match(name, "^refs/remotes/origin/") and not seen[value] then
			seen[value] = true
			table.insert(tips, value)
		elseif string.match(name, "^refs/tags/") then tags[name] = value end
	end
	if #tips == 0 or #tips > MAX_OIDS then return nil end
	return { origin = expected, tips = tips, tags = tags }
end

function M.capture_clone(unit: Unit, done: (Published?, string?) -> ())
	local repo, expected = unit.root .. "/repo", origin(unit)
	inspect_history(repo, expected, nil, false, function(h)
		if not h or #h.trees ~= 1 or h.refs["refs/remotes/origin/HEAD"] ~= h.trees[1].head then done(nil); return end
		local first = snapshot(expected, h)
		if not first or not M.valid_published(unit, first) then done(nil); return end
		done(first, h.identity)
	end)
end

function M.origin_bound(unit: Unit, done: (boolean) -> ())
	binding(unit.root .. "/repo", origin(unit), false, done)
end

-- Use a conservative version floor for machine-readable fetch output.
-- Older/unidentified Git keeps the original single quiet fetch, uncredited.
function M.can_observe_fetch(unit: Unit, done: (boolean) -> ())
	run(unit.root .. "/repo", git_argv.trusted_argv("git", { "--version" }), function(out)
		local major, minor
		if out then major, minor = string.match(out, "^git version (%d+)%.(%d+)%.%d+") end
		if major ~= "2" or not minor or tonumber(minor) < 45 then done(false); return end
		M.origin_bound(unit, done)
	end)
end

function M.fetched(unit: Unit, branch: string, report: string, done: (Published?) -> ())
	local repo, expected = unit.root .. "/repo", origin(unit)
	local tracking = "refs/remotes/origin/" .. branch
	if not refname(tracking) or #report > 2048 then done(nil); return end
	-- The child's captured output, unlike either repository file, cannot
	-- be replaced by a second writer between exit and this callback.
	local flag, old, observed, dest = string.match(report, "^([ =*+]) ([0-9a-f]+) ([0-9a-f]+) ([^%s]+)\n$")
	if not flag or dest ~= tracking or not oid(observed) or #old ~= #observed
		or (flag == "*" and not string.match(old, "^0+$")) or (flag ~= "*" and not oid(old))
		or (flag == "=") ~= (old == observed) then done(nil); return end
	M.origin_bound(unit, function(bound)
		if not bound then done(nil); return end
		local args = table.clone(REFS)
		table.insert(args, tracking)
		git(repo, args, function(raw)
			if raw ~= tracking .. "\t" .. observed .. "\tcommit\t\n" then done(nil); return end
			local desc = observed .. "\t\tbranch '" .. branch .. "' of " .. string.sub(expected, 1, -5) .. "\n"
			run(repo, { "/bin/sh", "-ec", [[
[ "$(pwd -P)" = "$1" ] && [ ! -L .git ] && [ ! -L .git/FETCH_HEAD ] && [ -f .git/FETCH_HEAD ]
head -c 8192 .git/FETCH_HEAD
]], "tern-glab-fetch", repo }, function(bytes)
				done(if bytes == desc and #desc < 8192 then { origin = expected, tips = { observed }, tags = {} } else nil)
			end)
		end)
	end)
end

-- Explicit object input is essential: --all/--reflog can miss pseudo-refs
-- and broken metadata. Only the stored transfer tips are exclusion roots.
local function covered(repo: string, h: History, published: Published, done: (boolean, string?) -> (), deadline: number?)
	local objects: { string } = {}
	for value in h.oids do
		if #objects >= MAX_OIDS then done(false); return end
		table.insert(objects, value)
	end
	for _, tip in published.tips do table.insert(objects, tip) end
	local input = table.concat(objects, "\n") .. "\n"
	if #input >= LIMIT then done(false); return end
	git(repo, { "cat-file", "--batch-check=%(objectname) %(objecttype)" }, function(out)
		if not out or string.sub(out, -1) ~= "\n" then done(false); return end
		local n = 0
		for line in string.gmatch(out, "([^\n]*)\n") do
			n += 1
			if not objects[n] or line ~= objects[n] .. " commit" then done(false); return end
		end
		if n ~= #objects then done(false); return end
		for i = #objects - #published.tips + 1, #objects do objects[i] = "^" .. objects[i] end
		git(repo, { "rev-list", "--max-count=1", "--stdin" }, function(missing) done(missing == "", input) end, table.concat(objects, "\n") .. "\n", deadline)
	end, input, deadline)
end

local function normal_index(bytes: string?): boolean
	if not bytes then return false end
	local p = 1
	while p <= #bytes do
		local first, last, mode, value = string.find(bytes, "H (%d+) ([0-9a-f]+) 0\t[^%z]+%z", p)
		if first ~= p or not last or (mode ~= "100644" and mode ~= "100755" and mode ~= "120000") or not oid(value) then return false end
		p = last + 1
	end
	return true
end

-- Verify both ends of the gitfile link before running any command in
-- a path learned from `worktree list`. Refuse unregistered siblings.
local CHECK_LAYOUT = [[
repo=$1
shift
[ "$(pwd -P)" = "$repo" ] && [ ! -L .git ] && [ -d .git ] || exit 1
sibling="$repo.worktrees"
[ ! -L "$sibling" ] || exit 1
if [ -e "$sibling" ]; then
	[ -d "$sibling" ] || exit 1
	find -P "$sibling" -mindepth 1 -maxdepth 1 -print0
fi
for path do
	(
		cd -P "$path"
		[ "$(pwd -P)" = "$path" ] && [ ! -L .git ] && [ -f .git ] || exit 1
		printf 'gitdir: %s/.git/worktrees/%s\n' "$repo" "${path##*/}" | cmp -s .git -
	)
done
printf 'end\0'
]]

local function clean(repo: string, h: History, done: (boolean) -> (), deadline: number?)
	local function check(i: number)
		local tree = h.trees[i]
		if not tree then done(true); return end
		local common = repo .. "/.git"
		local admin = if tree.admin == "" then common else common .. "/" .. string.sub(tree.admin, 1, -2)
		git(tree.path, { "rev-parse", "--path-format=absolute", "--show-toplevel", "--git-common-dir", "--absolute-git-dir", "HEAD" }, function(out)
			if out ~= tree.path .. "\n" .. common .. "\n" .. admin .. "\n" .. tree.head .. "\n" then done(false); return end
			git(tree.path, { "ls-files", "--stage", "-v", "-z" }, function(entries)
				if not normal_index(entries) then done(false); return end
				git(tree.path, { "status", "--porcelain=v1", "--untracked-files=all", "--ignored", "--ignore-submodules=none" }, function(status)
					if status == "" then check(i + 1) else done(false) end
				end, nil, deadline)
			end, nil, deadline)
		end, nil, deadline)
	end
	local args = { "/bin/sh", "-ec", CHECK_LAYOUT, "tern-glab-check-links", repo }
	local expected: { [string]: boolean } = {}
	for i = 2, #h.trees do
		local path = h.trees[i].path
		table.insert(args, path)
		expected[path] = true
	end
	run(repo, args, function(out)
		if not out or string.sub(out, -4) ~= "end\0" then done(false); return end
		for child in string.gmatch(string.sub(out, 1, -5), "([^%z]+)%z") do
			if not expected[child] then done(false); return end
			expected[child] = nil
		end
		if next(expected) then done(false); return end
		check(1)
	end, nil, deadline)
end

function M.inspect(unit: Unit, published: Published?, cb: ProofCallback, deadline: number?)
	if not published or not M.valid_published(unit, published) then cb(nil, "publication_unknown"); return end
	local repo = unit.root .. "/repo"
	inspect_history(repo, published.origin, published, false, function(h)
		if not h then cb(nil, "history_unknown"); return end
		clean(repo, h, function(ok)
			if not ok then cb(nil, "checkout_unknown"); return end
			covered(repo, h, published, function(known, roots)
				if not known or not roots then cb(nil, "history_unpublished"); return end
				-- Include the validated positive roots, not the exclusion
				-- list: older published tips may now be reflog-only.
				git(repo, { "rev-list", "--objects", "--all", "--missing=error", "--quiet", "--stdin" }, function(out)
					if out ~= "" then cb(nil, "history_incomplete"); return end
					local worktrees: { string } = {}
					for i = 2, #h.trees do table.insert(worktrees, h.trees[i].path) end
					binding(repo, origin(unit), false, function(bound)
						if not bound then cb(nil, "origin_changed"); return end
						cb({ worktrees = worktrees, gitIdentity = h.identity })
					end, deadline)
				end, roots, deadline)
			end, deadline)
		end, deadline)
	end, deadline)
end

-- The first pass only decides whether it is worth attempting a clone.
-- The second pass checks the old graph against the fresh clone's actual
-- evidence, in its independent object store. Never adopt or write legacy.
function M.review_legacy(repo: string, expected: string, replacement: string?, published: Published?, done: (boolean) -> ())
	if replacement and (not published or published.origin ~= expected) then done(false); return end
	inspect_history(repo, expected, published, true, function(h)
		if not h then done(false); return end
		local witness = published or snapshot(expected, h)
		if not witness then done(false); return end
		clean(repo, h, function(ok)
			if not ok then done(false); return end
			covered(replacement or repo, h, witness, function(known)
				if not known or not replacement then done(known); return end
				binding(repo, expected, true, function(still_bound)
					if not still_bound then done(false); return end
					binding(replacement, expected, false, done)
				end)
			end)
		end)
	end)
end

return M
