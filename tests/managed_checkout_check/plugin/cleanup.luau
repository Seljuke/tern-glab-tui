--!strict
local managed = require("./lib/managed_checkout")
local disposal = require("./lib/checkout_disposal")
local home = assert(tern.getenv("HOME"))
local phase = assert(tern.getenv("MANAGED_CHECKOUT_PHASE"))
local report = assert(tern.getenv("MANAGED_CHECKOUT_FIXTURE"))
local transfers = assert(tern.getenv("MANAGED_FIXTURE_LOG"))
local url = assert(tern.getenv("MANAGED_FIXTURE_URL"))
local now = assert(tonumber(tern.getenv("MANAGED_CHECKOUT_CLOCK")))
local host, project = "gitlab.mock.local", "alice/demo-repo"
local result = report .. "/" .. phase .. ".result"
local function expect(ok: boolean, why: string): boolean
	if not ok and not tern.fs.exists(result) then tern.fs.write(result, "FAIL managed-checkout cleanup: " .. why) end
	return ok
end
local function finish()
	if not tern.fs.exists(result) then tern.fs.write(result, "OK " .. phase) end
end
local function run(args: { string }, done: () -> ())
	tern.process.run(args, { timeout_ms = 4000 }, function(r)
		if expect(r.status == 0 and not r.timed_out, args[1] .. " " .. args[3] .. ": " .. r.stderr) then done() end
	end)
end
local function mutate(unit: managed.Unit, mode: string, done: () -> (), detail: string?)
	run({ "cleanup-case", unit.root, mode, detail or "" }, done)
end
local function contents(path: string): string return tern.fs.read(path, 65536) end
local function create(count: string, done: (managed.Unit) -> ())
	managed.reserve(home, host, project, function() return true end, function(unit, why)
		if not unit then expect(false, "reserve: " .. tostring(why)); return end
		tern.fs.write(report .. "/root", unit.root)
		run({ "git", "clone", "--no-local", "--no-hardlinks", "--config", "http.followRedirects=false", url, managed.repo_path(unit) }, function()
			disposal.capture_clone(unit, function(snapshot, identity)
				if not snapshot or not identity then expect(false, "untrusted initial fixture"); return end
				managed.register(unit, nil, function(saved, reason)
					if not expect(saved and tern.json.decode(contents(unit.root .. "/.use.json")).creation ~= nil,
						"registration did not persist creation proof: " .. tostring(reason)) then return end
					mutate(unit, "setup", function() done(unit) end, count)
				end, snapshot, identity)
			end)
		end)
	end)
end

local function foreground_take_preempts_guarded_claim(unit: managed.Unit)
	local cleanup = require("./lib/checkout_cleanup")
	local sdk = require("./lib/host_fixture_sdk")
	local seed_take = require("./host_fixture")
	local prepared, replied, kept = 0, false, false
	local late = phase == "late"
	local mode = if late then "late" else "guarded"
	local function complete()
		if not replied or not kept then return end
		if not expect(prepared == 1 and not tern.fs.exists(report .. "/removals")
			and contents(unit.root .. "/repo.worktrees/issue-1/src/sub/file.txt") == "tracked\n",
			"preempted sweep touched checkout") then return end
		managed.lookup(host, project, function(found)
			if not expect(found ~= nil and found.id == unit.id, "preempted sweep left a pruning fence") then return end
			tern.kv.set("checkouts", {})
			finish()
		end)
	end
	mutate(unit, mode, function()
		run({ "/bin/sh", "-ec", 'until [ -e "$1" ]; do sleep 0.02; done', "barrier", report .. "/" .. mode .. "-entered" }, function()
			seed_take("guarded", unit, "issue", 23, function()
				local lease = tern.json.decode(contents(unit.root .. "/.use.json")).leases.guarded
				if expect(lease ~= nil and lease.originPane == 23, "production prep ran without a durable lease") then prepared += 1 end
			end)
			local function reply(value)
				-- The adapter fails the project read *after* real admission
				-- and prep. Refusal before prep is the regression.
				replied = expect(value.error == "worktree_failed" and prepared == 1,
					mode .. " claim refused foreground take: " .. tostring(value.error))
				if not late then tern.fs.write(report .. "/guarded-resume", "continue") end
				complete()
			end
			local immediate = sdk.emit("message", { window = "fixture", client = 5,
				data = { type = "take_agent_launch", id = "guarded", pane = 23 },
				reply = function(_, value) reply(value) end })
			if immediate ~= nil then reply(immediate) end
			-- Return from the synchronous take IPC is the announcement,
			-- not proof of acquisition. Let CLAIM win the filesystem race.
			if late then tern.fs.write(report .. "/late-resume", "continue") end
		end)
		cleanup.sweep_one(now, function(status, why)
			kept = expect(status == "kept", mode .. " claim did not yield: " .. status .. " " .. tostring(why))
			complete()
		end)
	end)
end

local function orphaned_slot_is_not_foreground(unit: managed.Unit)
	local cleanup = require("./lib/checkout_cleanup")
	managed.with_unit_lock(unit, function(release)
		if not release then expect(false, "healthy foreground guard could not acquire"); return end
		managed.lookup(host, project, function(current)
			if not expect(current ~= nil and current.id == unit.id, "healthy writer was classified as interrupted") then return end
			release(function(ok)
				if not expect(ok, "healthy foreground release failed") then return end
				cleanup.sweep_one(now, function(status, why)
					if not expect(status == "interrupted" and tern.fs.exists(report .. "/orphan-slot"),
						"failed pre-record claim was advertised as usable: " .. status .. " " .. tostring(why)) then return end
					local slot = contents(report .. "/orphan-slot")
					managed.lookup(host, project, function(found, reason)
						if not expect(not found and reason == "cleanup_interrupted", "orphaned slot returned ready") then return end
						managed.begin_use(unit, "orphan", 23, function(acquired)
							if not expect(not acquired, "orphaned slot allowed launch") then return end
							cleanup.sweep_one(now, function(again)
								if not expect(again == "interrupted" and tern.fs.exists(slot) and not tern.fs.exists(slot .. "/record")
									and not tern.fs.exists(report .. "/removals")
									and contents(unit.root .. "/repo.worktrees/issue-1/src/sub/file.txt") == "tracked\n",
									"orphaned pre-record slot was resumed or removed") then return end
								tern.kv.set("checkouts", {})
								managed.lookup(host, project, function(nextUnit, err)
									if expect(not nextUnit and err == "cleanup_interrupted", "orphaned slot forgotten without KV") then finish() end
								end)
							end)
						end)
					end)
				end)
			end)
		end)
	end)
end

local function partial_removal_never_resumes_or_relaunches(unit: managed.Unit)
	local cleanup = require("./lib/checkout_cleanup")
	local main = unit.root .. "/repo/src/sub/file.txt"
	local first = unit.root .. "/repo.worktrees/issue-1"
	local second = unit.root .. "/repo.worktrees/issue-2"
	local tracked = "/src/sub/file.txt"
	local snapshot = report .. "/before-interruption"
	if phase ~= "restart" then
		tern.fs.write(snapshot, tern.json.encode({ main = contents(main), first = contents(first .. tracked), second = contents(second .. tracked) }))
	end
	local before = tern.json.decode(contents(snapshot))
	local function untouched(): boolean
		local removed = contents(report .. "/removed-tree")
		local survivor = if removed == first then second else first
		local expected = if removed == first then before.second else before.first
		return expect(contents(report .. "/removals") == "remove\nremove\n" and contents(main) == before.main
			and (phase ~= "restart" or removed == contents(report .. "/interrupted-path"))
			and (removed == first or removed == second) and not tern.fs.exists(removed)
			and tern.fs.exists(survivor .. tracked) and contents(survivor .. tracked) == expected,
			"interruption changed the surviving worktree or main")
	end
	if phase == "restart" then
		managed.lookup(host, project, function(found, why)
			if not expect(not found and why == "cleanup_interrupted", "reload adopted a partially removed checkout: " .. tostring(why))
				or not untouched() then return end
			managed.begin_use(unit, "retake", 32, function(acquired)
				if not expect(not acquired, "stale launch crossed pruning fence") then return end
				cleanup.sweep_one(now, function(status)
					if not expect(status ~= "removed", "reload resumed cleanup") or not untouched() then return end
					-- Another plugin writer can also erase, not merely rewind, a KV slot.
					tern.kv.set("checkouts", {})
					managed.lookup(host, project, function(current, reason)
						if expect(not current and reason == "cleanup_interrupted", "erased KV bypassed durable interrupted state") and untouched() then finish() end
					end)
				end)
			end)
		end)
		return
	end
	local stale = tern.json.encode(tern.kv.get("checkouts"))
	mutate(unit, "interrupted", function()
		cleanup.sweep_one(now, function(status, why)
			if not expect(status == "interrupted", "destructive error not fenced: " .. tostring(why)) or not untouched() then return end
			local record = tern.kv.get("checkouts")[host .. "/" .. project]
			if not expect(record and record.id == unit.id and record.status == "interrupted",
				"interrupted status was not persisted before restart") then return end
			tern.fs.write(report .. "/interrupted-path", contents(report .. "/removed-tree"))
			-- Simulate a stale read/whole-store rewrite before a real VM restart.
			tern.kv.set("checkouts", tern.json.decode(stale))
			tern.fs.write(report .. "/restart-unit", tern.json.encode(unit))
			finish()
		end)
	end)
end

local function age_boundary_includes_nested_and_git_metadata(unit: managed.Unit)
	local cleanup = require("./lib/checkout_cleanup")
	if not expect(now == 1800000000 and not cleanup.old_enough(now, now - 172800)
		and cleanup.old_enough(now, now - 172801) and not cleanup.old_enough(now, now + 1), "48-hour boundary") then return end
	local baseline = contents(transfers)
	local file = unit.root .. "/repo.worktrees/issue-1/src/sub/file.txt"
	local original = contents(file)
	local function kept(mode: string, done: () -> ())
		cleanup.sweep_one(now, function(status, why)
			if expect(status == "kept" and tern.fs.exists(file) and contents(file) == original and not tern.fs.exists(report .. "/removals")
				and contents(transfers) == baseline, mode .. ": unsafe unit not kept offline: " .. status .. " " .. tostring(why)) then done() end
		end)
	end
	local function discover(left: number)
		if left == 0 then
			cleanup.sweep_one(now, function(status, why)
				if not expect(status == "removed", "eligible clone not removed: " .. status .. " " .. tostring(why)) then return end
				if not expect(not tern.fs.exists(unit.root) and contents(report .. "/removals") == "remove\n"
					and contents(transfers) == baseline, "incomplete removal or maintenance contacted origin") then return end
				managed.lookup(host, project, function(found, err)
					if expect(not found and not err, "successful removal did not unregister unit") then
						create("two", partial_removal_never_resumes_or_relaunches)
					end
				end)
			end)
			return
		end
		managed.lookup(host, project, function(found, reason)
			if not found then expect(false, "discovery failed: " .. tostring(reason)); return end
			cleanup.inspect_mtime(found, function(latest, why)
				if not expect(latest == now - 172801, "validation refreshed old unit: " .. tostring(latest) .. " " .. tostring(why)) then return end
				mutate(unit, "unchanged", function() discover(left - 1) end)
			end)
		end)
	end
	local function concurrent_use(done: () -> ())
		local mode = "competing"
		mutate(unit, mode, function()
			run({ "/bin/sh", "-ec", 'until [ -e "$1" ]; do sleep 0.02; done', "barrier", report .. "/entered" }, function()
				managed.begin_use(unit, "incoming", 23, function(acquired, why)
					expect(acquired, "maintenance blocked launch: " .. tostring(why))
					tern.fs.write(report .. "/resume", "continue")
				end)
			end)
			kept(mode, function()
				managed.cancel_use(unit, "incoming", function(cancelled)
					if expect(cancelled, "concurrent lease lost") then mutate(unit, "undo", done, mode) end
				end)
			end)
		end)
	end
	local function budgets(i: number)
		local mode = ({ "entry-limit", "byte-limit", "incomplete", "deadline" })[i]
		if not mode then discover(2); return end
		mutate(unit, mode, function()
			local function sweep()
				kept(mode, function() mutate(unit, "undo", function() budgets(i + 1) end, mode) end)
			end
			if mode == "deadline" then sweep(); return end
			cleanup.inspect_mtime(unit, function(latest)
				if expect(latest == nil, mode .. ": accepted an incomplete inventory") then sweep() end
			end)
		end)
	end
	local modes = { "exact", "future", "root", "index", "owner", "device", "mount", "private", "marker", "alias", "hardlink",
		"guard", "missing-witness", "opaque", "ignored", "history", "substitute", "insert" }
	local function check(i: number)
		local mode = modes[i]
		if not mode then
			managed.begin_use(unit, "pending", 22, function(acquired)
				if not expect(acquired, "cannot seed pending use") then return end
				mutate(unit, "age", function()
					kept("old pending lease", function()
						managed.cancel_use(unit, "pending", function(cancelled)
							if not expect(cancelled, "pending use lost") then return end
							mutate(unit, "age", function()
								concurrent_use(function() budgets(1) end)
							end)
						end)
					end)
				end)
			end)
			return
		end
		mutate(unit, mode, function()
			kept(mode, function() mutate(unit, "undo", function() check(i + 1) end, mode) end)
		end)
	end
	mutate(unit, "recent", function()
		mutate(unit, "unchanged", function()
			cleanup.inspect_mtime(unit, function(latest, why)
				if not expect(latest == now - 60, "missed nested mtime: " .. tostring(why)) then return end
				kept("nested", function()
					mutate(unit, "old-file", function()
						mutate(unit, "unchanged", function()
							local entries = tern.kv.get("checkouts")
							entries.alias = unit
							tern.kv.set("checkouts", entries)
							kept("duplicate identity", function()
								entries.alias = nil
								tern.kv.set("checkouts", entries)
								check(1)
							end)
						end)
					end)
				end)
			end)
		end)
	end)
end

if phase == "admission" or phase == "late" then
	create("one", foreground_take_preempts_guarded_claim)
elseif phase == "orphan" then
	create("one", orphaned_slot_is_not_foreground)
elseif phase == "restart" then
	partial_removal_never_resumes_or_relaunches(tern.json.decode(contents(report .. "/restart-unit")))
elseif phase == "quarantine" then
	create("one", function(unit)
		local cleanup = require("./lib/checkout_cleanup")
		cleanup.sweep_one(now, function(status, why)
			if not expect(status == "interrupted" and tern.fs.exists(report .. "/quarantine"), "late swap not reached: " .. tostring(why)) then return end
			local dest = contents(report .. "/quarantine")
			managed.lookup(host, project, function(found, err)
				if expect(not found and err == "cleanup_interrupted" and not tern.fs.exists(unit.root)
					and contents(dest .. "/repo/src/sub/file.txt") == "foreign\n" and tern.fs.exists(dest .. "/repo/.git/index"),
					"quarantined replacement was touched or adopted") then finish() end
			end)
		end)
	end)
else
	create("one", function(unit)
		-- Reading under the shared exclusion guard must not change a real
		-- directory timestamp. Restoring it would also hide concurrent work.
		managed.with_unit_lock(unit, function(release)
			if not release then expect(false, "maintenance lock unavailable"); return end
			release(function(ok)
				if expect(ok, "guard release failed") then mutate(unit, "unchanged", function() age_boundary_includes_nested_and_git_metadata(unit) end) end
			end)
		end)
	end)
end
