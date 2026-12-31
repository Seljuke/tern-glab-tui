--!strict
-- Issue worktree creation and reuse (host I/O). Ensures
-- `<main>.worktrees/issue-<iid>` from the remote that points at the
-- issue's project. The source branch is verified project data,
-- selected by launch mode: `swarm` sources `<remote>/dev` (no
-- default/PRD fallback), every other mode sources
-- `<remote>/<project.default_branch>` (the original behaviour).
-- A registered worktree is reused on its current branch (never
-- rename/reset/checkout), except detached HEAD or a worktree on the
-- project default. Swarm also refuses other protected heads and only
-- uses existing branches whose HEAD contains the verified dev tip.
-- Never touches the main checkout's HEAD, index or files: only `git fetch` and
-- `git worktree add` write repository state. No shell, no
-- `-B`/`--force`/reset/cleanup. The directory name stays `issue-<iid>`.

local state_mod = require("./state")
local url = require("./url")
local git_argv = require("./git_argv")

local M = {}

export type WorktreeInfo = {
	path: string,
	branch: string,
	-- Single-issue prompt "based on": the source branch
	-- (`<remote>/dev` for swarm, `<remote>/<default_branch>` otherwise)
	-- when a new worktree is created from it, else the checked-out
	-- branch name when attaching an existing branch.
	base: string,
	main_root: string,
	fetch_failed: boolean,
	-- true when this ensure call created the worktree directory (not a reuse).
	created: boolean,
	-- true only when `git worktree add -b` created the branch in this call.
	-- Never true when checking out a branch that already existed.
	created_branch: boolean,
	-- Always `<remote>/<source branch>` when the remote is known
	-- (multi flags/prompt).
	remote_base: string,
	-- Immutable object used for Swarm issue creation or reuse ancestry.
	dev_sha: string?,
	-- true only for ensure_verify_only (detached, read-only verify checkout).
	verify_only: boolean,
}

export type EnsureOpts = {
	-- Ordinary multi-issue reuse can request a fetch; Swarm always fetches.
	fetch_on_reuse: boolean?,
}

-- A managed launch can observe the one existing source fetch. No evidence
-- collection is needed for ordinary local or remembered legacy checkouts.
type Fetch = ((boolean, string?) -> (), boolean?) -> ()
export type FetchObserver = (string, string, string, Fetch, (boolean) -> ()) -> ()

-- The subset of the host's LoadingEntry this module reads or drives.
export type LoadingEntry = {
	host: string,
	project_path: string,
	iid: number,
	-- Validated execution mode (default/vibe/orchestrate/ultrathink/
	-- swarm). Only "swarm" sources `<remote>/dev`; every other value
	-- (or absence) sources the project default branch.
	exec_mode: string?,
	-- Swarm launch scope for verify-only worktrees (hex, host-generated).
	-- Absent for single-issue / non-swarm launches.
	launch_id: string?,
	observe_fetch: FetchObserver?,
	cancelled: boolean,
	closed: boolean,
	child: any?,
	timer: any?,
}

local GIT_BINS = { "git", "/usr/bin/git", "/opt/homebrew/bin/git", "/usr/local/bin/git" }
local QUICK_MS = 5000
local WORKTREE_MS = 60000
local MAX_OUTPUT_BYTES = 1048576

-- The host translates these codes, never repository or subprocess text.
type Failure = "invalid_request" | "main_checkout" | "protected_branch" | "upstream" | "protected_upstream"
	| "not_on_dev" | "ancestry" | "checkout_identity" | "remote" | "dev_unavailable" | "default_unavailable"
	| "detached" | "occupied" | "verify_request" | "verify_fetch" | "verify_reuse"
	| "checkout_write" | "add_timeout" | "add_failed" | "attach_failed" | "verify_add_failed"

local function alive(entry: LoadingEntry): boolean
	return not entry.cancelled and not entry.closed
end

local function trim(s: string?): string
	if type(s) ~= "string" then
		return ""
	end
	return string.match(s, "^%s*(.-)%s*$") or ""
end

-- A branch name safe to pass as a fetch refspec / argv element: no
-- whitespace, colon, leading dash, `..`, `@`, backslash, or trailing slash.
local function valid_branch_name(name: string): boolean
	return state_mod.valid_worktree_branch_name(name)
end

-- Run git via spawn so the host can kill `entry.child` on cancel; a
-- timer kills the child on timeout. `on_done(status, stdout, timed_out)`
-- fires at most once. An attested fetch needs its exit callback even
-- after cancellation to release its unit guard, never to resume a take.
local function run_git(entry: LoadingEntry, bin_idx: number, args: { string }, timeout_ms: number, on_done: (number, string, boolean) -> (), on_stderr: ((string) -> ())?, attested: boolean?)
	if not alive(entry) then
		if attested then on_done(-1, "", true) end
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
		local argv = if attested then git_argv.trusted_argv else git_argv.argv
		return tern.process.spawn(argv(bin, args), {
			cwd = tern.plugin.data,
			env = { GIT_TERMINAL_PROMPT = "0", GIT_ASKPASS = "", SSH_ASKPASS = "", LC_ALL = "C" },
			split = "chunks",
			stdout = function(data)
				if total < MAX_OUTPUT_BYTES then
					table.insert(chunks, data)
					total += #data
				end
			end,
			stderr = on_stderr or function() end,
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
				if reported or (not attested and not alive(entry)) then
					return
				end
				reported = true
				on_done(r.status, table.concat(chunks), timed_out or not alive(entry))
			end,
		})
	end)
	if not ok then
		run_git(entry, bin_idx + 1, args, timeout_ms, on_done, on_stderr, attested)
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
		if attested then
			-- The transfer has started. Do not issue it again or release
			-- its guard until the actual writer exits.
			timed_out = true
			pcall(function() child:kill("kill") end)
			return
		end
		abandoned = true
		pcall(function()
			child:kill("kill")
		end)
		run_git(entry, bin_idx + 1, args, timeout_ms, on_done, on_stderr)
		return
	end
	entry.timer = timer
end

-- Watch only the fixed C-locale line prefix, even across chunk boundaries.
-- Keep no stderr bytes (the rest of the line can contain private paths).
-- This signal only refines an already failed add; it never authorizes a retry.
local function run_worktree_add(entry: LoadingEntry, argv: { string }, failure: Failure, done: (Failure?) -> ())
	local marker = "\nerror: unable to write file "
	local matched = 1 -- start of stderr is also the start of a line
	local remaining = 8192
	local function inspect(chunk: string)
		local n = math.min(remaining, #chunk)
		remaining -= n
		for i = 1, n do
			local byte = string.byte(chunk, i)
			if byte == string.byte(marker, matched + 1) then
				matched += 1
				if matched == #marker then
					remaining = 0
					return
				end
			else
				matched = if byte == 10 then 1 else 0
			end
		end
	end
	run_git(entry, 1, argv, WORKTREE_MS, function(status, _stdout, timed_out)
		if timed_out then
			done("add_timeout")
		elseif status ~= 0 then
			done(if matched == #marker then "checkout_write" else failure)
		else
			done(nil)
		end
	end, inspect)
end

-- The main checkout of the repository containing `path`, derived from
-- git itself (`--git-common-dir`'s parent), so a worktree is never
-- nested inside another worktree. Verified by show-toplevel. Reports
-- both the main root and the absolute common dir git reported, so a
-- candidate worktree can be checked against the same common dir
-- instead of assuming `<main_root>/.git`.
local function main_checkout_root(entry: LoadingEntry, path: string, cb: (string?, string?) -> ())
	run_git(entry, 1, { "-C", path, "rev-parse", "--path-format=absolute", "--git-common-dir" }, QUICK_MS, function(status, stdout, timed_out)
		if timed_out or status ~= 0 then
			cb(nil, nil)
			return
		end
		local common = trim(stdout)
		local parent = if common ~= "" then string.match(common, "^(.*)/[^/]+$") else nil
		if parent == nil or parent == "" then
			cb(nil, nil)
			return
		end
		run_git(entry, 1, { "-C", parent, "rev-parse", "--show-toplevel" }, QUICK_MS, function(s2, out2, to2)
			if to2 or s2 ~= 0 or trim(out2) ~= parent then
				cb(nil, nil)
				return
			end
			cb(parent, common)
		end)
	end)
end

local function matches_project(remote_name: string, remote_url: string, host: string, project_path: string): boolean
	if string.sub(remote_name, 1, 1) == "-" or string.find(remote_name, "%s") ~= nil then
		return false
	end
	local parsed = url.parse_git_remote(remote_url)
	return parsed ~= nil and parsed.host == host and parsed.project_path == project_path
end

-- Match configured URLs before insteadOf rewrites. Swarm must match the
-- first URL Git uses for fetching, not a secondary URL on the same remote.
local function find_remote_for(entry: LoadingEntry, root: string, host: string, project_path: string, cb: (string?) -> ())
	local primary_only = entry.exec_mode == "swarm"
	local keys = "^remote\\..*\\.url$"
	local argv = if primary_only then { "-C", root, "config", "--null", "--get-regexp", keys }
		else { "-C", root, "config", "--get-regexp", keys }
	run_git(entry, 1, argv, QUICK_MS, function(status, stdout, timed_out)
		if timed_out or status ~= 0 then
			cb(nil)
			return
		end
		if primary_only then
			local seen: { [string]: boolean } = {}
			for record in string.gmatch(stdout, "([^%z]+)%z") do
				-- git config --null emits key, newline, value, NUL.
				-- Claim the first key even when its value is unusable.
				local key, remote_url = string.match(record, "^([^\n]+)\n?(.*)$")
				local remote_name = if key ~= nil then string.match(key, "^remote%.(.+)%.url$") else nil
				if remote_name ~= nil and not seen[remote_name] then
					seen[remote_name] = true
					if remote_url ~= nil and string.match(remote_url, "^%S+$") ~= nil
						and matches_project(remote_name, remote_url, host, project_path) then
						cb(remote_name)
						return
					end
				end
			end
		else
			for line in string.gmatch(stdout, "[^\n]+") do
				line = string.gsub(line, "\r$", "")
				local remote_name, remote_url = string.match(line, "^remote%.(.+)%.url%s+(%S+)%s*$")
				if remote_name ~= nil and remote_url ~= nil and matches_project(remote_name, remote_url, host, project_path) then
					cb(remote_name)
					return
				end
			end
		end
		cb(nil)
	end)
end

-- One porcelain parse: whether `wt_dir` is a registered worktree of
-- `root`, and which heads branch it is on (nil branch = detached/bare).
local function worktree_at(entry: LoadingEntry, root: string, wt_dir: string, cb: (boolean, string?) -> ())
	run_git(entry, 1, { "-C", root, "worktree", "list", "--porcelain", "-z" }, QUICK_MS, function(status, stdout, timed_out)
		if timed_out or status ~= 0 then
			cb(false, nil)
			return
		end
		local current_path: string? = nil
		local current_branch: string? = nil
		local function finish_record(): boolean
			if current_path == wt_dir then
				cb(true, current_branch)
				return true
			end
			current_path, current_branch = nil, nil
			return false
		end
		local i = 1
		while true do
			local nl = string.find(stdout, "\0", i, true)
			local field = if nl ~= nil then string.sub(stdout, i, nl - 1) else string.sub(stdout, i)
			if field == "" then
				if finish_record() then
					return
				end
			elseif string.sub(field, 1, 9) == "worktree " then
				if current_path ~= nil and finish_record() then
					return
				end
				current_path = string.sub(field, 10)
				current_branch = nil
			elseif string.sub(field, 1, 7) == "branch " then
				local ref = string.sub(field, 8)
				current_branch = if string.sub(ref, 1, 11) == "refs/heads/" then string.sub(ref, 12) else nil
			elseif field == "detached" or field == "bare" then
				current_branch = nil
			end
			if nl == nil then
				break
			end
			i = nl + 1
		end
		if current_path ~= nil and finish_record() then
			return
		end
		cb(false, nil)
	end)
end

-- The single identity check for a worktree about to be handed to the
-- agent, used by both the creation and the reuse paths: its
-- `--git-common-dir` is the absolute common dir of the main checkout
-- being served, its top-level is itself, and HEAD is on `branch`.
-- A directory that merely sits at `wt_dir` -- another repository on
-- the same branch, a stale registry entry -- fails the common-dir
-- check even when its branch matches. Read-only: never modifies or
-- removes anything.
local function verify_worktree(entry: LoadingEntry, wt_dir: string, branch: string, expected_common: string, cb: (boolean) -> ())
	run_git(entry, 1, { "-C", wt_dir, "rev-parse", "--path-format=absolute", "--git-common-dir" }, QUICK_MS, function(status, stdout, timed_out)
		if timed_out or status ~= 0 or trim(stdout) ~= expected_common then
			cb(false)
			return
		end
		run_git(entry, 1, { "-C", wt_dir, "rev-parse", "--show-toplevel" }, QUICK_MS, function(s2, out2, to2)
			if to2 or s2 ~= 0 or trim(out2) ~= wt_dir then
				cb(false)
				return
			end
			local exact_ref = entry.exec_mode == "swarm"
			local argv = if exact_ref then { "-C", wt_dir, "symbolic-ref", "HEAD" }
				else { "-C", wt_dir, "symbolic-ref", "--short", "HEAD" }
			local expected = if exact_ref then "refs/heads/" .. branch else branch
			run_git(entry, 1, argv, QUICK_MS, function(s3, out3, to3)
				cb(not to3 and s3 == 0 and trim(out3) == expected)
			end)
		end)
	end)
end

local function ref_exists(entry: LoadingEntry, root: string, ref: string, cb: (boolean) -> ())
	run_git(entry, 1, { "-C", root, "show-ref", "--verify", "--quiet", ref }, QUICK_MS, function(status, _stdout, timed_out)
		cb(not timed_out and status == 0)
	end)
end

-- Fetch the source branch into its remote-tracking ref, non-interactively
-- and bounded. Always reports; the caller falls back only to an existing
-- verified remote-tracking ref for that same branch when the fetch fails.
local function fetch_source(entry: LoadingEntry, root: string, remote_name: string, source_branch: string, cb: (boolean) -> ())
	local function fetch(done: (boolean, string?) -> (), attested: boolean?)
		local args = { "-C", root, "fetch" }
		if attested then
			table.insert(args, "--porcelain")
			table.insert(args, "--verbose") -- report unchanged tracking tips too
			table.insert(args, "--no-progress")
		else
			table.insert(args, "--quiet")
		end
		table.insert(args, remote_name)
		table.insert(args, source_branch .. ":refs/remotes/" .. remote_name .. "/" .. source_branch)
		run_git(entry, 1, args, WORKTREE_MS, function(status, stdout, timed_out)
			done(timed_out or status ~= 0, if attested then stdout else nil)
		end, nil, attested)
	end
	local observe = entry.observe_fetch
	if observe then
		observe(root, remote_name, source_branch, fetch, function(failed)
			if alive(entry) then cb(failed) end
		end)
	else fetch(cb) end
end

-- The configured default is always protected on reuse. Swarm also
-- protects integration and prod-family names, matched as whole names
-- without regard to case (`devx` and `main-2` are not protected).
local function is_protected_head(branch: string, default_branch: string, swarm: boolean): boolean
	if branch == default_branch then
		return true
	end
	if not swarm then
		return false
	end
	local name = string.lower(branch)
	return name == "dev" or name == "main" or name == "master"
		or name == "prd" or name == "prod" or name == "production"
		or name == "release" or name == "stable"
end

-- Resolve the remote-tracking source ref after a fetch attempt.
-- Fresh fetch => use it; fetch failed => accept ONLY an existing
-- `refs/remotes/<remote>/<source_branch>` cache (a verified ref for
-- that exact branch). A cached ref for any other branch is never a
-- substitute, and a missing ref refuses.
local function resolve_source_base(
	entry: LoadingEntry,
	root: string,
	remote_name: string,
	source_branch: string,
	fetch_failed: boolean,
	cb: (string?, boolean) -> ()
)
	local base_ref = "refs/remotes/" .. remote_name .. "/" .. source_branch
	if entry.exec_mode == "swarm" then
		-- Freeze the exact direct tracking commit before checking ancestry
		-- or creating a worktree; a later fetch cannot move this launch's base.
		run_git(entry, 1, { "-C", root, "for-each-ref",
			"--format=%(refname)%09%(objectname)%09%(objecttype)%09%(symref)", base_ref,
		}, QUICK_MS, function(status, stdout, timed_out)
			if not timed_out and status == 0 then
				for line in string.gmatch(stdout, "[^\r\n]+") do
					local ref, sha = string.match(line, "^([^\t]+)\t([0-9a-f]+)\tcommit\t$")
					if ref == base_ref and sha ~= nil and (#sha == 40 or #sha == 64) then
						cb(sha, fetch_failed)
						return
					end
				end
			end
			cb(nil, fetch_failed)
		end)
		return
	end
	ref_exists(entry, root, base_ref, function(has_ref)
		if has_ref then
			cb(base_ref, fetch_failed)
			return
		end
		cb(nil, fetch_failed)
	end)
end

-- The verified source branch for this launch: swarm sources `dev`
-- (no default/PRD fallback), every other mode sources the project's
-- `default_branch` passed in by the host. Never derived from free text.
local function source_branch_for(entry: LoadingEntry, default_branch: string): string
	if entry.exec_mode == "swarm" then
		return "dev"
	end
	return default_branch
end

-- Verify a detached worktree at `wt_dir` against the main checkout:
-- same common dir, top-level is itself, HEAD detached at `head_sha`.
local function verify_detached_worktree(
	entry: LoadingEntry,
	wt_dir: string,
	expected_common: string,
	head_sha: string,
	cb: (boolean) -> ()
)
	run_git(entry, 1, { "-C", wt_dir, "rev-parse", "--path-format=absolute", "--git-common-dir" }, QUICK_MS, function(status, stdout, timed_out)
		if timed_out or status ~= 0 or trim(stdout) ~= expected_common then
			cb(false)
			return
		end
		run_git(entry, 1, { "-C", wt_dir, "rev-parse", "--show-toplevel" }, QUICK_MS, function(s2, out2, to2)
			if to2 or s2 ~= 0 or trim(out2) ~= wt_dir then
				cb(false)
				return
			end
			run_git(entry, 1, { "-C", wt_dir, "rev-parse", "--verify", "--quiet", "HEAD" }, QUICK_MS, function(s3, out3, to3)
				cb(not to3 and s3 == 0 and trim(out3) == head_sha)
			end)
		end)
	end)
end

-- Is the worktree at `wt_dir` a registered worktree whose HEAD is
-- detached and equals `head_sha`, with a clean tree? Reuse of a
-- same-launch verify worktree requires all three: identity, SHA
-- binding, and no dirty state. A different/dirty HEAD refuses.
local function verify_existing_detached_clean(
	entry: LoadingEntry,
	wt_dir: string,
	expected_common: string,
	head_sha: string,
	cb: (boolean) -> ()
)
	verify_detached_worktree(entry, wt_dir, expected_common, head_sha, function(ok_identity)
		if not ok_identity then
			cb(false)
			return
		end
		run_git(entry, 1, { "-C", wt_dir, "symbolic-ref", "-q", "HEAD" }, QUICK_MS, function(s, _out, to)
			if to or s == 0 then
				-- Attached to a branch: not a detached verify worktree.
				cb(false)
				return
			end
			run_git(entry, 1, { "-C", wt_dir, "status", "--porcelain" }, QUICK_MS, function(s2, out2, to2)
				cb(not to2 and s2 == 0 and out2 == "")
			end)
		end)
	end)
end

-- Issue worktree. Source is the verified `<remote>/<source_branch>`
-- (fetched first, bounded); a cached remote-tracking ref for that
-- same branch is the only fallback. Swarm sources `dev` (no
-- default/PRD fallback); every other mode sources the project
-- `default_branch` passed in by the host. Reuses a registered
-- `issue-<iid>` worktree on its current branch (no rename/reset/
-- checkout), except detached HEAD or a worktree on the project default.
-- Swarm also refuses other protected names and requires existing HEADs
-- and branches to contain the verified dev tip (fetched or cached).
-- Without a registered worktree, selects a validated `branch_override`
-- (suffixing collisions) or `issue/<iid>`, and creates it from the source
-- branch if it doesn't already exist.
-- `done` fires exactly once. `opts.fetch_on_reuse` requests a refresh
-- for ordinary reuse; Swarm always attempts to fetch before checking
-- dev ancestry.
function M.ensure(
	entry: LoadingEntry,
	root: string,
	default_branch: string,
	done: (WorktreeInfo?, string?) -> (),
	branch_override: string?,
	opts: EnsureOpts?
)
	if not alive(entry) then
		return
	end
	if type(root) ~= "string" or root == "" or type(default_branch) ~= "string" or not valid_branch_name(default_branch) then
		done(nil, "invalid_request")
		return
	end
	local finished = false
	local function complete(info: WorktreeInfo?, err: Failure?)
		if finished then
			return
		end
		finished = true
		if not alive(entry) then
			return
		end
		done(info, err)
	end
	main_checkout_root(entry, root, function(main_root, common_dir)
		if not alive(entry) then
			return
		end
		if main_root == nil or common_dir == nil then
			complete(nil, "main_checkout")
			return
		end
		local wt_dir = state_mod.worktree_dir(main_root, entry.iid)
		local fallback = state_mod.worktree_branch(entry.iid)
		if wt_dir == nil or fallback == nil then
			complete(nil, "invalid_request")
			return
		end
		local preferred = if type(branch_override) == "string" and valid_branch_name(branch_override) then branch_override else fallback
		local fetch_on_reuse = type(opts) == "table" and opts.fetch_on_reuse == true
		local swarm = entry.exec_mode == "swarm"
		local source_branch = source_branch_for(entry, default_branch)

		local function refuse_swarm_selection(branch: string): boolean
			if not swarm or not is_protected_head(branch, default_branch, true) then
				return false
			end
			complete(nil, "protected_branch")
			return true
		end

		-- Check configured merge names even if the tracking refs are absent,
		-- then check where Git's fetch refspec and symbolic refs lead.
		local function check_swarm_upstream(repo: string, branch: string, on_verified: () -> ())
			run_git(entry, 1, { "-C", repo, "config", "--get-all", "branch." .. branch .. ".merge" }, QUICK_MS, function(status, out, timed_out)
				if timed_out or (status ~= 0 and status ~= 1) or (status == 0 and trim(out) == "") then
					complete(nil, "upstream")
					return
				end
				if status == 1 then
					-- No configured upstream.
					on_verified()
					return
				end
				local function verify_ref_name(ref: string, remote: string?): boolean
					local name = string.match(ref, "^refs/heads/(.+)$")
					if name == nil and remote ~= nil and remote ~= "" and remote ~= "." then
						local prefix = "refs/remotes/" .. remote .. "/"
						if string.sub(ref, 1, #prefix) == prefix then
							name = string.sub(ref, #prefix + 1)
						end
					end
					if name == nil or name == "" or (name ~= "dev" and is_protected_head(name, default_branch, true)) then
						complete(nil, "protected_upstream")
						return false
					end
					return true
				end
				for ref in string.gmatch(out, "[^\n]+") do
					if not verify_ref_name(ref, nil) then
						return
					end
				end

				local branch_ref = "refs/heads/" .. branch
				run_git(entry, 1, { "-C", repo, "for-each-ref",
					"--format=%(refname)%09%(upstream)%09%(upstream:remotename)", branch_ref,
				}, QUICK_MS, function(s2, tracking, to2)
					local ref, upstream, remote = string.match(tracking, "^([^\t\n]+)\t([^\t\n]*)\t([^\t\n]*)\n$")
					if to2 or s2 ~= 0 or ref ~= branch_ref or upstream == nil or remote == nil then
						complete(nil, "upstream")
						return
					end
					if upstream == "" then
						on_verified()
						return
					end
					if not verify_ref_name(upstream, remote) then
						return
					end

					-- symbolic-ref follows aliases to their terminal target.
					run_git(entry, 1, { "-C", repo, "symbolic-ref", "--quiet", upstream }, QUICK_MS, function(s3, target, to3)
						if to3 or (s3 ~= 0 and s3 ~= 1) then
							complete(nil, "upstream")
							return
						end
						if s3 == 1 or verify_ref_name(trim(target), remote) then
							on_verified()
						end
					end)
				end)
			end)
		end

		-- Compare the frozen DEV object against the exact candidate branch.
		local function require_dev_ancestry(
			repo: string,
			dev_sha: string,
			head_ref: string,
			branch: string,
			on_verified: () -> ()
		)
			run_git(entry, 1, { "-C", repo, "--no-replace-objects", "merge-base", "--is-ancestor", dev_sha, head_ref }, QUICK_MS, function(status, _stdout, timed_out)
				if not timed_out and status == 0 then
					check_swarm_upstream(repo, branch, on_verified)
				elseif not timed_out and status == 1 then
					complete(nil, "not_on_dev")
				else
					complete(nil, "ancestry")
				end
			end)
		end

		local function verify_current_checkout(branch: string, on_verified: () -> ())
			verify_worktree(entry, wt_dir, branch, common_dir, function(ok)
				if not ok then
					complete(nil, "checkout_identity")
					return
				end
				on_verified()
			end)
		end

		local function verify_swarm_handoff(branch: string, dev_sha: string, on_verified: () -> ())
			-- Bind ancestry and upstream to the screened branch, not a
			-- potentially different HEAD. Verify that it is still checked
			-- out in this repository after fetch or add and before handoff.
			require_dev_ancestry(wt_dir, dev_sha, "refs/heads/" .. branch, branch, function()
				verify_current_checkout(branch, on_verified)
			end)
		end

		local function add_worktree(branch: string, start_point: string?, remote_base: string, fetch_failed: boolean, dev_sha: string?)
			local argv = if start_point == nil then { "-C", main_root, "worktree", "add", wt_dir, branch }
				else { "-C", main_root, "worktree", "add", "-b", branch, wt_dir, start_point }
			run_worktree_add(entry, argv, if start_point == nil then "attach_failed" else "add_failed", function(reason)
				if reason ~= nil then
					complete(nil, reason)
					return
				end
				local function finish_add()
					complete({
						path = wt_dir,
						branch = branch,
						base = if start_point ~= nil then remote_base else branch,
						main_root = main_root,
						fetch_failed = fetch_failed,
						created = true,
						created_branch = start_point ~= nil,
						remote_base = remote_base,
						dev_sha = dev_sha,
						verify_only = false,
					}, nil)
				end
				if dev_sha ~= nil then
					verify_swarm_handoff(branch, dev_sha, finish_add)
				else
					verify_current_checkout(branch, finish_add)
				end
			end)
		end

		local function create_new(branch: string)
			if refuse_swarm_selection(branch) then
				return
			end
			find_remote_for(entry, main_root, entry.host, entry.project_path, function(remote_name)
				if not alive(entry) then
					return
				end
				if remote_name == nil then
					complete(nil, "remote")
					return
				end
				local remote_base = remote_name .. "/" .. source_branch
				fetch_source(entry, main_root, remote_name, source_branch, function(fetch_failed)
					if not alive(entry) then
						return
					end
					resolve_source_base(entry, main_root, remote_name, source_branch, fetch_failed, function(base_ref, ff)
						if not alive(entry) then
							return
						end
						if base_ref == nil then
							complete(nil, if swarm then "dev_unavailable" else "default_unavailable")
							return
						end
						local head_ref = "refs/heads/" .. branch
						ref_exists(entry, main_root, head_ref, function(exists)
							if not alive(entry) then
								return
							end
							if exists then
								-- Attach as-is only after proving ancestry for Swarm.
								if swarm then
									require_dev_ancestry(main_root, base_ref, head_ref, branch, function()
										add_worktree(branch, nil, remote_base, ff, base_ref)
									end)
								else
									add_worktree(branch, nil, remote_base, ff, nil)
								end
								return
							end
							add_worktree(branch, base_ref, remote_base, ff, if swarm then base_ref else nil)
						end)
					end)
				end)
			end)
		end

		local function reuse_registered(on_branch: string)
			verify_current_checkout(on_branch, function()
				find_remote_for(entry, main_root, entry.host, entry.project_path, function(remote_name)
					if not alive(entry) then
						return
					end
					if remote_name == nil then
						complete(nil, "remote")
						return
					end
					local remote_base = remote_name .. "/" .. source_branch
					local function finish_reuse(fetch_failed: boolean, dev_sha: string?)
						complete({
							path = wt_dir,
							branch = on_branch,
							base = remote_base,
							main_root = main_root,
							fetch_failed = fetch_failed,
							created = false,
							created_branch = false,
							remote_base = remote_base,
							dev_sha = dev_sha,
							verify_only = false,
						}, nil)
					end
					if not swarm and not fetch_on_reuse then
						finish_reuse(false, nil)
						return
					end
					fetch_source(entry, main_root, remote_name, source_branch, function(fetch_failed)
						if not alive(entry) then
							return
						end
						if not swarm then
							finish_reuse(fetch_failed, nil)
							return
						end
						resolve_source_base(entry, main_root, remote_name, source_branch, fetch_failed, function(base_ref, ff)
							if base_ref == nil then
								complete(nil, "dev_unavailable")
								return
							end
							verify_swarm_handoff(on_branch, base_ref, function()
								finish_reuse(ff, base_ref)
							end)
						end)
					end)
				end)
			end)
		end

		local function create_with_preferred()
			if preferred == fallback then
				create_new(fallback)
				return
			end
			if refuse_swarm_selection(preferred) then
				return
			end
			ref_exists(entry, main_root, "refs/heads/" .. preferred, function(exists)
				if not alive(entry) then
					return
				end
				if not exists then
					create_new(preferred)
					return
				end
				local suffixed = state_mod.branch_with_iid_suffix(preferred, entry.iid)
				if suffixed ~= nil and valid_branch_name(suffixed) then
					ref_exists(entry, main_root, "refs/heads/" .. suffixed, function(suf_exists)
						if not alive(entry) then
							return
						end
						if suf_exists then
							create_new(fallback)
							return
						end
						create_new(suffixed)
					end)
					return
				end
				create_new(fallback)
			end)
		end

		worktree_at(entry, main_root, wt_dir, function(registered, on_branch)
			if not alive(entry) then
				return
			end
			if registered then
				if on_branch == nil or on_branch == "" then
					complete(nil, "detached")
					return
				end
				if is_protected_head(on_branch, default_branch, swarm) then
					complete(nil, "protected_branch")
					return
				end
				reuse_registered(on_branch)
				return
			end
			if tern.fs.exists(wt_dir) then
				complete(nil, "occupied")
				return
			end
			create_with_preferred()
		end)
	end)
end

-- A validated, path-safe launch token for verify-only worktrees:
-- only a host-generated hex launch id (8-64 chars, as the host's
-- swarm launch-id gate requires). Never derived from GitLab free
-- text, titles, or URLs; a missing/invalid id refuses outright.
local function verify_launch_token(entry: LoadingEntry): string?
	if type(entry.launch_id) == "string" and string.match(entry.launch_id, "^[0-9a-fA-F]+$") ~= nil
		and #entry.launch_id >= 8 and #entry.launch_id <= 64 then
		return entry.launch_id
	end
	return nil
end

-- Verify-only checkout: a DISTINCT, launch-scoped detached worktree
-- at the freshly fetched `<remote>/dev` SHA, for read-only
-- verification (triaged Swarm leader only). The add is bound to the
-- SHA resolved from `refs/remotes/<remote>/dev` BEFORE the add (not
-- the moving ref), and post-add HEAD must equal that SHA. Never
-- reuses an issue worktree or a dirty branch, never creates a
-- branch, refuses when the fetch fails (no stale-cache fallback).
-- A second call with the same launch id reuses the existing
-- worktree only when it is detached, at the current dev SHA, and
-- clean; a different launch id always gets a fresh worktree.
-- Existing paths are never deleted or reset.
function M.ensure_verify_only(
	entry: LoadingEntry,
	root: string,
	dev_branch: string,
	done: (WorktreeInfo?, string?) -> ()
)
	if not alive(entry) then
		return
	end
	if type(root) ~= "string" or root == "" or type(dev_branch) ~= "string" or not valid_branch_name(dev_branch) then
		done(nil, "invalid_request")
		return
	end
	local finished = false
	local function complete(info: WorktreeInfo?, err: Failure?)
		if finished then
			return
		end
		finished = true
		if not alive(entry) then
			return
		end
		done(info, err)
	end
	main_checkout_root(entry, root, function(main_root, common_dir)
		if not alive(entry) then
			return
		end
		if main_root == nil or common_dir == nil then
			complete(nil, "main_checkout")
			return
		end
		-- Verify-only is a Swarm concept: non-swarm launches source the
		-- project default, so a stray verify-only call outside swarm
		-- must refuse rather than open a detached default checkout.
		if entry.exec_mode ~= "swarm" then
			complete(nil, "verify_request")
			return
		end
		local launch_token = verify_launch_token(entry)
		if launch_token == nil then
			complete(nil, "verify_request")
			return
		end
		local wt_dir = main_root .. ".worktrees/verify-" .. tostring(entry.iid) .. "-" .. launch_token
		find_remote_for(entry, main_root, entry.host, entry.project_path, function(remote_name)
			if not alive(entry) then
				return
			end
			if remote_name == nil then
				complete(nil, "remote")
				return
			end
			local remote_base = remote_name .. "/" .. dev_branch
			local base_ref = "refs/remotes/" .. remote_name .. "/" .. dev_branch
			fetch_source(entry, main_root, remote_name, dev_branch, function(fetch_failed)
				if not alive(entry) then
					return
				end
				if fetch_failed then
					complete(nil, "verify_fetch")
					return
				end
				run_git(entry, 1, { "-C", main_root, "rev-parse", "--verify", "--quiet", base_ref }, WORKTREE_MS, function(_status, stdout, _timed_out)
					if not alive(entry) then
						return
					end
					local head_sha = trim(stdout)
					if head_sha == "" then
						complete(nil, "dev_unavailable")
						return
					end
					if tern.fs.exists(wt_dir) then
						-- Same launch: reuse only if detached, at the
						-- current dev SHA, and clean. Never delete or
						-- reset an unknown existing path.
						worktree_at(entry, main_root, wt_dir, function(registered, _branch)
							if not alive(entry) then
								return
							end
							if not registered then
								complete(nil, "occupied")
								return
							end
							verify_existing_detached_clean(entry, wt_dir, common_dir, head_sha, function(ok_reuse)
								if not alive(entry) then
									return
								end
								if not ok_reuse then
									complete(nil, "verify_reuse")
									return
								end
								complete({
									path = wt_dir,
									branch = "",
									base = remote_base,
									main_root = main_root,
									fetch_failed = false,
									created = false,
									created_branch = false,
									remote_base = remote_base,
									verify_only = true,
								}, nil)
							end)
						end)
						return
					end
					run_worktree_add(entry, { "-C", main_root, "worktree", "add", "--detach", wt_dir, head_sha }, "verify_add_failed", function(reason)
						if not alive(entry) then
							return
						end
						if reason ~= nil then
							complete(nil, reason)
							return
						end
						verify_detached_worktree(entry, wt_dir, common_dir, head_sha, function(ok)
							if not alive(entry) then
								return
							end
							if not ok then
								complete(nil, "checkout_identity")
								return
							end
							complete({
								path = wt_dir,
								branch = "",
								base = remote_base,
								main_root = main_root,
								fetch_failed = false,
								created = true,
								created_branch = false,
								remote_base = remote_base,
								verify_only = true,
							}, nil)
						end)
					end)
				end)
			end)
		end)
	end)
end

return M
