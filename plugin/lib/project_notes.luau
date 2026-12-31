--!strict
-- Project notes for the Work-mode agent prompt: collect a short, safe
-- summary of a validated checkout and ask `@smol` for it in print
-- mode. Only versioned, allowlisted files and git metadata are read;
-- nothing is written to the checkout and no issue data is involved.
-- Any failure, including a timeout, yields done(nil), so the caller
-- falls back to the fixed prompt.

local state_mod = require("./state")
local git_argv = require("./git_argv")

local M = {}

-- The subset of the host's LoadingEntry this module reads or drives.
export type LoadingEntry = {
	host: string,
	project_path: string,
	iid: number,
	cancelled: boolean,
	closed: boolean,
	child: any?,
	timer: any?,
}

local GIT_BINS = { "git", "/usr/bin/git", "/opt/homebrew/bin/git", "/usr/local/bin/git" }
local GIT_TIMEOUT_MS = 5000
local OMP_TIMEOUT_MS = 60000
local MAX_OUTPUT_BYTES = 1048576
local MAX_NOTES_BYTES = 32768
local PROJECT_NOTES_MAX_BYTES = 4000
local HEAD_BYTES = 8192
local README_CAP = 8192
local LISTING_CAP = 2048
local COMMITS_CAP = 4096
local BRANCHES_CAP = 2048
local MAX_LISTING = 100
local MAX_COMMITS = 20
local MAX_BRANCHES = 20

local RULE_NAMES = { "AGENTS.md", "CLAUDE.md", "CONTRIBUTING.md", ".cursorrules", "GEMINI.md" }
local MANIFEST_NAMES = { "package.json", "Cargo.toml", "go.mod", "pyproject.toml", "Gemfile", "pom.xml", "build.gradle", "Makefile", "composer.json", "pubspec.yaml" }
local README_NAMES = { "README.md", "README" }

local RULE_SET: { [string]: boolean } = {}
local MANIFEST_SET: { [string]: boolean } = {}
local README_SET: { [string]: boolean } = {}
local ALLOWLIST: { string } = {}
local ALLOWLIST_SET: { [string]: boolean } = {}
local function register(names: { string }, set: { [string]: boolean })
	for _, name in ipairs(names) do
		table.insert(ALLOWLIST, name)
		ALLOWLIST_SET[name] = true
		set[name] = true
	end
end
register(RULE_NAMES, RULE_SET)
register(MANIFEST_NAMES, MANIFEST_SET)
register(README_NAMES, README_SET)

local function alive(entry: LoadingEntry): boolean
	return not entry.cancelled and not entry.closed
end

local function trim(s: string?): string
	if type(s) ~= "string" then
		return ""
	end
	return string.match(s, "^%s*(.-)%s*$") or ""
end

-- Only the bare `omp` name or an absolute path to a binary named `omp`
-- may be executed; anything else (a wrapper, a relative path, another
-- program) is rejected before any spawn.
local function valid_executable(exe: any): boolean
	if type(exe) ~= "string" then
		return false
	end
	if exe == "omp" then
		return true
	end
	return string.sub(exe, 1, 1) == "/" and string.match(exe, "([^/]+)$") == "omp"
end

-- Longest prefix of `s` of at most `limit` bytes ending on a UTF-8
-- character boundary. Invalid bytes stop the prefix before them, so
-- the result is always valid UTF-8.
local function utf8_prefix(s: string, limit: number): string
	if #s <= limit then
		return s
	end
	local i = 1
	local last = 0
	while i <= limit do
		local b = string.byte(s, i)
		local len = if b < 0x80 then 1
			elseif b >= 0xC2 and b <= 0xDF then 2
			elseif b >= 0xE0 and b <= 0xEF then 3
			elseif b >= 0xF0 and b <= 0xF4 then 4
			else 0
		if len == 0 or i + len - 1 > limit then
			break
		end
		local ok = true
		for j = 1, len - 1 do
			local c = string.byte(s, i + j)
			if c == nil or c < 0x80 or c > 0xBF then
				ok = false
				break
			end
		end
		if not ok then
			break
		end
		last = i + len - 1
		i = last + 1
	end
	return string.sub(s, 1, last)
end

-- Strip control characters (keeping newlines and tabs), truncate on a
-- UTF-8 boundary, and return nil when nothing remains.
local function clean_fact(text: string, max_bytes: number): string?
	local cleaned = string.gsub(text, "[%z\1-\8\11\12\13\14-\31\127]", "")
	cleaned = utf8_prefix(cleaned, max_bytes)
	cleaned = string.gsub(cleaned, "%s+$", "")
	if cleaned == "" then
		return nil
	end
	return cleaned
end

local function read_head(path: string): string?
	local ok, data = pcall(tern.fs.read, path, HEAD_BYTES)
	if not ok or type(data) ~= "string" or data == "" then
		return nil
	end
	return data
end

-- Run git via spawn so the host can kill `entry.child` on cancel; a
-- timer kills the child on timeout. `on_done(status, stdout, timed_out)`
-- fires at most once, and never after cancelled/closed. Tries the next
-- git binary when spawn itself raises (binary missing).
local function run_git(entry: LoadingEntry, bin_idx: number, args: { string }, timeout_ms: number, on_done: (number, string, boolean) -> ())
	if not alive(entry) then
		return
	end
	local bin = GIT_BINS[bin_idx]
	if bin == nil then
		on_done(-1, "", false)
		return
	end
	local chunks: { string } = {}
	local total = 0
	local timed_out = false
	local reported = false
	local abandoned = false
	local ok, child = pcall(function()
		return tern.process.spawn(git_argv.argv(bin, args), {
			cwd = tern.plugin.data,
			env = { GIT_TERMINAL_PROMPT = "0", GIT_ASKPASS = "", SSH_ASKPASS = "", LC_ALL = "C" },
			split = "chunks",
			stdout = function(data)
				if total < MAX_OUTPUT_BYTES then
					table.insert(chunks, data)
					total += #data
				end
			end,
			stderr = function() end,
			exit = function(r)
				if abandoned then
					return
				end
				entry.child = nil
				if entry.timer ~= nil then
					pcall(function()
						entry.timer:cancel()
					end)
					entry.timer = nil
				end
				if reported or not alive(entry) then
					return
				end
				reported = true
				on_done(r.status, table.concat(chunks), timed_out)
			end,
		})
	end)
	if not ok then
		run_git(entry, bin_idx + 1, args, timeout_ms, on_done)
		return
	end
	entry.child = child
	local ok_timer, timer = pcall(tern.timer, timeout_ms, function()
		timed_out = true
		entry.timer = nil
		if entry.child == child then
			pcall(function()
				child:kill("kill")
			end)
		end
	end)
	if not ok_timer then
		abandoned = true
		pcall(function()
			child:kill("kill")
		end)
		run_git(entry, bin_idx + 1, args, timeout_ms, on_done)
		return
	end
	entry.timer = timer
end

local function split_nul(stdout: string): { string }
	local out: { string } = {}
	local i = 1
	while i <= #stdout do
		local nl = string.find(stdout, "\0", i, true)
		local field = if nl ~= nil then string.sub(stdout, i, nl - 1) else string.sub(stdout, i)
		if field ~= "" then
			table.insert(out, field)
		end
		if nl == nil then
			break
		end
		i = nl + 1
	end
	return out
end

-- Collect only versioned, allowlisted facts from `root`: tracked files
-- from `git ls-files` (read with a bounded read, which rejects
-- symlinks), the tracked top-level listing from `git ls-tree`, recent
-- commit subjects and recent branch names. Untracked files, symlinks
-- and anything outside the allowlist never reach the prompt.
local function collect_facts(entry: LoadingEntry, root: string, cb: ({ [string]: any }) -> ())
	run_git(entry, 1, { "-C", root, "ls-files", "-z", "--", table.unpack(ALLOWLIST) }, GIT_TIMEOUT_MS, function(status, stdout, timed_out)
		if not alive(entry) then
			return
		end
		local facts: { [string]: any } = {}
		if not timed_out and status == 0 then
			local seen: { [string]: boolean } = {}
			local rule_parts: { string } = {}
			local manifest_parts: { string } = {}
			local readme: string? = nil
			for _, name in ipairs(split_nul(stdout)) do
				if ALLOWLIST_SET[name] and not seen[name] then
					seen[name] = true
					local text = read_head(root .. "/" .. name)
					if text ~= nil then
						if RULE_SET[name] then
							table.insert(rule_parts, "## " .. name .. "\n" .. text)
						elseif MANIFEST_SET[name] then
							table.insert(manifest_parts, "## " .. name .. "\n" .. text)
						elseif README_SET[name] and readme == nil then
							readme = text
						end
					end
				end
			end
			if #rule_parts > 0 then
				facts.rules = clean_fact(table.concat(rule_parts, "\n\n"), 16384)
			end
			if #manifest_parts > 0 then
				facts.manifests = clean_fact(table.concat(manifest_parts, "\n\n"), 16384)
			end
			if readme ~= nil then
				facts.readme = clean_fact(readme, README_CAP)
			end
		end
		run_git(entry, 1, { "-C", root, "ls-tree", "--name-only", "-z", "HEAD" }, GIT_TIMEOUT_MS, function(s2, out2, to2)
			if not alive(entry) then
				return
			end
			if not to2 and s2 == 0 then
				local shown: { string } = {}
				for _, name in ipairs(split_nul(out2)) do
					if #shown >= MAX_LISTING then
						break
					end
					if name ~= ".git" then
						table.insert(shown, name)
					end
				end
				if #shown > 0 then
					facts.root_listing = clean_fact(table.concat(shown, "\n"), LISTING_CAP)
				end
			end
			run_git(entry, 1, { "-C", root, "log", "--format=%s", "-n", tostring(MAX_COMMITS) }, GIT_TIMEOUT_MS, function(s3, out3, to3)
				if not alive(entry) then
					return
				end
				if not to3 and s3 == 0 then
					local lines: { string } = {}
					for line in string.gmatch(out3, "[^\r\n]+") do
						if #lines >= MAX_COMMITS then
							break
						end
						table.insert(lines, line)
					end
					if #lines > 0 then
						facts.commits = clean_fact(table.concat(lines, "\n"), COMMITS_CAP)
					end
				end
				run_git(entry, 1, { "-C", root, "branch", "--format=%(refname:short)", "-a", "--sort=-committerdate" }, GIT_TIMEOUT_MS, function(s4, out4, to4)
					if not alive(entry) then
						return
					end
					if not to4 and s4 == 0 then
						local lines: { string } = {}
						for line in string.gmatch(out4, "[^\r\n]+") do
							if #lines >= MAX_BRANCHES then
								break
							end
							table.insert(lines, line)
						end
						if #lines > 0 then
							facts.branches = clean_fact(table.concat(lines, "\n"), BRANCHES_CAP)
						end
					end
					cb(facts)
				end)
			end)
		end)
	end)
end

local function tmp_dir(): string
	local ok, value = pcall(tern.getenv, "TMPDIR")
	if ok and type(value) == "string" then
		local trimmed = trim(value)
		if string.sub(trimmed, 1, 1) == "/" and tern.fs.exists(trimmed) then
			return trimmed
		end
	end
	return "/tmp"
end

-- Generate project notes with `@smol` in print mode, stdin only, no
-- tools/extensions/skills/rules/context/session, cwd outside the repo.
-- `done` fires exactly once with the sanitized notes, or nil on any
-- failure (including timeout); it never fires after cancelled/closed.
function M.generate(entry: LoadingEntry, root: string, executable: string, done: (string?) -> (), agent_command: string?)
	if not alive(entry) then
		return
	end
	if type(root) ~= "string" or root == "" or not valid_executable(executable) then
		done(nil)
		return
	end
	local finished = false
	local function complete(notes: string?)
		if finished then
			return
		end
		finished = true
		if not alive(entry) then
			return
		end
		done(notes)
	end
	collect_facts(entry, root, function(facts)
		if not alive(entry) then
			return
		end
		local request = state_mod.build_project_notes_request(facts)
		if request == nil then
			complete(nil)
			return
		end
		local tmpdir = tmp_dir()
		local argv = state_mod.omp_smol_argv(tmpdir, executable, agent_command)
		local notes_acc: { string } = {}
		local total = 0
		local timed_out = false
		local ok_spawn, child = pcall(function()
			return tern.process.spawn(argv, {
				cwd = tmpdir,
				env = { LC_ALL = "C" },
				split = "chunks",
				stdout = function(data)
					if total < MAX_NOTES_BYTES then
						table.insert(notes_acc, data)
						total += #data
					end
				end,
				stderr = function() end,
				exit = function(r)
					if entry.child == child then
						entry.child = nil
					end
					if entry.timer ~= nil then
						pcall(function()
							entry.timer:cancel()
						end)
						entry.timer = nil
					end
					if timed_out or r.status ~= 0 then
						complete(nil)
						return
					end
					complete(state_mod.sanitize_project_notes(table.concat(notes_acc), PROJECT_NOTES_MAX_BYTES))
				end,
			})
		end)
		if not ok_spawn then
			complete(nil)
			return
		end
		entry.child = child
		local ok_timer, timer = pcall(tern.timer, OMP_TIMEOUT_MS, function()
			timed_out = true
			entry.timer = nil
			if entry.child == child then
				pcall(function()
					child:kill("kill")
				end)
			end
		end)
		if not ok_timer then
			pcall(function()
				child:kill("kill")
			end)
			complete(nil)
			return
		end
		entry.timer = timer
		local ok_write = pcall(function()
			child:write(request)
			child:close_stdin()
		end)
		if not ok_write then
			pcall(function()
				child:kill("kill")
			end)
			complete(nil)
		end
	end)
end

return M
