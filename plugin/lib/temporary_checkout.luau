--!strict
-- Inspect and, only for reuse, probe a remembered legacy checkout.
local git_argv = require("./git_argv")
local disposal = require("./checkout_disposal")

local M = {}
local PROBE = string.rep("x", 4096)
local TIMEOUT_MS = 5000

type Live = () -> boolean

local function run(argv: { string }, cwd: string, done: (string?) -> ())
	local ok = pcall(tern.process.run, argv, {
		cwd = cwd,
		timeout_ms = TIMEOUT_MS,
		env = { GIT_TERMINAL_PROMPT = "0", GIT_ASKPASS = "", SSH_ASKPASS = "", GIT_NO_LAZY_FETCH = "1", LC_ALL = "C" },
	}, function(r)
		done(if not r.timed_out and r.status == 0 and r.stderr == "" then r.stdout else nil)
	end)
	if not ok then
		done(nil)
	end
end

local function legacy_location(repo: string): (string?, string?)
	return string.match(repo, "^(/.+)/(tern%-gitlab%.%w%w%w%w%w%w)/[^/]+$")
end

-- Enumerate from an anchored working directory, and compare its
-- physical path and identity before and after the scan. A same-named
-- link or file cannot substitute a successful but empty traversal.
local ABSENT = [[
parent=$1
name=$2
[ "$(pwd -P)" = "$parent" ]
if stat -c '%d %i %f' -- . >/dev/null 2>&1; then
	info() { stat -c '%d %i %f' -- "$1"; }
else
	info() { stat -f '%d %i %Op' "$1"; }
fi
before=$(info .)
[ -n "$before" ] && [ "$(info "$parent")" = "$before" ] || exit 1
find . -maxdepth 1 -mindepth 1 -name "$name" -print0 -quit
[ "$(pwd -P)" = "$parent" ] && [ "$(info "$parent")" = "$before" ] && [ "$(info .)" = "$before" ]
]]

function M.absent(repo: string, live: Live, done: (boolean) -> ())
	local parent, name = legacy_location(repo)
	if not parent or not name or not live() then done(false); return end
	run({ "/bin/sh", "-ec", ABSENT, "tern-glab-legacy-absence", parent, name }, parent, function(out)
		done(live() and out == "")
	end)
end

local WRITE_PROBE = [[
[ "$(pwd -P)" = "$1" ]
umask 077
(set -C; printf '%s' "$2" > .write-probe)
rm .write-probe
]]

-- An actual small write can rule out reuse, not predict a large checkout.
-- Probe beside the legacy reservation without opening a file inside it.
function M.check_cached(repo: string, live: Live, done: (boolean) -> ())
	local parent = legacy_location(repo)
	if not parent then done(false); return end
	run({ "pwd", "-P" }, parent, function(physical)
		if not live() or physical ~= parent .. "\n" then done(false); return end
		local prefix = parent .. "/tern-gitlab."
		run({ "mktemp", "-d", prefix .. "XXXXXX" }, tern.plugin.data, function(out)
			local root = if out then string.match(out, "^(/[^%z\r\n]+)\n$") else nil
			if not root or string.sub(root, 1, #prefix) ~= prefix
				or not string.match(string.sub(root, #prefix + 1), "^%w%w%w%w%w%w$") then done(false); return end
			local function finish(writable: boolean)
				-- Empty probe directories only: uncertain paths never receive
				-- recursive cleanup just because mktemp returned their name.
				run({ "rmdir", root }, tern.plugin.data, function() done(live() and writable) end)
			end
			if not live() then finish(false); return end
			run({ "/bin/sh", "-ec", WRITE_PROBE, "tern-glab-legacy-probe", root, PROBE }, root, function(written)
				finish(written ~= nil)
			end)
		end)
	end)
end

-- An empty sibling .worktrees directory is normal after a failed add. Do
-- not abandon other entries, even if Git has no record of them.
local function no_leftovers(repo: string): boolean
	local parent, project = string.match(repo, "^(.+)/([^/]+)$")
	if not parent or not project then return false end
	local ok, names = pcall(tern.fs.list, parent)
	if not ok then return false end
	for _, name in ipairs(names) do
		if name == project .. ".worktrees" then
			local listed, children = pcall(tern.fs.list, repo .. ".worktrees")
			if not listed or #children ~= 0 then return false end
		elseif name ~= project then
			return false
		end
	end
	return true
end

-- The first legacy review passed. Immediately before borrowing,
-- require a physical, private legacy reservation with a single matching
-- origin, no object redirects and no custom alternate-ref enumerator.
-- An uncertain source must not become a reference for the new clone.
local LOCAL_OBJECTS = [[
[ "$(pwd -P)" = "$1" ] && [ -d .git/objects ] || exit 1
for path in .. . .git .git/config .git/objects; do
	[ -O "$path" ] && [ ! -L "$path" ] || exit 1
done
if mode=$(stat -c '%a' .. 2>/dev/null); then :; else mode=$(stat -f '%Lp' ..); fi
[ "$mode" = 700 ] && [ ! -e .git/objects/info/alternates ] && [ ! -e .git/shallow ] || exit 1
find -P .git/objects \( -type l -o -name '*.promisor' \) -print -quit
]]

function M.can_lend(repo: string, url: string, done: (boolean) -> ())
	run({ "/bin/sh", "-ec", LOCAL_OBJECTS, "tern-glab-reference", repo }, repo, function(links)
		if links ~= "" then done(false); return end
		run(git_argv.argv("git", {
			"config", "--get-regexp", "^(remote\\..*\\.(url|promisor|partialclonefilter)|core\\.alternaterefscommand|extensions\\.partialclone)$",
		}), repo, function(out)
			if out ~= "remote.origin.url " .. url .. "\n" then done(false); return end
			-- Even an unmarked store can be missing blobs. Check connectivity
			-- offline, without formatting or capturing a history-sized list.
			run(git_argv.argv("git", {
				"--no-replace-objects", "rev-list", "--objects", "--all", "--missing=error", "--quiet",
			}), repo, function(result)
				done(result == "")
			end)
		end)
	end)
end

-- Neither a disposable-looking legacy clone nor its mutable tracking refs
-- prove publication. The final review must use the new transfer's evidence.
function M.disposable(repo: string, url: string, live: Live, done: (boolean) -> (), replacement: string?, published: disposal.Published?)
	if not legacy_location(repo) or not live() or not no_leftovers(repo) then done(false); return end
	disposal.review_legacy(repo, url, replacement, published, function(ok)
		done(ok and live() and no_leftovers(repo))
	end)
end

return M
