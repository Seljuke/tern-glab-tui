--!strict
local managed = require("./lib/managed_checkout")
local sdk = require("./lib/host_fixture_sdk")
local seed_take = require("./host_fixture")
local window_route = require("./window_fixture")

type Unit = managed.Unit
local report = assert(tern.getenv("MANAGED_CHECKOUT_FIXTURE"))
local phase = assert(tern.getenv("MANAGED_CHECKOUT_PHASE"))
local clock = assert(tonumber(tern.getenv("MANAGED_CHECKOUT_CLOCK")))
local home = assert(tern.getenv("HOME"))
local host = "gitlab.example"
local finished = false

local function finish(reason: string?)
	if finished then return end
	finished = true
	tern.fs.write(report .. "/" .. phase .. ".result", if reason then "FAIL managed-checkout leases: " .. reason else "OK " .. phase)
end

local function expect(condition: boolean, reason: string): boolean
	if not condition then finish(reason) end
	return condition
end

local function run(argv: { string }, done: (string) -> ())
	tern.process.run(argv, { timeout_ms = 2500 }, function(result)
		if expect(result.status == 0, "fixture command failed: " .. argv[1] .. ": " .. result.stderr) then done(result.stdout) end
	end)
end

local function fixture(project: string, done: (Unit) -> ())
	managed.reserve(home, host, "fixture/" .. project, function() return true end, function(unit, reason)
		if not unit then finish("reserve: " .. tostring(reason)); return end
		run({ "git", "init", "-q", managed.repo_path(unit) }, function()
			managed.register(unit, nil, function(saved, why)
				if expect(saved, "register: " .. tostring(why)) then done(unit) end
			end)
		end)
	end)
end

local function lookup(project: string, done: (Unit) -> ())
	managed.lookup(host, "fixture/" .. project, function(unit, reason)
		if not unit then finish("lookup after restart: " .. tostring(reason)); return end
		done(unit)
	end)
end

local function mtime(unit: Unit, done: (number) -> ())
	run({ "/bin/sh", "-c", 'stat -c %Y "$1" 2>/dev/null || stat -f %m "$1"', "mtime", unit.root .. "/.use.json" }, function(out)
		local stamp = tonumber(out)
		if stamp then done(stamp) else finish("could not read owner marker mtime") end
	end)
end

local WINDOW, CLIENT, ORIGIN = "managed-checkout-fixture", 5, 11
local function old_marker(unit: Unit, done: () -> ())
	run({ "env", "TZ=UTC", "touch", "-t", "202311142213.20", unit.root .. "/.use.json" }, function() done() end)
end

local function persisted_lease(unit: Unit, id: string): any?
	return tern.json.decode(tern.fs.read(unit.root .. "/.use.json", 65536)).leases[id]
end
local function message(data: any, reply: ((any) -> ())?)
	local result = sdk.emit("message", {
		data = data, window = WINDOW, client = CLIENT,
		reply = function(_, value)
			if reply then reply(value) end
		end,
	})
	if result ~= nil and reply then reply(result) end
end

local function take(id: string, reply: (any) -> ())
	message({ type = "take_agent_launch", id = id, pane = ORIGIN }, reply)
end

local function until_file(path: string, done: () -> ())
	run({ "/bin/sh", "-c", 'until [ -e "$1" ]; do sleep 0.02; done', "barrier", path }, function() done() end)
end

local function acquisition_barrier(done: () -> ())
	fixture("barrier", function(unit)
		tern.fs.write(report .. "/barrier-root", unit.root)
		local prepared = 0
		local function prep()
			prepared += 1
			expect(tern.fs.exists(report .. "/barrier-continue"), "production preparation crossed the acquisition barrier")
		end
		seed_take("barrier", unit, "issue", ORIGIN, prep)
		seed_take("contender", unit, "issue", ORIGIN, prep)
		take("barrier", function(first)
			if expect(first.error == "worktree_failed" and prepared == 1, "the acquired take did not reach production preparation") then done() end
		end)
		until_file(report .. "/barrier-entered", function()
			if not expect(prepared == 0, "production preparation ran while mkdir was held") then return end
			managed.with_unit_lock(unit, function(release)
				if not expect(release == nil, "maintenance acquired the launch guard") then return end
				take("contender", function(second)
					if not expect(second.error == "managed_checkout_unavailable" and prepared == 0, "production contender was not refused before preparation") then return end
					tern.fs.write(report .. "/barrier-continue", "go")
				end)
			end)
		end)
	end)
end

local function take_through_window(id: string, wrong: number, agent: number, done: () -> ())
	local loading_pane = ORIGIN + 1
	local loading_kind: string? = nil
	local cx: any = {
		settings = { get = function(_, key) return if key == "agent_command" then "fixture-agent" else "split" end },
		sessions = { current = function() return { id = 1 } end },
		session = {
			pane = function(_, pane)
				if pane == ORIGIN then return { kind = "plugin", block = "plugin.tern-glab-tui.gitlab" } end
				if pane == loading_pane and loading_kind then return { kind = "plugin", block = loading_kind } end
				return nil
			end,
		},
		new_block = function(_, kind)
			loading_kind = kind
			return loading_pane
		end,
		toast = function(_, _, title) finish("window did not launch a draft: " .. title) end,
		layout = { close = function() end },
	}
	cx.layout.split = function(_, _, _, launch)
		message({ type = "agent_started", id = id, pane = ORIGIN, agent_pane = wrong })
		sdk.emit("pane_exited", { pane = wrong, status = 0 })
		-- Supply the real host spawn callback with the exact payload
		-- required of the command the actual window route just launched.
		local spec = sdk.emit("spawn", {
			program = "/bin/sh", args = { "-c", launch.command }, cwd = launch.cwd,
			env = { TERN_PANE = tostring(agent), TERN_WINDOW_KEY = WINDOW },
		})
		expect(spec ~= nil and spec.args[2] == "fixture-agent", "window launch did not carry a valid spawn proof")
		return agent
	end
	cx.hosts = {
		current = function() return { id = "local" } end,
		send = function(_, _, data)
			if data.type == "take_agent_launch" then
				return { next = function(_, next_reply) message(data, function(reply) next_reply(reply, nil, cx) end) end }
			end
			message(data)
			if data.type == "agent_started" then done() end
			return nil
		end,
	}
	window_route({ url = "https://gitlab.example/fixture/observations/-/merge_requests/1#tern-glab-agent=" .. id, pane = ORIGIN }, cx)
end

local function pane_lifecycle(done: () -> ())
	fixture("observations", function(unit)
		local id, wrong, agent = "ae11", 21, 22
		seed_take(id, unit, "mr", ORIGIN, function() end)
		sdk.tern.pane = { list = function()
			local cwd = managed.repo_path(unit)
			return { { pane = ORIGIN }, { pane = wrong, cwd = cwd }, { pane = agent, cwd = cwd } }
		end }
		take_through_window(id, wrong, agent, function()
			local wait_bound: (number) -> ()
			wait_bound = function(attempts)
				local lease = persisted_lease(unit, id)
				if lease == nil or lease.agentPane ~= agent then
					if expect(attempts > 0, "wrong exit released or replaced the real pane's lease") then
						tern.timer(20, function() wait_bound(attempts - 1) end)
					end
					return
				end
				managed.with_unit_lock(unit, function(release)
					if not expect(release ~= nil, "could not hold guard for the confirmed exit") or not release then return end
					tern.fs.write(report .. "/exit-root", unit.root)
					sdk.emit("pane_exited", { pane = agent, status = 0 })
					until_file(report .. "/exit-blocked", function()
						release(function(released)
							if not expect(released, "fixture could not release the guard") then return end
							-- The failed mkdir hasn't returned yet: the real
							-- lock now vanishes before its contention probe.
							tern.fs.write(report .. "/exit-continue", "go")
							local retries: (number) -> ()
							retries = function(left)
								sdk.tick(5000)
								if persisted_lease(unit, id) then
									if expect(left > 0, "production lost the verified exit through lock contention") then
										tern.timer(30, function() retries(left - 1) end)
									end
									return
								end
								managed.begin_use(unit, id, ORIGIN, function(acquired)
									if not expect(acquired, "confirmed exit did not allow durable reacquisition") then return end
									managed.cancel_use(unit, id, function(cancelled)
										if expect(cancelled, "reacquired lease could not be retired") then done() end
									end)
								end)
							end
							retries(30)
						end)
					end)
				end)
			end
			wait_bound(50)
		end)
	end)
end

local function publication_failure(done: () -> ())
	fixture("publish-failure", function(unit)
		local id = "publish"
		managed.begin_use(unit, id, ORIGIN, function(acquired)
			if not expect(acquired, "publication fixture did not acquire") then return end
			old_marker(unit, function()
				tern.fs.write(report .. "/refuse-publish", unit.root)
				managed.bind_agent(unit, id, ORIGIN + 1, function(bound)
					if not expect(not bound and persisted_lease(unit, id).agentPane == nil, "failed publication changed the durable lease") then return end
					mtime(unit, function(stamp)
						if expect(stamp == 1700000000, "failed publication refreshed actual use") then done() end
					end)
				end)
			end)
		end)
	end)
end

local function marker_refusal(done: () -> ())
	fixture("mark-refusal", function(unit)
		-- First create the use state and pin its old mtime. A second
		-- pending lease alone must not move it or admit an agent.
		managed.begin_use(unit, "other", ORIGIN, function(acquired)
			if not expect(acquired, "marker fixture did not acquire") then return end
			old_marker(unit, function()
				tern.fs.write(report .. "/refuse-note", unit.root)
				seed_take("noted", unit, "mr", ORIGIN, function() end)
				take("noted", function(reply)
					if not expect(reply.ok == false and reply.error == "managed_checkout_unavailable", "production accepted a take whose use mark failed") then return end
					mtime(unit, function(stamp)
						if expect(stamp == 1700000000, "refused take advanced actual use") then done() end
					end)
				end)
			end)
		end)
	end)
end

local function seed_viewer_worktrees(unit: Unit, done: () -> ())
	run({ "/bin/sh", "-ec", [[
repo=$1
git -C "$repo" -c user.name=Fixture -c user.email=fixture@example.invalid commit -q --allow-empty -m seed
mkdir -m 700 "$repo.worktrees"
git -C "$repo" worktree add -q --detach "$repo.worktrees/issue-1"
git -C "$repo" worktree add -q --detach "$2"
git init -q "$repo.worktrees/unlinked"
]], "viewer-fixture", managed.repo_path(unit), home .. "/outside-viewer" }, function() done() end)
end

local function viewer_leases(active: Unit, pending: Unit, done: () -> ())
	local repo = managed.repo_path(active)
	local linked = repo .. ".worktrees/issue-1"
	local marker = active.root .. "/.owner.json"
	local cases = {
		{ repo, "active", 21, 20, "owned main checkout" },
		{ linked, "active", 21, 20, "linked worktree" },
		{ repo, "active", 20, nil, "wrong agent pane" },
		{ linked, "absent", 21, nil, "wrong launch" },
		{ managed.repo_path(pending), "pending", 21, nil, "unacknowledged lease" },
		{ linked .. "/.git", "active", 21, nil, "not the worktree root" },
		{ repo .. ".worktrees/unlinked", "active", 21, nil, "unrelated Git checkout in the worktree directory" },
		{ home .. "/outside-viewer", "active", 21, nil, "real linked worktree outside the managed layout" },
	}
	local function ownership_changes()
		local entries = tern.kv.get("checkouts") :: any
		local key = active.host .. "/" .. active.project
		managed.viewer_lease(linked, "active", 21, function(unit, origin)
			entries[key].status = "ready"
			tern.kv.set("checkouts", entries)
			if not expect(unit == nil and origin == nil, "viewer accepted a registry change during inspection") then return end
			run({ "mv", marker, marker .. ".hidden" }, function()
				managed.viewer_lease(linked, "active", 21, function(owned, pane)
					run({ "mv", marker .. ".hidden", marker }, function()
						if expect(owned == nil and pane == nil, "viewer accepted a missing owner marker") then done() end
					end)
				end)
			end)
		end)
		entries[key].status = "pruning"
		tern.kv.set("checkouts", entries)
	end
	local function check(i: number)
		local case = cases[i]
		if not case then ownership_changes(); return end
		local cwd, id, agent, want_origin, name = case[1] :: string, case[2] :: string, case[3] :: number, case[4], case[5] :: string
		managed.viewer_lease(cwd, id, agent, function(unit, origin)
			local match = if want_origin then unit ~= nil and unit.root == active.root
				and unit.host == host and unit.project == "fixture/active" else unit == nil
			if expect(match and origin == want_origin, "wrong viewer authorization for " .. name) then check(i + 1) end
		end)
	end
	check(1)
end

local function seed()
	fixture("pending", function(pending)
		fixture("active", function(active)
			if not expect(type(managed.begin_use) == "function", "durable lease acquisition missing") then return end
			managed.begin_use(pending, "pending", 10, function(pending_ok)
				if not expect(pending_ok, "pending lease not persisted") then return end
				managed.begin_use(active, "active", 20, function(active_ok)
					if not expect(active_ok, "second pending lease not persisted") then return end
					managed.bind_agent(active, "active", 21, function(bound)
						if not expect(bound, "active lease not persisted") then return end
						run({ "env", "TZ=UTC", "touch", "-t", "202311142213.20", pending.root .. "/.use.json", active.root .. "/.use.json" }, function()
							tern.fs.write(report .. "/clock", tostring(clock))
							acquisition_barrier(function()
								pane_lifecycle(function()
									publication_failure(function()
										marker_refusal(function()
											seed_viewer_worktrees(active, function() finish(nil) end)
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
end

local function leases_survive_restart_and_unknown_ownership()
	local old_clock = tonumber(tern.fs.read(report .. "/clock"))
	if not expect(old_clock ~= nil and clock - (old_clock :: number) == 72 * 3600, "fixture clock did not advance 72 hours") then return end
	lookup("pending", function(pending)
		lookup("active", function(active)
			viewer_leases(active, pending, function()
				managed.end_use(pending, "pending", "unknown", function(pending_ended)
					if not expect(not pending_ended, "unknown pending owner released") then return end
					managed.end_use(active, "active", "unknown", function(active_ended)
						if not expect(not active_ended, "unknown active owner released") then return end
						managed.end_agent(active, "active", 20, function(wrong_pane)
							if not expect(not wrong_pane, "origin pane released the agent lease") then return end
							mtime(active, function(before)
								if not expect(before == old_clock, "an inconclusive observation refreshed the use marker") then return end
								managed.end_agent(active, "active", 21, function(closed)
									if not expect(closed, "matching exit could not end the durable active lease") then return end
									mtime(active, function(after)
										if not expect(after > before, "confirmed exit did not update last real use") then return end
										mtime(pending, function(pending_stamp)
											if not expect(pending_stamp == old_clock, "pending uncertainty refreshed the use marker") then return end
											managed.bind_agent(pending, "pending", 31, function(bound)
												if not expect(bound, "pending lease was lost across restart/uncertainty") then return end
												managed.end_agent(pending, "pending", 31, function(ended)
													if not expect(ended, "matching exit did not end the second lease") then return end
													managed.begin_use(pending, "pending", 10, function(reacquired)
														if expect(reacquired, "confirmed restart close did not remove the old lease") then finish(nil) end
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
end

if phase == "seed" then seed() else leases_survive_restart_and_unknown_ownership() end
