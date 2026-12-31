
-- Appended *only* in the private test package. Substitute the remote API,
-- generated notes and lookup of our already prepared disposable checkout.
-- Keep real project pin, take, origin, pacing, worker pane, viewer and Node.
do
	local box = assert(tern.getenv("GOAL_BOX"))
	local project = "demo/fluxo"
	-- Record only the shape of the real daemon sender and whether the
	-- window supplied the one-use proof. Never record a proof or binding.
	local request = goal_viewer.request
	goal_viewer.request = function(ev, bind)
		if ev.data.type == "goal_viewer_open" and ev.data.recover then
			assert(ev.data.request > 1 and type(ev.data.local_proof) == "string")
			local proof = tern.fs.read(tostring(tern.plugin.data) .. "/viewer-local-" .. ev.data.id, 64)
			assert(proof == ev.data.local_proof)
			tern.fs.write(box .. "/repair", tostring(ev.data.request))
		end
		if ev.data.type == "goal_viewer_open" and ev.data.request == 1 then
			local path = tostring(tern.plugin.data) .. "/viewer-local-" .. ev.data.id
			tern.fs.write(box .. "/sender", tern.json.encode({
				window = type(ev.window), client = type(ev.client),
				challenge = tern.fs.exists(path), proof = type(ev.data.local_proof) == "string",
			}))
		end
		local reply = request(ev, bind)
		if ev.data.type == "goal_viewer_status" and reply and (reply.detached or reply.reload or ev.data.reload) then
			tern.fs.write(box .. "/reload-status", tern.json.encode({
				detached = reply.detached == true, pending = reply.reload ~= nil, acknowledged = ev.data.reload ~= nil,
			}))
		end
		return reply
	end
	-- Introduce delivery latency *after* preparation consumed the launch,
	-- removed the loading record and computed a genuine successful reply.
	-- No replacement event, result, authorization or registration.
	if tern.fs.exists(box .. "/delay") then
		local reply, event = loading_reply_once, goal_viewer.agent_event
		local launch, origin
		loading_reply_once = function(entry, result)
			if not result.ok then return reply(entry, result) end
			assert(entry.consumed and entry.closed and not entry.replied and entry.reply_ev)
			assert(loading_entries[entry.id] == nil and result.swarm_state_path and result.mode == "work")
			launch, origin = entry.id, entry.origin_pane
			tern.fs.write(box .. "/held", "success")
			local function deliver()
				if not tern.fs.exists(box .. "/release") then
					tern.timer(50, deliver)
					return
				end
				reply(entry, result)
				assert(entry.replied)
				tern.fs.write(box .. "/delivered", "success")
			end
			tern.timer(50, deliver)
		end
		goal_viewer.agent_event = function(ev)
			local accepted = event(ev)
			if ev.data.id == launch and ev.data.pane == origin then
				tern.fs.write(box .. "/result", ev.data.type)
			end
			return accepted
		end
	end
	gitlab.get_project = function(_, _, cb)
		cb({ id = 501, path_with_namespace = project, default_branch = "main" })
	end
	gitlab.get_issue = function(_, _, iid, cb)
		cb({ id = 100 + iid, iid = iid, project_id = 501, state = "opened" })
	end
	local function empty(_, _, _, cb) cb({ complete = true, items = {} }) end
	gitlab.closed_by = empty
	gitlab.related_merge_requests = empty
	gitlab.related_branches = empty
	agent_models.fetch_models = function(_, cb) cb({ { selector = "fixture/local" } }) end
	agent_prep.prepare = function(_, _, _, _, _, cb) cb({ skills = {} }) end
	project_notes.generate = function(_, _, _, cb) cb(nil) end
	board_io.apply_board_transition = function(_, _, _, _, _, cb) cb() end
	issue_worktree.ensure = function(entry, root, _, cb)
		assert(entry.exec_mode == "swarm" and entry.iid == 7)
		cb({ path = root .. ".worktrees/issue-7", main_root = root, branch = "issue/7",
			base = "upstream/dev", remote_base = "upstream/dev", dev_sha = tern.fs.read(box .. "/base", 64) })
	end
	local function start(state, cx, target)
		if not tern.fs.exists(box .. "/managed-resume") then
			launch_agent(state, cx, target, box .. "/repo", false)
			return
		end
		managed_checkout.reserve(box .. "/home", target.host, project, function() return not state.stopped end, function(unit)
			assert(unit)
			local repo = managed_checkout.repo_path(unit)
			tern.process.run({ "/bin/sh", "-ec", [[
				mv "$1/repo" "$2/repo"
				mv "$1/repo.worktrees" "$2/repo.worktrees"
				git -C "$2/repo" worktree repair "$2/repo.worktrees/issue-7"
			]], "fixture", box, unit.root }, { timeout_ms = 4000 }, function(result)
				assert(result.status == 0)
				managed_checkout.register(unit, nil, function(saved)
					assert(saved)
					launch_agent(state, cx, target, repo, "managed", repo, unit)
				end)
			end)
		end)
	end
	tern.block.define("fixture", {
		init = function(cx)
			local count = assert(tonumber(tern.fs.read(box .. "/count", 4)))
			local ids = {}
			for i = 7, 6 + count do table.insert(ids, i) end
			local state = state_mod.new_state(cx.pane, nil, "gitlab.invalid", nil)
			state.agent_pending = true
			running[cx.pane] = { state = state, cx = cx }
			-- A restored GitLab block must never start a second CLI.
			if tern.fs.exists(box .. "/hot-reload") then
				tern.fs.write(box .. "/restored", tern.fs.read(box .. "/hot-reload", 8))
				return state
			end
			if tern.fs.exists(box .. "/recovery") then
				gitlab.list_issues = function(_, _, _, cb) cb({ items = {}, page = 1 }) end
				local function refresh()
					if state.stopped then return end
					if not tern.fs.exists(box .. "/refresh") then tern.timer(150, refresh); return end
					state.view_section = "issues"
					for _, context in { { kind = "global" }, { kind = "project", path = project, project_id = 501 } } do
						state.context = context
						execute_intent(state, cx, state_mod.handle_event(state, { ev = "action", act = "refresh" }))
						execute_intent(state, cx, { cancel_clone = true })
					end
					assert(state.req_seq >= 2 and not state.stopped and not state.issues.loading)
					tern.fs.write(box .. "/refreshed", "ok")
				end
				tern.timer(150, refresh)
			end
			tern.timer(50, function()
				start(state, cx, { mode = "work", kind = "issue", host = state.host, iid = 7,
					project_id = 501, project_path = project, iids = if count > 1 then ids else nil })
			end)
			return state
		end,
		view = function()
			return { main = tern.ui.node("col", {}, { tern.ui.node("text", { spans = { tern.ui.span("Swarm") } }) }) }
		end,
		title = function() return "Swarm" end,
		unmount = function(state) cleanup_pane(state.pane) end,
	})
end
