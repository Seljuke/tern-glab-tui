--!strict
local managed = require("./lib/managed_checkout")
local temporary = require("./lib/temporary_checkout")
local worktree = require("./lib/issue_worktree")
local report = assert(tern.getenv("MANAGED_CHECKOUT_FIXTURE"))
local home = assert(tern.getenv("HOME"))
local url = assert(tern.getenv("MANAGED_FIXTURE_URL"))
local legacy = assert(tern.getenv("MANAGED_FIXTURE_LEGACY"))
local log = assert(tern.getenv("MANAGED_FIXTURE_LOG"))
local host, project = "gitlab.mock.local", "alice/demo-repo"
local function live(): boolean return true end
local function fail(why: string)
	tern.fs.write(report .. "/disposal.result", "FAIL managed-checkout disposal: " .. why)
end
local function run(args: { string }, done: () -> ())
	tern.process.run(args, { timeout_ms = 4000 }, function(result)
		if result.status ~= 0 or result.timed_out then
			fail("fixture command: " .. args[1] .. " " .. args[2] .. ": " .. result.stderr)
		else done() end
	end)
end
local function contents(path: string): string
	return tern.fs.read(path, 65536)
end
local function transfers(): string return contents(log) end
local function persisted(unit: managed.Unit): any
	return tern.json.decode(contents(unit.root .. "/.use.json"))
end
local function clone(done: (managed.Unit) -> (), borrow: boolean?)
	managed.reserve(home, host, project, live, function(unit, why)
		if not unit then fail("reserve: " .. tostring(why)); return end
		local args = { "/usr/bin/env", "-u", "GIT_INDEX_FILE", "-u", "GIT_EXEC_PATH", "git", "clone", "--no-local", "--no-hardlinks",
			"--config", "http.followRedirects=false" }
		if borrow then
			table.insert(args, "--reference-if-able")
			table.insert(args, legacy)
			table.insert(args, "--dissociate")
		end
		table.insert(args, url)
		table.insert(args, managed.repo_path(unit))
		run(args, function()
			if tern.fs.exists(managed.repo_path(unit) .. "/.git/objects/info/alternates") then fail("clone still depends on legacy"); return end
			done(unit)
		end)
	end)
end

-- A lease can first be written years after a unit entered the registry.
-- A later, genuine successful fetch cannot retroactively cover that gap.
local function stale_unit(unit: managed.Unit, done: () -> ())
	managed.register(unit, nil, function(saved)
		if not saved then fail("old checkout registration"); return end
		managed.begin_use(unit, "old", 11, function(ok)
			if not ok then fail("could not exercise old lease"); return end
			worktree.ensure({ host = host, project_path = project, iid = 40, exec_mode = "swarm", cancelled = false, closed = false,
				observe_fetch = managed.observe_fetch(unit, live) }, managed.repo_path(unit), "main", function(info, why)
				if not info or info.fetch_failed then fail("old checkout fetch: " .. tostring(why)); return end
				if persisted(unit).published then fail("post-upgrade fetch promoted an old checkout"); return end
				tern.kv.set("checkouts", {})
				done()
			end)
		end)
	end)
end

local function trusted_origin_only_and_local_history_preserved(unit: managed.Unit)
	local disposal = require("./lib/checkout_disposal")
	local repo = managed.repo_path(unit)
	local baseline = transfers()
	local function mutate(mode: string, undo: boolean, done: () -> ())
		run({ "disposal-case", mode, repo, if undo then "undo" else "apply" }, done)
	end
	local function inspect(label: string, allow: boolean, done: () -> ())
		local published = persisted(unit).published
		if label == "history" or label == "missing-blob" then
			table.insert(published.tips, string.sub(contents(report .. "/historical"), 1, -2))
		end
		disposal.inspect(unit, published, function(proof, why)
			if transfers() ~= baseline then fail(label .. ": inspection contacted origin"); return end
			if allow then
				if not proof or not proof.gitIdentity or not table.find(proof.worktrees, repo .. ".worktrees/issue-5")
					or not table.find(proof.worktrees, repo .. ".worktrees/verify-6-abcdef") then
					fail(label .. ": missing complete worktree proof: " .. tostring(why)); return
				end
			elseif proof then fail(label .. ": unsafe checkout authorized"); return end
			done()
		end)
	end
	-- The first transfer must advance stale DEV even without porcelain.
	local attempts = { "old-git", "mismatch", "rebind", "wrong-branch", "swap-both", "success", "changed" }
	local function fetch(i: number)
		local mode = attempts[i]
		local before = transfers()
		tern.fs.write(report .. "/inject", mode)
		if mode == "changed" then
			-- The first real network-equivalent transfer is in upload-pack,
			-- not merely queued or waiting for its process exit callback.
			run({ "/bin/sh", "-ec", 'until [ -e "$1" ]; do sleep 0.02; done', "transfer", log .. ".paused" }, function()
				managed.begin_use(unit, "concurrent", 33, function(acquired, reason)
					if not acquired then fail("attested fetch blocked another launch: " .. tostring(reason)) end
					tern.fs.write(log .. ".resume", "continue")
				end)
			end)
		end
		worktree.ensure({ host = host, project_path = project, iid = 100 + i, exec_mode = "swarm", cancelled = false, closed = false,
			observe_fetch = managed.observe_fetch(unit, live) }, repo, "main", function(info, why)
			if not info or info.fetch_failed then fail(mode .. ": fetch failed: " .. tostring(why)); return end
			if transfers() ~= before .. "upload-pack\n" then fail(mode .. ": expected exactly the existing DEV fetch"); return end
			local credit = mode == "success" or mode == "changed"
			if not credit and not tern.fs.exists(report .. "/" .. mode .. "-hit") then fail(mode .. ": injection not reached"); return end
			local state = persisted(unit)
			local tips = state.published.tips
			local tip = string.sub(contents(report .. "/new"), 1, -2)
			if mode == "old-git" and info.dev_sha ~= tip then fail("ordinary fetch did not use fresh DEV on older Git"); return end
			if (table.find(tips, tip) ~= nil) ~= credit then fail(mode .. ": wrong FETCH_HEAD attribution"); return end
			if table.find(tips, string.sub(contents(report .. "/local"), 1, -2)) or not state.leases.active then
				fail(mode .. ": absorbed edited tracking ref or lost lease"); return
			end
			if mode == "rebind" then mutate("rebound", true, function() fetch(i + 1) end)
			elseif mode == "swap-both" then mutate(mode, true, function() fetch(i + 1) end)
			elseif mode == "success" and tern.fs.exists(report .. "/substituted") then fail("inherited HTTPS helper minted publication")
			elseif mode == "success" then mutate("advance", false, function() fetch(i + 1) end)
			elseif mode == "changed" and not state.leases.concurrent then fail("publication lost the concurrent lease")
			elseif mode == "changed" then tern.fs.write(report .. "/disposal.result", "OK disposal")
			else fetch(i + 1) end
		end)
	end
	local cases = { "other-remote", "tracking-edit", "local-branch", "tag", "worktree-head", "main-reflog", "linked-reflog",
		"old-reflog", "malformed", "sentinel", "unreadable", "history", "pseudo", "fetch-head", "pending", "locked", "orphan", "index-missing",
		"skip-worktree", "assume-unchanged", "ignored", "untracked", "staged", "rewrite", "substitution", "rebound", "timeout", "truncated" }
	local function check(i: number)
		local mode = cases[i]
		if not mode then
			inspect("restored", true, function()
				mutate("stash", false, function()
					inspect("stash", false, function()
						managed.begin_use(unit, "active", 22, function(ok)
							if not ok then fail("cannot acquire for fetch"); return end
							mutate("advance", false, function() fetch(1) end)
						end)
					end)
				end)
			end)
			return
		end
		mutate(mode, false, function()
			if mode == "history" then
				inspect(mode, true, function()
					mutate("missing-blob", false, function()
						inspect("missing-blob", false, function()
							mutate("missing-blob", true, function()
								mutate(mode, true, function() check(i + 1) end)
							end)
						end)
					end)
				end)
				return
			end
			inspect(mode, false, function()
				if (mode == "timeout" or mode == "truncated") and not tern.fs.exists(report .. "/" .. mode .. "-hit") then
					fail(mode .. ": injection not reached"); return
				end
				mutate(mode, true, function() check(i + 1) end)
			end)
		end)
	end
	local function register(snapshot, identity)
		managed.register(unit, nil, function(saved, why)
			if not saved or not persisted(unit).published then fail("missing clone evidence: " .. tostring(why)); return end
			mutate("setup", false, function()
				disposal.inspect(unit, nil, function(proof)
					if proof then fail("current refs substituted for missing proof"); return end
					inspect("clean origin and worktrees", true, function() check(1) end)
				end)
			end)
		end, snapshot, identity)
	end
	disposal.capture_clone(unit, function(snapshot, identity)
		if not snapshot or snapshot.origin ~= url or not snapshot.tags["refs/tags/release"] then fail("missing trusted clone snapshot"); return end
		-- A local tracking edit makes the exclusive legacy commit appear
		-- published to the old checkout, but not to the real replacement.
		local original = contents(legacy .. "/.git/ORIG_HEAD")
		run({ "/usr/bin/env", "-u", "GIT_INDEX_FILE", "git", "-C", legacy, "update-ref", "refs/remotes/origin/dev", string.sub(original, 1, -2) }, function()
			tern.kv.set("checkouts", { [host .. "/" .. project] = legacy })
			managed.register(unit, legacy, function(switched, why)
				if switched or why ~= "legacy_changed" or managed.legacy_path(host, project) ~= legacy
					or contents(legacy .. "/.git/ORIG_HEAD") ~= original then fail("legacy replaced despite forged publication"); return end
				tern.kv.set("checkouts", {})
				register(snapshot, identity)
			end, snapshot, identity)
		end)
	end)
end

local original = contents(legacy .. "/.git/ORIG_HEAD")
temporary.disposable(legacy, url, live, function(disposable)
	if disposable then fail("legacy ORIG_HEAD with an exclusive commit was considered disposable"); return end
	if contents(legacy .. "/.git/ORIG_HEAD") ~= original then fail("legacy review modified ORIG_HEAD"); return end
	clone(function(old) stale_unit(old, function() clone(trusted_origin_only_and_local_history_preserved, true) end) end)
end)
