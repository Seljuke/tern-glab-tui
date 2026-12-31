--!strict
-- DEV-first worktree core fixtures (Task 3 prep). Drives the REAL
-- plugin/lib/issue_worktree.luau against REAL git repositories built
-- in the sandbox by this harness (via tern.process.run, the same
-- primitive host.luau uses), so fetch / worktree add / porcelain
-- parsing all run against a real git.
--
-- Fixture shape (per case, under $ISSUE_WORKTREE_DEV_FIXTURES):
--   bare.git/   bare "origin" remote with branches dev, main, prd on
--               distinct commits over a shared root.
--   <name>/     clone whose remote.origin.url is
--               https://gitlab.example/group/proj, rewritten by a
--               url.<bare>.insteadOf config entry to the bare repo
--               (git config, so fetch works offline; find_remote_for
--               still reads the configured https URL, as in production).

local issue_worktree = require("./lib/issue_worktree")
local git_argv = require("./lib/git_argv")

local function report_dir(): string
	local env = tern.getenv("ISSUE_WORKTREE_DEV_REPORT")
	if type(env) == "string" and env ~= "" and string.sub(env, 1, 1) == "/" then
		return env
	end
	return "/tmp/issue-worktree-dev-report"
end

local function fixtures_dir(): string
	local env = tern.getenv("ISSUE_WORKTREE_DEV_FIXTURES")
	if type(env) == "string" and env ~= "" and string.sub(env, 1, 1) == "/" then
		return env
	end
	return "/tmp/issue-worktree-dev-fixtures"
end

local REPORT = report_dir()
local FIXTURES = fixtures_dir()
local BARE = FIXTURES .. "/bare.git"
local SEED = FIXTURES .. "/seed"
local DEAD = FIXTURES .. "/no-such-remote.git"
local HTTPS_URL = "https://gitlab.example/group/proj"

local fails = 0
local lines: { string } = {}

local function ok(name: string, cond: boolean, detail: string?)
	if cond then
		table.insert(lines, "PASS " .. name)
	else
		fails += 1
		table.insert(lines, "FAIL " .. name .. (if detail then (" — " .. detail) else ""))
	end
end

-- Fixture git runner: tern.process.run, callback (status, stdout).
local function run_git(args: { string }, cb: ((number, string) -> ()))
	local ok_spawn = pcall(function()
		tern.process.run(git_argv.argv("git", args), {
			cwd = tern.plugin.data,
			timeout_ms = 30000,
			env = { GIT_TERMINAL_PROMPT = "0", GIT_ASKPASS = "", SSH_ASKPASS = "", LC_ALL = "C" },
		}, function(r)
			cb(
				if type(r) == "table" and type(r.status) == "number" then r.status else -1,
				if type(r) == "table" and type(r.stdout) == "string" then r.stdout else ""
			)
		end)
	end)
	if not ok_spawn then
		cb(-1, "")
	end
end

local function run_steps(steps: { { string } }, cb: (() -> ()))
	local function step(idx: number)
		if idx > #steps then
			cb()
			return
		end
		run_git(steps[idx], function()
			step(idx + 1)
		end)
	end
	step(1)
end

local function commit_args(repo: string, msg: string): { string }
	return { "-C", repo, "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "--allow-empty", "-m", msg }
end

local function build_origin(done: (() -> ()))
	run_steps({
		{ "init", "--bare", "-q", BARE },
		{ "init", "-q", "-b", "main", SEED },
		commit_args(SEED, "root"),
		{ "-C", SEED, "push", "-q", BARE, "main" },
		{ "-C", SEED, "checkout", "-q", "-b", "dev" },
		commit_args(SEED, "dev-tip"),
		{ "-C", SEED, "push", "-q", BARE, "dev" },
		{ "-C", SEED, "checkout", "-q", "-b", "prd", "main" },
		commit_args(SEED, "prd-tip"),
		{ "-C", SEED, "push", "-q", BARE, "prd" },
		{ "-C", SEED, "checkout", "-q", "main" },
		commit_args(SEED, "main-tip"),
		{ "-C", SEED, "push", "-q", BARE, "main" },
	}, done)
end

-- Fresh clone named `name`; remote URL is the https form, insteadOf
-- rewrites it to the bare repo for fetch.
local function fresh_clone(name: string, cb: (string) -> ())
	local root = FIXTURES .. "/" .. name
	run_git({ "clone", "-q", BARE, root }, function(status)
		if status ~= 0 then
			cb(root)
			return
		end
		run_git({ "-C", root, "config", "url." .. BARE .. ".insteadOf", HTTPS_URL }, function()
			run_git({ "-C", root, "remote", "set-url", "origin", HTTPS_URL }, function()
				cb(root)
			end)
		end)
	end)
end

-- Point the clone's fetch at a nonexistent local path: the https URL
-- still matches find_remote_for, but every fetch fails immediately.
local function break_fetch(root: string, cb: (() -> ()))
	run_git({ "-C", root, "config", "--unset-all", "url." .. BARE .. ".insteadOf" }, function()
		run_git({ "-C", root, "config", "url." .. DEAD .. ".insteadOf", HTTPS_URL }, function()
			cb()
		end)
	end)
end

local function fetch_ref(root: string, branch: string, cb: (() -> ()))
	run_git({ "-C", root, "fetch", "--quiet", "origin", branch .. ":refs/remotes/origin/" .. branch }, function()
		cb()
	end)
end

local function ref_sha(root: string, ref: string, cb: (string) -> ())
	run_git({ "-C", root, "rev-parse", "--verify", "--quiet", ref }, function(_s, out)
		cb(string.match(out, "^([^\n]+)") or "")
	end)
end

local function head_sha(wt_dir: string, cb: (string) -> ())
	run_git({ "-C", wt_dir, "rev-parse", "--verify", "--quiet", "HEAD" }, function(_s, out)
		cb(string.match(out, "^([^\n]+)") or "")
	end)
end

local function head_branch(wt_dir: string, cb: (string) -> ())
	run_git({ "-C", wt_dir, "symbolic-ref", "--short", "HEAD" }, function(_s, out)
		cb(string.match(out, "^([^\n]+)") or "")
	end)
end

local function local_branch_exists(root: string, branch: string, cb: (boolean) -> ())
	run_git({ "-C", root, "show-ref", "--verify", "--quiet", "refs/heads/" .. branch }, function(status)
		cb(status == 0)
	end)
end

local function delete_remote_refs(root: string, refs: { string }, cb: (() -> ()))
	local function del(idx: number)
		if idx > #refs then
			cb()
			return
		end
		run_git({ "-C", root, "update-ref", "-d", refs[idx] }, function()
			del(idx + 1)
		end)
	end
	del(1)
end

local function make_entry(iid: number, launch_id: string?, exec_mode: string?): any
	return {
		host = "gitlab.example",
		project_path = "group/proj",
		iid = iid,
		launch_id = launch_id,
		exec_mode = exec_mode,
		cancelled = false,
		closed = false,
		child = nil,
		timer = nil,
	}
end

-- Write `content` to `path` (fixture setup only).
local function write_file(path: string, content: string, cb: (() -> ()))
	pcall(function()
		tern.fs.write(path, content)
	end)
	cb()
end

-- True when `path` has any untracked or modified entry (git status
-- --porcelain non-empty), i.e. the tree is not clean.
local function tree_dirty(path: string, cb: (boolean) -> ())
	run_git({ "-C", path, "status", "--porcelain" }, function(status, out)
		cb(status ~= 0 or string.match(out, "^%s*%S") ~= nil)
	end)
end

local cases: { { [string]: any } } = {}
local function case(name: string, fn: (string, (() -> ())) -> ())
	table.insert(cases, { name = name, fn = fn })
end

-- (a) New worktree created from <remote>/dev, not from default_branch.
case("a", function(name: string, finish: (() -> ()))
	fresh_clone("case-a", function(root)
		local entry = make_entry(101, nil, "swarm")
		issue_worktree.ensure(entry, root, "main", function(info, err)
			local wt_dir = root .. ".worktrees/issue-101"
			head_branch(wt_dir, function(seen_branch)
				head_sha(wt_dir, function(head)
					local_branch_exists(root, "issue/101", function(local_exists)
						-- Read the remote-tracking dev tip only after
						-- ensure_dev's fetch, so the comparison is real.
						ref_sha(root, "refs/remotes/origin/dev", function(dev_tip)
							ok(name .. " created from remote dev", info ~= nil and err == nil, "err=" .. tostring(err))
							ok(name .. " created flag", info ~= nil and info.created == true, "created=" .. tostring(info and info.created))
							ok(name .. " branch issue/101", info ~= nil and info.branch == "issue/101", "branch=" .. tostring(info and info.branch))
							ok(name .. " remote_base origin/dev", info ~= nil and info.remote_base == "origin/dev", "remote_base=" .. tostring(info and info.remote_base))
							ok(name .. " base is origin/dev", info ~= nil and info.base == "origin/dev", "base=" .. tostring(info and info.base))
							ok(name .. " path is issue-101", info ~= nil and info.path == wt_dir, "path=" .. tostring(info and info.path))
							ok(name .. " not verify-only", info ~= nil and info.verify_only == false, "verify_only=" .. tostring(info and info.verify_only))
							ok(name .. " local branch created", local_exists)
							ok(name .. " HEAD is dev tip", head ~= "" and dev_tip ~= "" and head == dev_tip, "head=" .. head .. " dev=" .. dev_tip)
							ok(name .. " checked out branch", seen_branch == "issue/101", "seen=" .. seen_branch)
							finish()
						end)
					end)
				end)
			end)
		end)
	end)
end)

-- (b) Missing dev ref (fetch broken + no remote-tracking cache) =>
-- refusal, no worktree dir.
case("b", function(name: string, finish: (() -> ()))
	fresh_clone("case-b", function(root)
		delete_remote_refs(root, { "refs/remotes/origin/dev", "refs/remotes/origin/main", "refs/remotes/origin/prd" }, function()
			break_fetch(root, function()
				local entry = make_entry(102, nil, "swarm")
				issue_worktree.ensure(entry, root, "main", function(info, err)
					local wt_dir = root .. ".worktrees/issue-102"
					ok(name .. " refusal on missing dev", info == nil and err == "dev_unavailable")
					ok(name .. " no worktree dir", not tern.fs.exists(wt_dir))
					finish()
				end)
			end)
		end)
	end)
end)

-- Failed checkout can leave a new branch behind. Report the actual
-- write stage on creation, attachment on retry, and detached verification.
case("add-write", function(name: string, finish: (() -> ()))
	fresh_clone("case-add-write", function(root)
		local wt = root .. ".worktrees/issue-190"
		local function attempt(retry: boolean)
			local label = if retry then "attach retained branch" else "new branch"
			issue_worktree.ensure(make_entry(190, nil, "swarm"), root, "dev", function(info, err)
				ok(name .. " " .. label .. " returns only a safe write reason", info == nil and err == "checkout_write")
				ref_sha(root, "refs/heads/issue/190", function(tip)
					ref_sha(root, "refs/remotes/origin/dev", function(dev)
						ok(name .. " " .. label .. " preserves DEV branch without checkout",
							tip ~= "" and tip == dev and not tern.fs.exists(wt))
						if not retry then
							attempt(true)
							return
						end
						issue_worktree.ensure_verify_only(make_entry(191, "abc12345", "swarm"), root, "dev", function(verify, why)
							ok(name .. " detached checkout write failure", verify == nil and why == "checkout_write"
								and not tern.fs.exists(root .. ".worktrees/verify-191-abc12345"))
							finish()
						end)
					end)
				end)
			end)
		end
		attempt(false)
	end)
end)

-- A real add refusal (branch already checked out in the main checkout)
-- must not be diagnosed as a file write failure.
case("attach-in-use", function(name: string, finish: (() -> ()))
	fresh_clone("case-attach-in-use", function(root)
		run_git({ "-C", root, "checkout", "-q", "-b", "issue/192", "refs/remotes/origin/dev" }, function(status)
			ok(name .. " fixture occupies branch", status == 0)
			issue_worktree.ensure(make_entry(192, nil, "swarm"), root, "dev", function(info, err)
				ok(name .. " Git refused attachment", info == nil and err == "attach_failed")
				head_branch(root, function(branch)
					ok(name .. " preserved the main checkout", branch == "issue/192" and not tern.fs.exists(root .. ".worktrees/issue-192"))
					finish()
				end)
			end)
		end)
	end)
end)

-- (c1) Cached */dev fallback accepted when fetch fails.
case("c1", function(name: string, finish: (() -> ()))
	fresh_clone("case-c1", function(root)
		fetch_ref(root, "dev", function()
			ref_sha(root, "refs/remotes/origin/dev", function(dev_tip)
				break_fetch(root, function()
					local entry = make_entry(103, nil, "swarm")
					issue_worktree.ensure(entry, root, "main", function(info, err)
						head_sha(root .. ".worktrees/issue-103", function(head)
							ok(name .. " cached dev fallback accepted", info ~= nil and err == nil, "err=" .. tostring(err))
							ok(name .. " fetch_failed flag", info ~= nil and info.fetch_failed == true, "fetch_failed=" .. tostring(info and info.fetch_failed))
							ok(name .. " HEAD at cached dev", head ~= "" and head == dev_tip, "head=" .. head .. " dev=" .. dev_tip)
							finish()
						end)
					end)
				end)
			end)
		end)
	end)
end)

-- (c2) Cached default/main fallback rejected: only */main cached,
-- dev fetch fails => refusal, no worktree.
case("c2", function(name: string, finish: (() -> ()))
	fresh_clone("case-c2", function(root)
		delete_remote_refs(root, { "refs/remotes/origin/dev", "refs/remotes/origin/prd" }, function()
			break_fetch(root, function()
				local entry = make_entry(104, nil, "swarm")
				issue_worktree.ensure(entry, root, "main", function(info, err)
					ok(name .. " cached main rejected", info == nil and type(err) == "string" and err ~= "", "info=" .. tostring(info))
					ok(name .. " no worktree dir", not tern.fs.exists(root .. ".worktrees/issue-104"))
					finish()
				end)
			end)
		end)
	end)
end)

-- Git fetches only the primary URL. A matching secondary URL must
-- not authorize a fork tip (fresh or cached); ordinary mode is unchanged.
case("remote-primary", function(name: string, finish: (() -> ()))
	fresh_clone("case-remote-primary", function(root)
		local fork = FIXTURES .. "/fork fetch repo.git"
		local function reject_fork(iid: number, label: string, done: () -> ())
			issue_worktree.ensure(make_entry(iid, nil, "swarm"), root, "main", function(info, err)
				ok(name .. " rejects " .. label .. " fork DEV", info == nil and err ~= nil
					and not tern.fs.exists(root .. ".worktrees/issue-" .. tostring(iid)),
					"pin=" .. tostring(info and info.dev_sha) .. " err=" .. tostring(err))
				done()
			end)
		end
		ref_sha(root, "refs/remotes/origin/prd", function(fork_tip)
			ref_sha(root, "refs/remotes/origin/dev", function(project_tip)
				ok(name .. " fork DEV and project DEV differ", fork_tip ~= "" and project_tip ~= "" and fork_tip ~= project_tip)
				run_steps({
					{ "init", "--bare", "-q", fork },
					{ "-C", root, "push", "-q", fork, "refs/remotes/origin/prd:refs/heads/dev", "refs/remotes/origin/prd:refs/heads/main" },
					{ "-C", root, "config", "remote.origin.url", fork },
					{ "-C", root, "config", "--add", "remote.origin.url", HTTPS_URL },
					{ "-C", root, "update-ref", "-d", "refs/remotes/origin/dev" },
					{ "-C", root, "update-ref", "-d", "refs/remotes/origin/main" },
				}, function()
					reject_fork(170, "fresh", function()
						issue_worktree.ensure(make_entry(173, nil, "default"), root, "main", function(info, err)
							head_sha(root .. ".worktrees/issue-173", function(head)
								ok(name .. " ordinary selection still accepts matching secondary URL", info ~= nil and err == nil
									and info.remote_base == "origin/main" and head == fork_tip, "head=" .. head .. " err=" .. tostring(err))
								run_steps({
									{ "-C", root, "config", "--replace-all", "remote.origin.url", DEAD },
									{ "-C", root, "config", "--add", "remote.origin.url", HTTPS_URL },
									{ "-C", root, "update-ref", "refs/remotes/origin/dev", fork_tip },
								}, function()
									reject_fork(171, "cached", function()
										ref_sha(root, "refs/remotes/origin/dev", function(cached)
											ok(name .. " refusal preserves fork cache", cached == fork_tip, "cached=" .. cached)
											run_git({ "-C", root, "remote", "add", "project", HTTPS_URL }, function()
												issue_worktree.ensure(make_entry(172, nil, "swarm"), root, "main", function(chosen, choose_err)
													ok(name .. " chooses the remote with a matching primary URL", chosen ~= nil and choose_err == nil
														and chosen.remote_base == "project/dev" and chosen.dev_sha == project_tip,
														"base=" .. tostring(chosen and chosen.remote_base) .. " err=" .. tostring(choose_err))
													finish()
												end)
											end)
										end)
									end)
								end)
							end)
						end)
					end)
				end)
			end)
		end)
	end)
end)

-- Swarm reuses a branch with its own commit on top of either freshly
-- fetched dev or a verified cached dev when fetch fails.
case("d-descendant", function(name: string, finish: (() -> ()))
	fresh_clone("case-d-descendant", function(root)
		local wt_dir = root .. ".worktrees/issue-105"
		local function check_reuse(label: string, fetch_failed: boolean, done: () -> ())
			issue_worktree.ensure(make_entry(105, nil, "swarm"), root, "main", function(info, err)
				ok(name .. " reused with " .. label .. " dev", info ~= nil and err == nil and not info.created
					and info.path == wt_dir and info.branch == "issue/105" and info.remote_base == "origin/dev"
					and info.fetch_failed == fetch_failed, "err=" .. tostring(err) .. " fetch_failed=" .. tostring(info and info.fetch_failed))
				done()
			end)
		end
		run_git({ "-C", root, "worktree", "add", "-b", "issue/105", wt_dir, "refs/remotes/origin/dev" }, function()
			run_git(commit_args(wt_dir, "issue commit ahead of dev"), function(status)
				ok(name .. " fixture committed on top of dev", status == 0)
				head_sha(wt_dir, function(before_head)
					check_reuse("fetched", false, function()
						break_fetch(root, function()
							check_reuse("cached", true, function()
								head_sha(wt_dir, function(after_head)
									ok(name .. " HEAD unchanged", after_head ~= "" and after_head == before_head, "before=" .. before_head .. " after=" .. after_head)
									finish()
								end)
							end)
						end)
					end)
				end)
			end)
		end)
	end)
end)

-- A worktree at the old dev tip cannot be reused once dev advances,
-- even when the caller did not explicitly request a fetch on reuse.
case("d-advanced", function(name: string, finish: (() -> ()))
	fresh_clone("case-d-advanced", function(root)
		local wt_dir = root .. ".worktrees/issue-115"
		run_steps({
			{ "-C", root, "worktree", "add", "-b", "issue/115", wt_dir, "refs/remotes/origin/dev" },
			{ "-C", SEED, "checkout", "-q", "dev" },
			commit_args(SEED, "dev-advance"),
			{ "-C", SEED, "push", "-q", BARE, "dev" },
		}, function()
			issue_worktree.ensure(make_entry(115, nil, "swarm"), root, "main", function(info, err)
				ok(name .. " refused after fetching advanced dev", info == nil and err == "not_on_dev")
				finish()
			end)
		end)
	end)
end)

-- The fetch's reference transaction switches the checkout to a
-- protected branch at DEV. Ancestry alone cannot justify reuse.
case("d-fetch-switch", function(name: string, finish: (() -> ()))
	fresh_clone("case-d-fetch-switch", function(root)
		local wt_dir = root .. ".worktrees/issue-174"
		run_steps({
			{ "-C", root, "worktree", "add", "-b", "issue/174", wt_dir, "refs/remotes/origin/dev" },
			{ "-C", wt_dir, "branch", "prd", "HEAD" },
			{ "-C", root, "update-ref", "-d", "refs/remotes/origin/dev" },
			{ "-C", root, "config", "core.hooksPath", FIXTURES .. "/hooks" },
		}, function()
			issue_worktree.ensure(make_entry(174, nil, "swarm"), root, "main", function(info, err)
				ok(name .. " refuses reuse after checked-out branch changes", info == nil and err ~= nil,
					"reported branch=" .. tostring(info and info.branch) .. " err=" .. tostring(err))
				head_branch(wt_dir, function(branch)
					ok(name .. " fixture switched to PRD and refusal did not switch back", branch == "prd", "branch=" .. branch)
					finish()
				end)
			end)
		end)
	end)
end)

-- A checkout hook can change the selected branch's ref or upstream
-- without changing its name. Refusal must not undo the hook's changes.
case("d-add-hook", function(name: string, finish: (() -> ()))
	fresh_clone("case-d-add-hook", function(root)
		run_git({ "-C", root, "config", "core.hooksPath", FIXTURES .. "/hooks" }, function()
			issue_worktree.ensure(make_entry(175, nil, "swarm"), root, "main", function(info, err)
				ok(name .. " refuses new branch redirected to a PRD-only SHA", info == nil and err ~= nil,
					"branch=" .. tostring(info and info.branch) .. " err=" .. tostring(err))
				head_sha(root .. ".worktrees/issue-175", function(head)
					ref_sha(root, "refs/remotes/origin/prd", function(prd)
						ok(name .. " preserves the hook's SHA change", head ~= "" and head == prd, "head=" .. head .. " prd=" .. prd)
						issue_worktree.ensure(make_entry(176, nil, "swarm"), root, "main", function(tracked, track_err)
							ok(name .. " refuses new branch redirected to a PRD upstream", tracked == nil and track_err ~= nil,
								"branch=" .. tostring(tracked and tracked.branch) .. " err=" .. tostring(track_err))
							run_git({ "-C", root .. ".worktrees/issue-176", "rev-parse", "--symbolic-full-name", "@{upstream}" }, function(status, out)
								ok(name .. " preserves the hook's upstream change", status == 0 and out == "refs/remotes/origin/prd\n", out)
								finish()
							end)
						end)
					end)
				end)
			end)
		end)
	end)
end)

-- An ordinary-looking issue branch at the PRD tip must not be
-- handed to Swarm. Ordinary launches can reuse that very worktree.
case("d-prd", function(name: string, finish: (() -> ()))
	fresh_clone("case-d-prd", function(root)
		local wt_dir = root .. ".worktrees/issue-158"
		local function check_swarm_refusal(label: string, done: () -> ())
			issue_worktree.ensure(make_entry(158, nil, "swarm"), root, "main", function(info, err)
				ok(name .. " refused PRD-based worktree with " .. label .. " dev", info == nil and err == "not_on_dev")
				done()
			end, nil, { fetch_on_reuse = true })
		end
		local function check_unchanged_and_reuse()
			ref_sha(root, "refs/remotes/origin/prd", function(prd_tip)
				head_sha(wt_dir, function(head)
					ok(name .. " HEAD is still at the PRD tip", head ~= "" and head == prd_tip, "head=" .. head .. " prd=" .. prd_tip)
					head_branch(wt_dir, function(branch)
						ok(name .. " checked-out branch unchanged", branch == "issue/158", "branch=" .. branch)
						run_git({ "-C", wt_dir, "status", "--porcelain" }, function(status, out)
							ok(name .. " staged local file unchanged", status == 0 and out == "A  keep.txt\n", "status=" .. tostring(status) .. " porcelain=" .. out)
							issue_worktree.ensure(make_entry(158, nil, "default"), root, "main", function(info, err)
								ok(name .. " ordinary launch reused the same PRD-based worktree", info ~= nil and err == nil and not info.created
									and info.path == wt_dir and info.branch == "issue/158" and info.remote_base == "origin/main", "err=" .. tostring(err))
								finish()
							end)
						end)
					end)
				end)
			end)
		end
		run_git({ "-C", root, "worktree", "add", "-b", "issue/158", wt_dir, "refs/remotes/origin/prd" }, function()
			write_file(wt_dir .. "/keep.txt", "local changes\n", function()
				run_git({ "-C", wt_dir, "add", "keep.txt" }, function()
					check_swarm_refusal("fetched", function()
						break_fetch(root, function()
							check_swarm_refusal("cached", check_unchanged_and_reuse)
						end)
					end)
				end)
			end)
		end)
	end)
end)

-- A DEV descendant can still track production. Neither attachment nor
-- registered reuse may hand such a branch to Swarm, or change its upstream.
case("d-prod-upstream", function(name: string, finish: (() -> ()))
	fresh_clone("case-d-prod-upstream", function(root)
		local wt = root .. ".worktrees/issue-168"
		run_steps({
			{ "-C", root, "branch", "issue/168", "refs/remotes/origin/dev" },
			{ "-C", root, "config", "branch.issue/168.remote", "origin" },
			{ "-C", root, "config", "branch.issue/168.merge", "refs/heads/prd" },
		}, function()
			issue_worktree.ensure(make_entry(168, nil, "swarm"), root, "main", function(info, err)
				ok(name .. " refused before attachment", info == nil and err ~= nil and not tern.fs.exists(wt), tostring(err))
				issue_worktree.ensure(make_entry(168, nil, "default"), root, "main", function(ordinary, ordinary_err)
					ok(name .. " ordinary issue may attach", ordinary ~= nil and ordinary_err == nil, tostring(ordinary_err))
					issue_worktree.ensure(make_entry(168, nil, "swarm"), root, "main", function(reused, reuse_err)
						ok(name .. " refused registered reuse", reused == nil and reuse_err ~= nil, tostring(reuse_err))
						run_git({ "-C", wt, "rev-parse", "--symbolic-full-name", "@{upstream}" }, function(status, out)
							ok(name .. " preserved production upstream", status == 0 and out == "refs/remotes/origin/prd\n", out)
							finish()
						end)
					end)
				end)
			end)
		end)
	end)
end)

-- The merge name and the tracking name can look safe while the
-- tracking ref is a symbolic alias for production.
case("d-upstream-alias", function(name: string, finish: (() -> ()))
	fresh_clone("case-d-upstream-alias", function(root)
		local wt_dir = root .. ".worktrees/issue-177"
		local alias = "refs/remotes/origin/integration"
		local prod = "refs/remotes/origin/prod"
		local function check_healthy()
			run_git({ "-C", root, "symbolic-ref", alias, "refs/remotes/origin/dev" }, function()
				issue_worktree.ensure(make_entry(177, nil, "swarm"), root, "main", function(info, err)
					ok(name .. " reuses a DEV branch with a healthy tracking alias", info ~= nil and err == nil and not info.created, tostring(err))
					run_git({ "-C", root, "update-ref", "--no-deref", "-d", alias }, function()
						issue_worktree.ensure(make_entry(177, nil, "swarm"), root, "main", function(missing, missing_err)
							ok(name .. " still allows a missing unprotected tracking ref", missing ~= nil and missing_err == nil, tostring(missing_err))
							finish()
						end)
					end)
				end)
			end)
		end
		run_steps({
			{ "-C", root, "branch", "issue/177", "refs/remotes/origin/dev" },
			{ "-C", root, "config", "branch.issue/177.remote", "origin" },
			{ "-C", root, "config", "branch.issue/177.merge", "refs/heads/integration" },
			{ "-C", root, "update-ref", prod, "refs/remotes/origin/prd" },
			{ "-C", root, "symbolic-ref", alias, prod },
		}, function()
			issue_worktree.ensure(make_entry(177, nil, "swarm"), root, "main", function(info, err)
				ok(name .. " refuses production alias before attachment", info == nil and err ~= nil and not tern.fs.exists(wt_dir), tostring(err))
				issue_worktree.ensure(make_entry(177, nil, "default"), root, "main", function(ordinary, ordinary_err)
					ok(name .. " ordinary launch may use the branch", ordinary ~= nil and ordinary_err == nil and ordinary.branch == "issue/177", tostring(ordinary_err))
					issue_worktree.ensure(make_entry(177, nil, "swarm"), root, "main", function(reused, reuse_err)
						ok(name .. " refuses production alias on registered reuse", reused == nil and reuse_err ~= nil, tostring(reuse_err))
						run_git({ "-C", wt_dir, "symbolic-ref", "--quiet", alias }, function(status, out)
							ok(name .. " refusal preserves the alias", status == 0 and out == prod .. "\n", out)
							check_healthy()
						end)
					end)
				end)
			end)
		end)
	end)
end)

-- A custom fetch refspec may map a benign merge name directly to a
-- production tracking ref without a symbolic alias.
case("d-upstream-refspec", function(name: string, finish: (() -> ()))
	fresh_clone("case-d-upstream-refspec", function(root)
		local dest = "refs/remotes/mirror/prod"
		run_steps({
			{ "-C", root, "branch", "issue/178", "refs/remotes/origin/dev" },
			{ "-C", root, "config", "remote.mirror.url", BARE },
			{ "-C", root, "config", "remote.mirror.fetch", "+refs/heads/integration:" .. dest },
			{ "-C", root, "config", "branch.issue/178.remote", "mirror" },
			{ "-C", root, "config", "branch.issue/178.merge", "refs/heads/integration" },
			{ "-C", root, "update-ref", dest, "refs/remotes/origin/prd" },
		}, function()
			run_git({ "-C", root, "rev-parse", "--symbolic-full-name", "issue/178@{upstream}" }, function(status, out)
				ok(name .. " fixture tracks the custom production destination", status == 0 and out == dest .. "\n", out)
				issue_worktree.ensure(make_entry(178, nil, "swarm"), root, "main", function(info, err)
					ok(name .. " refuses production fetch destination", info == nil and err ~= nil
						and not tern.fs.exists(root .. ".worktrees/issue-178"), tostring(err))
					finish()
				end)
			end)
		end)
	end)
end)

-- A replacement commit makes Git appear to place a PRD-only branch on
-- DEV. Swarm must judge ancestry using the original commit objects.
case("d-replace-ancestry", function(name: string, finish: (() -> ()))
	fresh_clone("case-d-replace-ancestry", function(root)
		local wt_dir = root .. ".worktrees/issue-179"
		run_steps({
			{ "-C", root, "branch", "--no-track", "issue/179", "refs/remotes/origin/prd" },
			{ "-C", root, "replace", "--graft", "refs/remotes/origin/prd", "refs/remotes/origin/dev" },
		}, function()
			run_git({ "-C", root, "merge-base", "--is-ancestor", "refs/remotes/origin/dev", "refs/heads/issue/179" }, function(status)
				ok(name .. " fixture replacement makes PRD appear DEV-based", status == 0)
				issue_worktree.ensure(make_entry(179, nil, "swarm"), root, "main", function(info, err)
					ok(name .. " refuses forged ancestry before attachment", info == nil and err == "not_on_dev" and not tern.fs.exists(wt_dir))
					issue_worktree.ensure(make_entry(179, nil, "default"), root, "main", function(ordinary, ordinary_err)
						ok(name .. " ordinary launch may use the branch", ordinary ~= nil and ordinary_err == nil and ordinary.branch == "issue/179", tostring(ordinary_err))
						issue_worktree.ensure(make_entry(179, nil, "swarm"), root, "main", function(reused, reuse_err)
							ok(name .. " refuses forged ancestry on registered reuse", reused == nil and reuse_err == "not_on_dev")
							finish()
						end)
					end)
				end)
			end)
		end)
	end)
end)

-- An unregistered, PRD-based fallback must not be attached for Swarm.
-- The ordinary flow can still attach that very branch without moving it.
case("d-unattached-prd", function(name: string, finish: (() -> ()))
	fresh_clone("case-d-unattached-prd", function(root)
		local branch = "issue/159"
		local wt_dir = root .. ".worktrees/issue-159"
		ref_sha(root, "refs/remotes/origin/prd", function(prd_tip)
			run_git({ "-C", root, "branch", branch, prd_tip }, function(status)
				ok(name .. " fixture branch at PRD tip", status == 0 and prd_tip ~= "")
				issue_worktree.ensure(make_entry(159, nil, "swarm"), root, "main", function(info, err)
					ok(name .. " Swarm refuses unattached PRD branch", info == nil and err == "not_on_dev")
					ok(name .. " refusal left no worktree", not tern.fs.exists(wt_dir))
					ref_sha(root, "refs/heads/" .. branch, function(sha)
						ok(name .. " refusal left local ref at PRD tip", sha ~= "" and sha == prd_tip, "sha=" .. sha .. " prd=" .. prd_tip)
						issue_worktree.ensure(make_entry(159, nil, "default"), root, "main", function(ordinary, ordinary_err)
							ok(name .. " ordinary launch still attaches the PRD branch", ordinary ~= nil and ordinary_err == nil
								and ordinary.created and not ordinary.created_branch and ordinary.branch == branch
								and ordinary.remote_base == "origin/main", "err=" .. tostring(ordinary_err))
							finish()
						end)
					end)
				end)
			end)
		end)
	end)
end)

-- When the preferred name and its suffix collide, an unattached DEV
-- descendant at the fallback name can be attached without rewriting it.
case("d-unattached-dev", function(name: string, finish: (() -> ()))
	fresh_clone("case-d-unattached-dev", function(root)
		local branch = "issue/160"
		local wt_dir = root .. ".worktrees/issue-160"
		run_steps({
			{ "-C", root, "checkout", "-q", "-b", branch, "refs/remotes/origin/dev" },
			commit_args(root, "unattached issue commit"),
			{ "-C", root, "checkout", "-q", "--detach", "refs/remotes/origin/main" },
			{ "-C", root, "branch", "feature", "refs/remotes/origin/prd" },
			{ "-C", root, "branch", "feature-160", "refs/remotes/origin/prd" },
		}, function()
			ref_sha(root, "refs/heads/" .. branch, function(before)
				issue_worktree.ensure(make_entry(160, nil, "swarm"), root, "main", function(info, err)
					ok(name .. " attaches DEV fallback after preferred collisions", info ~= nil and err == nil
						and info.created and not info.created_branch and info.path == wt_dir and info.branch == branch
						and info.remote_base == "origin/dev", "branch=" .. tostring(info and info.branch) .. " err=" .. tostring(err))
					head_sha(wt_dir, function(after)
						ok(name .. " attached HEAD keeps the issue commit", after ~= "" and after == before, "before=" .. before .. " after=" .. after)
						finish()
					end)
				end, "feature")
			end)
		end)
	end)
end)

-- (e) Existing worktree on a PRD head, then on the default head:
-- both rejected directly.
case("e", function(name: string, finish: (() -> ()))
	fresh_clone("case-e", function(root)
		run_git({ "-C", root, "worktree", "add", "-b", "prd", root .. ".worktrees/issue-106", "refs/remotes/origin/prd" }, function()
			local entry106 = make_entry(106, nil, "swarm")
			issue_worktree.ensure(entry106, root, "main", function(info, err)
				local prd_rejected = info == nil and type(err) == "string" and err ~= ""
				run_git({ "-C", root, "worktree", "add", "-b", "main", root .. ".worktrees/issue-109", "refs/remotes/origin/main" }, function()
					local entry109 = make_entry(109, nil, "swarm")
					issue_worktree.ensure(entry109, root, "main", function(info2, err2)
						ok(name .. " prd head rejected", prd_rejected, "info=" .. tostring(info))
						ok(name .. " default head rejected", info2 == nil and type(err2) == "string" and err2 ~= "", "info=" .. tostring(info2))
						finish()
					end)
				end)
			end)
		end)
	end)
end)

-- The configured default can have any name. Even at the DEV tip, it
-- must not be handed to Swarm as a registered issue worktree.
case("e-configured-default", function(name: string, finish: (() -> ()))
	fresh_clone("case-e-configured-default", function(root)
		local branch = "issue/161"
		local wt_dir = root .. ".worktrees/issue-161"
		run_git({ "-C", root, "worktree", "add", "-b", branch, wt_dir, "refs/remotes/origin/dev" }, function(status)
			ok(name .. " fixture registered on configured default", status == 0)
			issue_worktree.ensure(make_entry(161, nil, "swarm"), root, branch, function(info, err)
				ok(name .. " rejects configured default despite DEV ancestry", info == nil and err == "protected_branch")
				head_branch(wt_dir, function(after)
					ok(name .. " refusal leaves registered branch checked out", after == branch, "branch=" .. after)
					finish()
				end)
			end)
		end)
	end)
end)

-- Protected overrides cannot create a local branch, even if the name
-- is currently free.
case("e-protected-preferred", function(name: string, finish: (() -> ()))
	fresh_clone("case-e-protected-preferred", function(root)
		local function check(branch: string, iid: number, done: () -> ())
			local wt_dir = root .. ".worktrees/issue-" .. tostring(iid)
			issue_worktree.ensure(make_entry(iid, nil, "swarm"), root, "trunk", function(info, err)
				ok(name .. " refuses new override " .. branch, info == nil and err == "protected_branch")
				local_branch_exists(root, branch, function(exists)
					ok(name .. " creates neither branch nor worktree for " .. branch, not exists and not tern.fs.exists(wt_dir))
					done()
				end)
			end, branch)
		end
		check("PRD", 162, function()
			check("trunk", 163, finish)
		end)
	end)
end)

-- (f) verify-only: detached at the freshly fetched dev tip, no
-- branch created, no reuse of the pre-existing dirty issue worktree.
case("f", function(name: string, finish: (() -> ()))
	fresh_clone("case-f", function(root)
		run_git({ "-C", root, "worktree", "add", "-b", "issue/107", root .. ".worktrees/issue-107", "refs/remotes/origin/dev" }, function()
			head_sha(root .. ".worktrees/issue-107", function(issue_before)
				local entry = make_entry(107, "a1b2c3d4e5f6", "swarm")
				issue_worktree.ensure_verify_only(entry, root, "dev", function(info, err)
					head_branch(root .. ".worktrees/verify-107-a1b2c3d4e5f6", function(seen_branch)
						head_sha(root .. ".worktrees/verify-107-a1b2c3d4e5f6", function(head)
							head_sha(root .. ".worktrees/issue-107", function(issue_after)
								local_branch_exists(root, "verify-107-a1b2c3d4e5f6", function(verify_branch_exists)
									ref_sha(root, "refs/remotes/origin/dev", function(dev_tip)
										ok(name .. " verify-only ok", info ~= nil and err == nil, "err=" .. tostring(err))
										ok(name .. " verify-only detached", seen_branch == "", "branch=" .. seen_branch)
										ok(name .. " verify-only no branch created", info ~= nil and info.created_branch == false and not verify_branch_exists, "created_branch=" .. tostring(info and info.created_branch))
										ok(name .. " verify-only distinct path", info ~= nil and info.path == root .. ".worktrees/verify-107-a1b2c3d4e5f6", "path=" .. tostring(info and info.path))
										ok(name .. " verify-only flag", info ~= nil and info.verify_only == true, "verify_only=" .. tostring(info and info.verify_only))
										ok(name .. " verify-only HEAD at dev tip", head ~= "" and head == dev_tip, "head=" .. head .. " dev=" .. dev_tip)
										ok(name .. " dirty issue branch untouched", issue_after ~= "" and issue_after == issue_before, "before=" .. issue_before .. " after=" .. issue_after)
										finish()
									end)
								end)
							end)
						end)
					end)
				end)
			end)
		end)
	end)
end)

-- (f2) verify-only refuses when the fresh fetch fails, even with a
-- cached */dev ref: verify-only never falls back to a stale cache.
case("f2", function(name: string, finish: (() -> ()))
	fresh_clone("case-f2", function(root)
		break_fetch(root, function()
			local entry = make_entry(110, "b2c3d4e5f6a7", "swarm")
			issue_worktree.ensure_verify_only(entry, root, "dev", function(info, err)
				ok(name .. " verify-only fetch failure refused", info == nil and type(err) == "string" and err ~= "", "info=" .. tostring(info))
				ok(name .. " no verify worktree dir", not tern.fs.exists(root .. ".worktrees/verify-110-b2c3d4e5f6a7"))
				finish()
			end)
		end)
	end)
end)

-- (f3) Retry-after-prior-verify: a second launch (different launch
-- id) creates a fresh detached worktree at the then-current dev SHA;
-- the first verify worktree stays untouched. Same-launch clean reuse
-- is asserted in (f4).
case("f3", function(name: string, finish: (() -> ()))
	fresh_clone("case-f3", function(root)
		local first = make_entry(111, "c3d4e5f6a7b8", "swarm")
		issue_worktree.ensure_verify_only(first, root, "dev", function(info1, err1)
			if info1 == nil then
				ok(name .. " first verify ok", false, "err=" .. tostring(err1))
				finish()
				return
			end
			local first_path = info1.path
			-- Advance dev upstream, then a different launch must get
			-- a NEW worktree at the new SHA, not the old one.
			run_git({ "-C", SEED, "checkout", "-q", "dev" }, function()
				run_steps({
					commit_args(SEED, "dev-advance-f3"),
					{ "-C", SEED, "push", "-q", BARE, "dev" },
				}, function()
					head_sha(first_path, function(first_head)
						local second = make_entry(111, "d4e5f6a7b8c9", "swarm")
						issue_worktree.ensure_verify_only(second, root, "dev", function(info2, err2)
							head_sha(root .. ".worktrees/verify-111-d4e5f6a7b8c9", function(second_head)
								head_sha(first_path, function(first_head_after)
									ok(name .. " first verify ok", true)
									ok(name .. " second launch distinct path", info2 ~= nil and info2.path == root .. ".worktrees/verify-111-d4e5f6a7b8c9", "path=" .. tostring(info2 and info2.path))
									ok(name .. " second launch created", info2 ~= nil and info2.created == true, "created=" .. tostring(info2 and info2.created))
									ok(name .. " second launch SHA binding", second_head ~= "" and second_head ~= first_head, "first=" .. first_head .. " second=" .. second_head)
									ok(name .. " first verify untouched", first_head_after ~= "" and first_head_after == first_head, "first=" .. first_head .. " after=" .. first_head_after)
									finish()
								end)
							end)
						end)
					end)
				end)
			end)
		end)
	end)
end)

-- (f4) Same-launch clean reuse: repeating ensure_verify_only with the
-- same launch id and an unchanged dev SHA reuses the existing clean
-- detached worktree (created=false); a dirty tree refuses.
case("f4", function(name: string, finish: (() -> ()))
	fresh_clone("case-f4", function(root)
		local first = make_entry(112, "e5f6a7b8c9d0", "swarm")
		issue_worktree.ensure_verify_only(first, root, "dev", function(info1, err1)
			if info1 == nil then
				ok(name .. " first verify ok", false, "err=" .. tostring(err1))
				finish()
				return
			end
			local again = make_entry(112, "e5f6a7b8c9d0", "swarm")
			issue_worktree.ensure_verify_only(again, root, "dev", function(info2, err2)
				ok(name .. " same-launch clean reuse", info2 ~= nil and err2 == nil, "err=" .. tostring(err2))
				ok(name .. " same-launch reuse not created", info2 ~= nil and info2.created == false, "created=" .. tostring(info2 and info2.created))
				ok(name .. " same-launch same path", info2 ~= nil and info2.path == info1.path, "path=" .. tostring(info2 and info2.path))
				-- Dirty the verify worktree, then same launch must refuse.
				write_file(info1.path .. "/dirty.txt", "dirty\n", function()
					local third = make_entry(112, "e5f6a7b8c9d0", "swarm")
					issue_worktree.ensure_verify_only(third, root, "dev", function(info3, err3)
						ok(name .. " dirty same-launch refused", info3 == nil and type(err3) == "string" and err3 ~= "", "info=" .. tostring(info3))
						finish()
					end)
				end)
			end)
		end)
	end)
end)

-- (h) Non-swarm (default) creation branches from the project
-- default_branch, never from dev: a fresh worktree lands on the
-- main tip, even though dev exists and is newer.
case("h", function(name: string, finish: (() -> ()))
	fresh_clone("case-h", function(root)
		local entry = make_entry(201, nil, "default")
		issue_worktree.ensure(entry, root, "main", function(info, err)
			head_sha(root .. ".worktrees/issue-201", function(head)
				ref_sha(root, "refs/remotes/origin/main", function(main_tip)
					ref_sha(root, "refs/remotes/origin/dev", function(dev_tip)
						ok(name .. " default mode uses project default", info ~= nil and err == nil, "err=" .. tostring(err))
						ok(name .. " default remote_base", info ~= nil and info.remote_base == "origin/main", "remote_base=" .. tostring(info and info.remote_base))
						ok(name .. " default base", info ~= nil and info.base == "origin/main", "base=" .. tostring(info and info.base))
						ok(name .. " default HEAD is main tip", head ~= "" and head == main_tip and main_tip ~= dev_tip, "head=" .. head .. " main=" .. main_tip .. " dev=" .. dev_tip)
						finish()
					end)
				end)
			end)
		end)
	end)
end)

-- (i) Non-swarm reuse: a worktree on a PRD-family head (prd) is
-- still reused as-is outside swarm — the prod-family refusal is
-- swarm-only. The project default head itself is refused in both.
case("i", function(name: string, finish: (() -> ()))
	fresh_clone("case-i", function(root)
		run_git({ "-C", root, "worktree", "add", "-b", "prd", root .. ".worktrees/issue-202", "refs/remotes/origin/prd" }, function()
			local entry = make_entry(202, nil, "default")
			issue_worktree.ensure(entry, root, "main", function(info, err)
				ok(name .. " default mode reuses prd head", info ~= nil and err == nil, "err=" .. tostring(err))
				ok(name .. " default reuse not created", info ~= nil and info.created == false, "created=" .. tostring(info and info.created))
				ok(name .. " default reuse same branch", info ~= nil and info.branch == "prd", "branch=" .. tostring(info and info.branch))
				run_git({ "-C", root, "worktree", "add", "-b", "main", root .. ".worktrees/issue-203", "refs/remotes/origin/main" }, function()
					local entry2 = make_entry(203, nil, "default")
					issue_worktree.ensure(entry2, root, "main", function(info2, err2)
						ok(name .. " default head still refused", info2 == nil and type(err2) == "string" and err2 ~= "", "info=" .. tostring(info2))
						finish()
					end)
				end)
			end)
		end)
	end)
end)

-- (j) Missing dev contrast: swarm refuses when dev is unavailable,
-- while default mode still creates from the project default.
case("j", function(name: string, finish: (() -> ()))
	fresh_clone("case-j", function(root)
		delete_remote_refs(root, { "refs/remotes/origin/dev", "refs/remotes/origin/prd" }, function()
			break_fetch(root, function()
				local swarm_entry = make_entry(204, nil, "swarm")
				issue_worktree.ensure(swarm_entry, root, "main", function(info, err)
					local swarm_refused = info == nil and type(err) == "string" and err ~= ""
					local default_entry = make_entry(205, nil, "default")
					issue_worktree.ensure(default_entry, root, "main", function(info2, err2)
						ok(name .. " swarm missing dev refused", swarm_refused, "info=" .. tostring(info))
						ok(name .. " swarm no worktree dir", not tern.fs.exists(root .. ".worktrees/issue-204"))
						ok(name .. " default mode still works", info2 ~= nil and err2 == nil, "err=" .. tostring(err2))
						ok(name .. " default mode remote_base", info2 ~= nil and info2.remote_base == "origin/main", "remote_base=" .. tostring(info2 and info2.remote_base))
						finish()
					end)
				end)
			end)
		end)
	end)
end)

-- (k) Non-swarm cached fallback: with the fetch broken, default
-- mode accepts a cached */main ref (the original cache behaviour),
-- while a missing default ref refuses.
case("k", function(name: string, finish: (() -> ()))
	fresh_clone("case-k", function(root)
		break_fetch(root, function()
			local entry = make_entry(206, nil, "default")
			issue_worktree.ensure(entry, root, "main", function(info, err)
				ok(name .. " default cached main accepted", info ~= nil and err == nil, "err=" .. tostring(err))
				ok(name .. " default cached fetch_failed", info ~= nil and info.fetch_failed == true, "fetch_failed=" .. tostring(info and info.fetch_failed))
				ok(name .. " default cached remote_base", info ~= nil and info.remote_base == "origin/main", "remote_base=" .. tostring(info and info.remote_base))
				finish()
			end)
		end)
	end)
end)

-- (g) All-verify-only path: a verify-only launch with no eligible
-- issues still gets its own detached verify worktree.
case("g", function(name: string, finish: (() -> ()))
	fresh_clone("case-g", function(root)
		local entry = make_entry(108, "f6a7b8c9d0e1", "swarm")
		issue_worktree.ensure_verify_only(entry, root, "dev", function(info, err)
			ok(name .. " all-verify-only ok", info ~= nil and err == nil, "err=" .. tostring(err))
			ok(name .. " all-verify-only detached", info ~= nil and info.branch == "", "branch=" .. tostring(info and info.branch))
			ok(name .. " all-verify-only created", info ~= nil and info.created == true, "created=" .. tostring(info and info.created))
			ok(name .. " all-verify-only distinct path", info ~= nil and info.path == root .. ".worktrees/verify-108-f6a7b8c9d0e1", "path=" .. tostring(info and info.path))
			ok(name .. " all-verify-only remote_base", info ~= nil and info.remote_base == "origin/dev", "remote_base=" .. tostring(info and info.remote_base))
			finish()
		end)
	end)
end)

local function write_report()
	pcall(function()
		tern.fs.mkdir(REPORT, true)
	end)
	pcall(function()
		tern.fs.write(REPORT .. "/report.txt", table.concat(lines, "\n") .. "\n")
	end)
	pcall(function()
		tern.fs.write(REPORT .. "/done.txt", tostring(fails))
	end)
end

local function run_cases(idx: number)
	if idx > #cases then
		write_report()
		return
	end
	local c = cases[idx]
	local finished = false
	c.fn(c.name, function()
		if finished then
			return
		end
		finished = true
		run_cases(idx + 1)
	end)
end

tern.block.define("check", {
	init = function(_cx, _args, _saved)
		build_origin(function()
			run_cases(1)
		end)
		return {}
	end,
	view = function(_state, _cx)
		return { main = { type = "box", children = {} } }
	end,
})
