--!strict
-- Host half entry for tern-glab-tui: block lifecycle, async request isolation, mutations, and timers.

local auth = require("./lib/auth")
local gitlab = require("./lib/gitlab")
local state_mod = require("./lib/state")
local url = require("./lib/url")
local view_detail = require("./lib/view_detail")
local view_list = require("./lib/view_list")
local view_overlays = require("./lib/view_overlays")

local BROWSER_BYPASS_SUFFIX = "#tern-glab-browser"
local SEARCH_DEBOUNCE_MS = 250

type RunningEntry = {
	state: any,
	cx: any,
	refresh_timer: any?,
	search_timer: any?,
}

local running: { [number]: RunningEntry } = {}

local function cancel_timer(t: any?)
	if t ~= nil then
		pcall(function()
			t:cancel()
		end)
	end
end

local function retire(pane_id: number)
	local entry = running[pane_id]
	if entry == nil then
		return
	end
	entry.state.stopped = true
	cancel_timer(entry.refresh_timer)
	cancel_timer(entry.search_timer)
	entry.refresh_timer = nil
	entry.search_timer = nil
	running[pane_id] = nil
end

local function is_pane_alive(pane_id: number): boolean
	local ok, panes = pcall(tern.pane.list)
	if not ok or type(panes) ~= "table" then
		return true
	end
	for _, p in panes do
		if type(p) == "table" and p.pane == pane_id then
			return true
		end
	end
	return false
end

local function is_current(
	state: any,
	expected_host: string?,
	req_slot: string?,
	req_id: number?,
	section_name: string?
): boolean
	if state.stopped then
		return false
	end
	local entry = running[state.pane]
	if entry == nil or entry.state ~= state then
		return false
	end
	if not is_pane_alive(state.pane) then
		retire(state.pane)
		return false
	end
	if expected_host ~= nil and state.host ~= expected_host then
		return false
	end
	if section_name ~= nil then
		if state.detail == nil or state.section_req_ids[section_name] ~= req_id then
			return false
		end
	elseif req_slot ~= nil then
		if state[req_slot] ~= req_id then
			return false
		end
	end
	return true
end

local function load_kv_prefs(): { [string]: any }
	local ok, v = pcall(tern.kv.get, "prefs")
	if ok and type(v) == "table" then
		return v
	end
	return {}
end

local function save_kv_prefs(state: any, save_default_host: boolean)
	local prefs = load_kv_prefs()
	if save_default_host and type(state.host) == "string" and state.host ~= "" then
		prefs.default_host = state.host
	end
	prefs.diff_mode = state.diff_mode
	prefs.diff_wrap = state.diff_wrap
	prefs.show_system_notes = state.show_system_notes_default
	prefs.refresh_secs = state.refresh_secs
	pcall(tern.kv.set, "prefs", prefs)
end

local function load_kv_recents(): { any }
	if auth.pin_project() ~= nil then
		return {}
	end
	local ok, v = pcall(tern.kv.get, "recent_contexts")
	if ok and type(v) == "table" then
		local out = {}
		for i = 1, #v do
			if type(v[i]) == "table" and auth.get_profile(v[i].host) ~= nil then
				table.insert(out, v[i])
			end
		end
		return out
	end
	return {}
end

local function record_kv_recent(host: string?, kind: string, path: string?, project_id: number?)
	if auth.pin_project() ~= nil or type(host) ~= "string" or type(path) ~= "string" or path == "" then
		return
	end
	if kind ~= "project" and kind ~= "group" then
		return
	end
	local list = load_kv_recents()
	local out = { { host = host, kind = kind, path = path, project_id = project_id } }
	for _, item in list do
		if not (item.host == host and item.kind == kind and item.path == path) then
			table.insert(out, item)
			if #out >= 15 then
				break
			end
		end
	end
	pcall(tern.kv.set, "recent_contexts", tern.json.array(out))
end

local function apply_focus(cx: any, target: string | false)
	if target == false then
		cx:frame({ { "focus", tern.json.null } })
	else
		cx:frame({ { "focus", target } })
	end
end

-- Forward declarations for mutual recursion across fetches and refresh timer.
local fetch_list: (state: any, cx: any) -> ()
local fetch_detail: (state: any, cx: any) -> ()
local fetch_section: (state: any, cx: any, section: string) -> ()
local fetch_user: (state: any, cx: any) -> ()
local fetch_version: (state: any, cx: any) -> ()
local arm_refresh_timer: (state: any, cx: any) -> ()

arm_refresh_timer = function(state: any, cx: any)
	local entry = running[state.pane]
	if entry == nil or entry.state ~= state then
		return
	end
	cancel_timer(entry.refresh_timer)
	entry.refresh_timer = nil
	if state.stopped or type(state.refresh_secs) ~= "number" or state.refresh_secs <= 0 then
		return
	end
	local ms = math.max(15000, math.floor(state.refresh_secs * 1000))
	entry.refresh_timer = tern.timer(ms, function()
		if not is_current(state, nil, nil, nil, nil) then
			return
		end
		if state.overlay == nil and state.focused_field == nil and state.mutating == nil then
			if state.page_mode == "detail" and state.detail ~= nil then
				if state.detail.mr.status ~= "loading" then
					fetch_detail(state, cx)
				end
			elseif not state.list_loading and state.host ~= nil then
				fetch_list(state, cx)
			end
		end
		arm_refresh_timer(state, cx)
	end)
end

fetch_version = function(state: any, cx: any)
	local host = state.host
	if host == nil or auth.get_profile(host) == nil then
		return
	end
	local req_id = state_mod.next_req_id(state)
	state.version_req_id = req_id
	gitlab.get_version(host, function(ver, _err)
		if not is_current(state, host, "version_req_id", req_id, nil) then
			return
		end
		if ver ~= nil then
			state.server_version = ver
			cx:render()
		end
	end)
end

fetch_user = function(state: any, cx: any)
	local host = state.host
	if host == nil or auth.get_profile(host) == nil then
		return
	end
	local req_id = state_mod.next_req_id(state)
	state.user_req_id = req_id
	gitlab.get_current_user(host, function(user_data, _err)
		if not is_current(state, host, "user_req_id", req_id, nil) then
			return
		end
		if type(user_data) == "table" and type(user_data.username) == "string" then
			state.user = {
				id = user_data.id,
				username = user_data.username,
				name = tostring(user_data.name or user_data.username),
			}
			state.auth_source = auth.cached_source(host)
			if state.pending_review_requested_fetch then
				state.pending_review_requested_fetch = false
				fetch_list(state, cx)
			else
				cx:render()
			end
		elseif state.pending_review_requested_fetch then
			state.pending_review_requested_fetch = false
			state.list_loading = false
			state.list_error = "Could not load current user for review_requested filter."
			cx:render()
		end
	end)
end

fetch_list = function(state: any, cx: any)
	local host = state.host
	if host == nil then
		state.list_loading = false
		state.list_error = "No configured glab host found. Run: glab auth login --hostname <host>"
		cx:render()
		return
	end
	local profile, perr = auth.get_profile(host)
	if profile == nil then
		state.list_loading = false
		state.list_error = perr
		cx:render()
		return
	end

	-- Never broaden review_requested without reviewer_username: defer until current user resolves.
	if state.scope_filter == "review_requested" and (state.user == nil or state.user.username == nil) then
		state.list_loading = true
		state.list_error = nil
		state.pending_review_requested_fetch = true
		fetch_user(state, cx)
		cx:render()
		return
	end

	local req_id = state_mod.next_req_id(state)
	state.list_req_id = req_id
	state.list_loading = true
	state.list_error = nil
	cx:render()

	gitlab.list_mrs(
		profile.host,
		state.context,
		{
			state = state.state_filter,
			scope = state.scope_filter,
			username = if state.user ~= nil then state.user.username else nil,
			search = state.search_submitted,
			order_by = state.sort.col,
			sort = state.sort.dir,
			page = state.page,
			per_page = 25,
		},
		function(res, err)
			if not is_current(state, profile.host, "list_req_id", req_id, nil) then
				return
			end
			state.list_loading = false
			state.auth_source = auth.cached_source(profile.host)
			if err ~= nil or res == nil then
				state.list_error = err or "Failed to load merge requests."
				cx:render()
				return
			end
			state.list_error = nil
			state.mrs = res.items or {}
			state.page = res.page or state.page
			state.next_page = res.next_page
			state.prev_page = res.prev_page
			state.total = res.total
			state.total_pages = res.total_pages

			-- Keep selected_mr_key valid or default to first item.
			local found = false
			if state.selected_mr_key ~= nil then
				for _, mr in state.mrs do
					if state_mod.mr_key(mr) == state.selected_mr_key then
						found = true
						break
					end
				end
			end
			if not found then
				state.selected_mr_key = if #state.mrs > 0 then state_mod.mr_key(state.mrs[1]) else nil
			end

			if state.context.kind == "project" and #state.mrs > 0 and state.context.project_id == nil then
				state.context.project_id = state.mrs[1].project_id
				record_kv_recent(profile.host, "project", state.context.path, state.context.project_id)
			elseif state.context.kind == "group" then
				record_kv_recent(profile.host, "group", state.context.path, nil)
			end
			cx:render()
		end
	)
end

fetch_section = function(state: any, cx: any, section: string)
	local d = state.detail
	if d == nil then
		return
	end
	local host = d.host
	local profile, perr = auth.get_profile(host)
	if profile == nil then
		if d[section] ~= nil then
			d[section].status = "error"
			d[section].error = perr
		end
		cx:render()
		return
	end

	local project_ref: string | number = d.project_id or d.project_path
	local iid = d.iid
	local req_id = state_mod.next_req_id(state)
	state.section_req_ids[section] = req_id

	local function begin_load(sec: any)
		if sec.data == nil then
			sec.status = "loading"
		end
		sec.refreshing = true
		sec.error = nil
	end

	if section == "mr" then
		begin_load(d.mr)
		gitlab.get_mr(profile.host, project_ref, iid, function(data, err)
			if not is_current(state, profile.host, nil, req_id, "mr") then
				return
			end
			d.mr.refreshing = false
			state.auth_source = auth.cached_source(profile.host)
			if err ~= nil or type(data) ~= "table" then
				if d.mr.data == nil then
					d.mr.status = "error"
					d.mr.error = err or "Failed to load merge request."
				end
				cx:render()
				return
			end
			d.mr.status = "ok"
			d.mr.data = data
			d.mr.error = nil
			if data.project_id ~= nil then
				d.project_id = data.project_id
			end
			local p = url.extract_project_path(data)
			if p ~= nil then
				d.project_path = p
			end
			record_kv_recent(profile.host, "project", d.project_path, d.project_id)
			cx:render()
		end)
	elseif section == "approvals" then
		begin_load(d.approvals)
		gitlab.get_approvals(profile.host, project_ref, iid, function(data, err)
			if not is_current(state, profile.host, nil, req_id, "approvals") then
				return
			end
			d.approvals.refreshing = false
			if err ~= nil then
				if d.approvals.data == nil then
					d.approvals.status = "error"
					d.approvals.error = err
				end
			else
				d.approvals.status = "ok"
				d.approvals.data = data
			end
			cx:render()
		end)
	elseif section == "discussions" then
		begin_load(d.discussions)
		gitlab.get_discussions(profile.host, project_ref, iid, function(data, err)
			if not is_current(state, profile.host, nil, req_id, "discussions") then
				return
			end
			d.discussions.refreshing = false
			if err ~= nil then
				if d.discussions.data == nil then
					d.discussions.status = "error"
					d.discussions.error = err
				end
			else
				d.discussions.status = "ok"
				d.discussions.data = data
			end
			cx:render()
		end)
	elseif section == "diff_version" then
		begin_load(d.diff_version)
		gitlab.get_latest_diff_version(profile.host, project_ref, iid, function(data, err)
			if not is_current(state, profile.host, nil, req_id, "diff_version") then
				return
			end
			d.diff_version.refreshing = false
			if err ~= nil or data == nil then
				if d.diff_version.data == nil then
					d.diff_version.status = "error"
					d.diff_version.error = err or "Failed to load diff."
				end
			else
				d.diff_version.status = "ok"
				d.diff_version.data = data
				if type(d.pending_jump_path) == "string" then
					for _, f in data.files or {} do
						if f.new_path == d.pending_jump_path or f.old_path == d.pending_jump_path then
							d.selected_file_key = state_mod.file_key(f)
							break
						end
					end
					d.pending_jump_path = nil
				end
			end
			cx:render()
		end)
	elseif section == "commits" then
		begin_load(d.commits)
		gitlab.get_commits(profile.host, project_ref, iid, function(data, err)
			if not is_current(state, profile.host, nil, req_id, "commits") then
				return
			end
			d.commits.refreshing = false
			if err ~= nil then
				if d.commits.data == nil then
					d.commits.status = "error"
					d.commits.error = err
				end
			else
				d.commits.status = "ok"
				d.commits.data = data
			end
			cx:render()
		end)
	elseif section == "pipelines" then
		begin_load(d.pipelines)
		gitlab.get_pipelines(profile.host, project_ref, iid, function(data, err)
			if not is_current(state, profile.host, nil, req_id, "pipelines") then
				return
			end
			d.pipelines.refreshing = false
			if err ~= nil or data == nil then
				if d.pipelines.data == nil then
					d.pipelines.status = "error"
					d.pipelines.error = err or "Failed to load pipelines."
				end
				cx:render()
				return
			end
			d.pipelines.status = "ok"
			d.pipelines.data = data
			local items = data.items or {}
			if #items > 0 then
				local chosen = nil
				if d.selected_pipeline_id ~= nil then
					for _, p in items do
						if p.id == d.selected_pipeline_id then
							chosen = p
							break
						end
					end
				end
				if chosen == nil then
					chosen = items[1]
				end
				d.selected_pipeline_id = chosen.id
				d.selected_pipeline_project_id = chosen.project_id or d.project_id or d.project_path
				d.pipeline_select.value = tostring(chosen.id)
				fetch_section(state, cx, "jobs")
			else
				d.selected_pipeline_id = nil
				d.selected_pipeline_project_id = nil
				d.jobs.status = "ok"
				d.jobs.data = { items = {}, has_more = false }
			end
			cx:render()
		end)
	elseif section == "jobs" then
		if d.selected_pipeline_id == nil or d.selected_pipeline_project_id == nil then
			d.jobs.status = "ok"
			d.jobs.data = { items = {}, has_more = false }
			cx:render()
			return
		end
		d.jobs.status = "loading"
		d.jobs.error = nil
		gitlab.get_pipeline_jobs(
			profile.host,
			d.selected_pipeline_project_id,
			d.selected_pipeline_id,
			function(data, err)
				if not is_current(state, profile.host, nil, req_id, "jobs") then
					return
				end
				if err ~= nil then
					d.jobs.status = "error"
					d.jobs.error = err
				else
					d.jobs.status = "ok"
					d.jobs.data = data
				end
				cx:render()
			end
		)
	end
end

fetch_detail = function(state: any, cx: any)
	local d = state.detail
	if d == nil then
		return
	end
	local profile, perr = auth.get_profile(d.host)
	if profile == nil then
		d.mr.status = "error"
		d.mr.error = perr
		cx:render()
		return
	end
	state.detail_req_id = state_mod.next_req_id(state)
	fetch_section(state, cx, "mr")
	fetch_section(state, cx, "approvals")
	fetch_section(state, cx, "discussions")
	if d.tab == "changes" then
		fetch_section(state, cx, "diff_version")
	elseif d.tab == "commits" then
		fetch_section(state, cx, "commits")
	elseif d.tab == "pipelines" then
		fetch_section(state, cx, "pipelines")
	end
	cx:render()
end

local function fetch_job_log(state: any, cx: any, spec: { project_id: number | string, job_id: number })
	local host = state.host
	if host == nil or auth.get_profile(host) == nil then
		return
	end
	local req_id = state_mod.next_req_id(state)
	state.log_req_id = req_id
	gitlab.get_job_trace(host, spec.project_id, spec.job_id, function(res, err)
		if not is_current(state, host, "log_req_id", req_id, nil) then
			return
		end
		local ov = state.overlay
		if ov == nil or ov.kind ~= "job_log" or ov.job_id ~= spec.job_id then
			return
		end
		ov.loading = false
		if err ~= nil or res == nil then
			ov.error = err or "Failed to stream job log."
		else
			ov.error = nil
			ov.text = res.text or ""
			ov.truncated = res.truncated == true
			ov.total_bytes = res.total_bytes or 0
			ov.not_found = res.not_found == true
		end
		cx:render()
	end)
end

local function schedule_switcher_search(state: any, cx: any, query: string)
	local entry = running[state.pane]
	if entry == nil or entry.state ~= state then
		return
	end
	cancel_timer(entry.search_timer)
	entry.search_timer = nil

	local host = state.host
	if host == nil or auth.get_profile(host) == nil or auth.pin_project() ~= nil then
		return
	end

	entry.search_timer = tern.timer(SEARCH_DEBOUNCE_MS, function()
		if not is_current(state, host, nil, nil, nil) then
			return
		end
		local ov = state.overlay
		if ov == nil or ov.kind ~= "switcher" then
			return
		end
		local req_id = state_mod.next_req_id(state)
		state.switcher_req_id = req_id
		ov.searching = true
		ov.error = nil
		cx:render()

		local done_count = 0
		local function mark_done()
			done_count += 1
			if done_count >= 2 then
				if is_current(state, host, "switcher_req_id", req_id, nil) and state.overlay ~= nil and state.overlay.kind == "switcher" then
					state.overlay.searching = false
					cx:render()
				end
			end
		end

		gitlab.search_projects(host, query, function(projects, err)
			if not is_current(state, host, "switcher_req_id", req_id, nil) then
				return
			end
			if state.overlay ~= nil and state.overlay.kind == "switcher" then
				if err ~= nil then
					state.overlay.error = err
				elseif type(projects) == "table" then
					state.overlay.remote_projects = projects
				end
				cx:render()
			end
			mark_done()
		end)

		gitlab.search_groups(host, query, function(groups, _err)
			if not is_current(state, host, "switcher_req_id", req_id, nil) then
				return
			end
			if state.overlay ~= nil and state.overlay.kind == "switcher" then
				if type(groups) == "table" then
					state.overlay.remote_groups = groups
				end
				cx:render()
			end
			mark_done()
		end)
	end)
end

local function execute_mutation(state: any, cx: any, m: { [string]: any })
	if state.mutating ~= nil or state.host == nil then
		return
	end
	local host = state.host
	if auth.get_profile(host) == nil then
		cx:toast("error", "Host not configured", host)
		return
	end

	local expected_detail_req = state.detail_req_id
	local target_key = tostring(m.discussion_id or m.job_id or m.pipeline_id or m.iid or "")
	state.mutating = { kind = m.kind, target_key = target_key }
	cx:render()

	local function finish(ok: boolean, toast_msg: string?, err: string?, on_ok: (() -> ())?, on_err: (() -> ())?)
		if not is_current(state, host, nil, nil, nil) then
			return
		end
		state.mutating = nil
		if ok then
			if on_ok ~= nil then
				on_ok()
			end
			if toast_msg ~= nil then
				cx:toast("success", toast_msg)
			end
			arm_refresh_timer(state, cx)
		else
			if on_err ~= nil then
				on_err()
			end
			cx:toast("error", m.kind .. " failed", err or "Request failed")
		end
		cx:render()
	end

	local function same_detail(): boolean
		return state.page_mode == "detail" and state.detail ~= nil and state.detail_req_id == expected_detail_req
	end

	if m.kind == "comment" then
		gitlab.create_discussion(host, m.project_id, m.iid, m.body, nil, function(_data, err)
			finish(err == nil, "Comment posted", err, function()
				if same_detail() then
					state.detail.drafts["comment"] = nil
				end
				if state.overlay ~= nil and state.overlay.kind == "comment" then
					state.overlay = nil
					state.focused_field = nil
					apply_focus(cx, false)
				end
				if same_detail() then
					fetch_section(state, cx, "discussions")
					fetch_section(state, cx, "mr")
				end
			end, nil)
		end)
	elseif m.kind == "reply" then
		gitlab.reply_discussion(host, m.project_id, m.iid, m.discussion_id, m.body, function(_data, err)
			finish(err == nil, "Reply posted", err, function()
				if same_detail() then
					state.detail.drafts["reply:" .. tostring(m.discussion_id)] = nil
				end
				if state.overlay ~= nil and state.overlay.kind == "reply" then
					state.overlay = nil
					state.focused_field = nil
					apply_focus(cx, false)
				end
				if same_detail() then
					fetch_section(state, cx, "discussions")
				end
			end, nil)
		end)
	elseif m.kind == "inline_comment" then
		gitlab.create_discussion(host, m.project_id, m.iid, m.body, m.position, function(_data, err)
			finish(err == nil, "Inline comment posted", err, function()
				if same_detail() and state.overlay ~= nil and state.overlay.draft_key ~= nil then
					state.detail.drafts[state.overlay.draft_key] = nil
				end
				if state.overlay ~= nil and state.overlay.kind == "inline_comment" then
					state.overlay = nil
					state.focused_field = nil
					apply_focus(cx, false)
				end
				if same_detail() then
					fetch_section(state, cx, "discussions")
					fetch_section(state, cx, "mr")
				end
			end, nil)
		end)
	elseif m.kind == "resolve_discussion" then
		gitlab.resolve_discussion(host, m.project_id, m.iid, m.discussion_id, m.resolved == true, function(_data, err)
			local msg = if m.resolved == true then "Thread resolved" else "Thread reopened"
			finish(err == nil, msg, err, function()
				if same_detail() then
					fetch_section(state, cx, "discussions")
					fetch_section(state, cx, "mr")
				end
			end, nil)
		end)
	elseif m.kind == "approve" then
		gitlab.approve_mr(host, m.project_id, m.iid, m.sha, function(_data, err)
			finish(err == nil, "Approved !" .. tostring(m.iid), err, function()
				if same_detail() then
					fetch_section(state, cx, "approvals")
					fetch_section(state, cx, "mr")
				end
			end, nil)
		end)
	elseif m.kind == "unapprove" then
		gitlab.unapprove_mr(host, m.project_id, m.iid, function(_data, err)
			finish(err == nil, "Approval removed", err, function()
				if same_detail() then
					fetch_section(state, cx, "approvals")
					fetch_section(state, cx, "mr")
				end
			end, nil)
		end)
	elseif m.kind == "toggle_draft" then
		gitlab.update_mr(host, m.project_id, m.iid, { title = m.title }, function(data, err)
			local msg = if m.was_draft then "Marked Ready" else "Marked Draft"
			finish(err == nil, msg, err, function()
				if same_detail() then
					if type(data) == "table" then
						state.detail.mr.status = "ok"
						state.detail.mr.data = data
					else
						fetch_section(state, cx, "mr")
					end
				end
			end, nil)
		end)
	elseif m.kind == "close_mr" or m.kind == "reopen_mr" then
		local ev_name = if m.kind == "close_mr" then "close" else "reopen"
		gitlab.update_mr(host, m.project_id, m.iid, { state_event = ev_name }, function(data, err)
			local msg = if m.kind == "close_mr" then ("Closed !" .. tostring(m.iid)) else ("Reopened !" .. tostring(m.iid))
			finish(err == nil, msg, err, function()
				if state.overlay ~= nil and state.overlay.kind == "confirm" then
					state.overlay = nil
				end
				if same_detail() then
					if type(data) == "table" then
						state.detail.mr.status = "ok"
						state.detail.mr.data = data
					else
						fetch_section(state, cx, "mr")
					end
				end
			end, nil)
		end)
	elseif m.kind == "merge" then
		local payload: { [string]: any } = {
			sha = m.sha,
			squash = m.squash == true,
			should_remove_source_branch = m.should_remove_source_branch == true,
		}
		if m.auto_merge == true and state.server_version ~= nil then
			if state.server_version.supports_auto_merge then
				payload.auto_merge = true
			else
				payload.merge_when_pipeline_succeeds = true
			end
		end
		gitlab.merge_mr(host, m.project_id, m.iid, payload :: any, function(data, err, status)
			local msg = if m.auto_merge == true then ("Auto-merge set on !" .. tostring(m.iid)) else ("Merged !" .. tostring(m.iid))
			finish(err == nil, msg, err, function()
				if state.overlay ~= nil and state.overlay.kind == "merge" then
					state.overlay = nil
				end
				if same_detail() then
					if type(data) == "table" then
						state.detail.mr.status = "ok"
						state.detail.mr.data = data
					else
						fetch_section(state, cx, "mr")
					end
				end
			end, function()
				if status == 409 and state.overlay ~= nil and state.overlay.kind == "merge" then
					state.overlay.conflict_error = err or "MR head commit changed on server."
				end
			end)
		end)
	elseif m.kind == "retry_pipeline" then
		gitlab.retry_pipeline(host, m.project_id, m.pipeline_id, function(_data, err)
			finish(err == nil, "Retried pipeline #" .. tostring(m.pipeline_id), err, function()
				if same_detail() then
					fetch_section(state, cx, "pipelines")
				end
			end, nil)
		end)
	elseif m.kind == "retry_job" then
		gitlab.retry_job(host, m.project_id, m.job_id, function(data, err)
			finish(err == nil, "Retried job #" .. tostring(m.job_id), err, function()
				if same_detail() then
					fetch_section(state, cx, "jobs")
				end
				if state.overlay ~= nil and state.overlay.kind == "job_log" and state.overlay.job_id == m.job_id then
					if type(data) == "table" and data.id ~= nil then
						state.overlay.job_id = data.id
						state.overlay.job_status = tostring(data.status or "pending")
					end
					state.overlay.loading = true
					fetch_job_log(state, cx, { project_id = state.overlay.project_id, job_id = state.overlay.job_id })
				end
			end, nil)
		end)
	elseif m.kind == "cancel_job" then
		gitlab.cancel_job(host, m.project_id, m.job_id, function(_data, err)
			finish(err == nil, "Canceled job #" .. tostring(m.job_id), err, function()
				if same_detail() then
					fetch_section(state, cx, "jobs")
				end
				if state.overlay ~= nil and state.overlay.kind == "job_log" and state.overlay.job_id == m.job_id then
					state.overlay.job_status = "canceled"
				end
			end, nil)
		end)
	else
		state.mutating = nil
	end
end

local function execute_intent(state: any, cx: any, intent: state_mod.Intent)
	if intent.focus_node ~= nil then
		apply_focus(cx, intent.focus_node)
	end
	if intent.copy ~= nil then
		cx:copy(intent.copy.text)
		cx:toast("success", intent.copy.label)
	end
	if intent.open_browser ~= nil then
		cx:open(intent.open_browser .. BROWSER_BYPASS_SUFFIX)
	end
	if intent.toast ~= nil then
		cx:toast(intent.toast.level, intent.toast.text, intent.toast.sub)
	end
	if intent.save_prefs_kv then
		save_kv_prefs(state, intent.switch_host ~= nil and intent.switch_host.save_default)
		arm_refresh_timer(state, cx)
	end
	if intent.switch_host ~= nil then
		local profile, perr = auth.get_profile(intent.switch_host.host)
		if profile == nil then
			cx:toast("error", "Untrusted host", perr)
		else
			state.host = profile.host
			state.user = nil
			state.server_version = nil
			state.auth_source = auth.cached_source(profile.host)
			state.context = { kind = "global", path = nil, project_id = nil }
			state.scope_filter = "created_by_me"
			state.page_mode = "list"
			state.detail = nil
			state.page = 1
			state.mrs = {}
			state.selected_mr_key = nil
			fetch_user(state, cx)
			fetch_version(state, cx)
			fetch_list(state, cx)
		end
	end
	if intent.fetch_list then
		fetch_list(state, cx)
	end
	if intent.fetch_detail then
		fetch_detail(state, cx)
	end
	if intent.fetch_section ~= nil then
		fetch_section(state, cx, intent.fetch_section)
	end
	if intent.fetch_job_log ~= nil then
		fetch_job_log(state, cx, intent.fetch_job_log)
	end
	if intent.switcher_search ~= nil then
		schedule_switcher_search(state, cx, intent.switcher_search)
	end
	if intent.mutate ~= nil then
		execute_mutation(state, cx, intent.mutate)
	end
end

local function parse_launch_args(args: { string }?): { host: string, project_path: string?, iid: number?, tab: string? }?
	if type(args) ~= "table" or #args == 0 then
		return nil
	end
	if #args == 1 and type(args[1]) == "string" then
		local parsed_url = url.parse_mr_url(args[1])
		if parsed_url ~= nil then
			return {
				host = parsed_url.host,
				project_path = parsed_url.project_path,
				iid = parsed_url.iid,
				tab = parsed_url.tab,
			}
		end
		return { host = args[1] }
	end
	local h = if type(args[1]) == "string" then args[1] else nil
	local p = if type(args[2]) == "string" and args[2] ~= "" then args[2] else nil
	local iid = if type(args[3]) == "string" then tonumber(args[3]) else nil
	local tab = if type(args[4]) == "string" and args[4] ~= "" then args[4] else nil
	if h == nil then
		return nil
	end
	return { host = h, project_path = p, iid = iid, tab = tab }
end

tern.block.define("mrs", {
	font = "sans",
	features = { "edit", "undo" },

	init = function(cx, args, saved)
		retire(cx.pane)
		auth.refresh_profiles()

		local kv_prefs = load_kv_prefs()
		local default_h = auth.default_host(kv_prefs.default_host)
		local state = state_mod.new_state(cx.pane, cx.cwd, default_h, kv_prefs)
		state.trusted_hosts = auth.list_trusted_hosts()
		local recents = auth.load_glab_tui_recents()
		state.recent_repos = recents.repos
		state.recent_groups = recents.groups
		state.kv_recents = load_kv_recents()

		running[cx.pane] = {
			state = state,
			cx = cx,
			refresh_timer = nil,
			search_timer = nil,
		}

		local launch = parse_launch_args(args)
		local pin_proj = auth.pin_project()
		local pin_id = auth.pin_project_id()

		-- Precedence: 1) saved (reload/restart) -> 2) args -> 3) pin -> 4) cwd git repo -> 5) global fallback
		if type(saved) == "table" and saved.host ~= nil then
			if type(saved.diff_mode) == "string" then
				state.diff_mode = saved.diff_mode
			end
			if type(saved.diff_wrap) == "boolean" then
				state.diff_wrap = saved.diff_wrap
			end
			if type(saved.show_system_notes) == "boolean" then
				state.show_system_notes_default = saved.show_system_notes
			end
			if type(saved.refresh_secs) == "number" then
				state.refresh_secs = saved.refresh_secs
			end
			if type(saved.state_filter) == "string" then
				state.state_filter = saved.state_filter
			end
			if type(saved.scope_filter) == "string" then
				state.scope_filter = saved.scope_filter
			end
			if type(saved.search_submitted) == "string" then
				state.search_submitted = saved.search_submitted
				state.search = state_mod.new_field(saved.search_submitted)
			end
			if type(saved.sort) == "table" and type(saved.sort.col) == "string" then
				state.sort = { col = saved.sort.col, dir = if saved.sort.dir == "asc" then "asc" else "desc" }
			end
			if type(saved.page) == "number" and saved.page >= 1 then
				state.page = math.floor(saved.page)
			end
			if type(saved.context) == "table" and type(saved.context.kind) == "string" then
				state.context = {
					kind = saved.context.kind,
					path = saved.context.path,
					project_id = saved.context.project_id,
				}
			end

			local profile, perr = auth.get_profile(saved.host)
			if profile == nil then
				state.host = tostring(saved.host)
				state.list_error = perr
				return state
			end
			state.host = profile.host
			state.auth_source = auth.cached_source(profile.host)

			if pin_proj ~= nil then
				state.context = { kind = "project", path = pin_proj, project_id = pin_id }
			end

			fetch_user(state, cx)
			fetch_version(state, cx)

			if type(saved.open_mr) == "table" and saved.open_mr.iid ~= nil and saved.open_mr.project_path ~= nil then
				local mr_host = saved.open_mr.host or profile.host
				local mr_prof, mr_perr = auth.get_profile(mr_host)
				state.page_mode = "detail"
				state.detail = state_mod.new_detail(
					if mr_prof ~= nil then mr_prof.host else tostring(mr_host),
					tostring(saved.open_mr.project_path),
					tonumber(saved.open_mr.iid) or 0,
					saved.open_mr.project_id,
					saved.open_mr.tab
				)
				state.detail.show_system_notes = state.show_system_notes_default
				if mr_prof == nil then
					state.detail.mr.status = "error"
					state.detail.mr.error = mr_perr
				elseif not auth.is_project_allowed(state.detail.project_path, state.detail.project_id) then
					state.detail.mr.status = "error"
					state.detail.mr.error = "Blocked by TERN_GLAB_PIN_PROJECT."
				else
					fetch_detail(state, cx)
				end
			else
				fetch_list(state, cx)
			end
			arm_refresh_timer(state, cx)
			return state
		end

		if launch ~= nil then
			local profile, perr = auth.get_profile(launch.host)
			if profile == nil then
				-- Untrusted host: ZERO network calls, immediate clear configuration guidance.
				state.host = launch.host
				if launch.project_path ~= nil and launch.iid ~= nil then
					state.page_mode = "detail"
					state.detail = state_mod.new_detail(launch.host, launch.project_path, launch.iid, nil, "overview")
					state.detail.mr.status = "error"
					state.detail.mr.error = perr
				else
					state.list_loading = false
					state.list_error = perr
				end
				return state
			end
			state.host = profile.host
			state.auth_source = auth.cached_source(profile.host)
			if launch.project_path ~= nil then
				if not auth.is_project_allowed(launch.project_path, nil) then
					state.list_error = "Blocked by TERN_GLAB_PIN_PROJECT."
					return state
				end
				state.context = { kind = "project", path = launch.project_path, project_id = nil }
				state.scope_filter = "all"
			end
			fetch_user(state, cx)
			fetch_version(state, cx)
			if launch.project_path ~= nil and launch.iid ~= nil then
				state.page_mode = "detail"
				state.detail = state_mod.new_detail(profile.host, launch.project_path, launch.iid, nil, launch.tab or "overview")
				state.detail.show_system_notes = state.show_system_notes_default
				fetch_detail(state, cx)
			else
				fetch_list(state, cx)
			end
			arm_refresh_timer(state, cx)
			return state
		end

		if pin_proj ~= nil then
			state.context = { kind = "project", path = pin_proj, project_id = pin_id }
			state.scope_filter = "all"
			if state.host ~= nil then
				fetch_user(state, cx)
				fetch_version(state, cx)
				fetch_list(state, cx)
			else
				state.list_error = "No configured glab host found. Run: glab auth login --hostname <host>"
			end
			arm_refresh_timer(state, cx)
			return state
		end

		-- Detect git repo from cwd BEFORE issuing first list_mrs.
		state.list_loading = true
		local detect_req = state_mod.next_req_id(state)
		state.list_req_id = detect_req
		auth.detect_cwd_repo(cx.cwd, function(detected)
			if not is_current(state, nil, "list_req_id", detect_req, nil) then
				return
			end
			if detected ~= nil then
				state.host = detected.host
				state.context = { kind = "project", path = detected.project_path, project_id = nil }
				state.scope_filter = "all"
			else
				state.context = { kind = "global", path = nil, project_id = nil }
				state.scope_filter = "created_by_me"
			end
			if state.host ~= nil then
				state.auth_source = auth.cached_source(state.host)
				fetch_user(state, cx)
				fetch_version(state, cx)
				fetch_list(state, cx)
			else
				state.list_loading = false
				state.list_error = "No configured glab host found. Run: glab auth login --hostname <host>"
				cx:render()
			end
			arm_refresh_timer(state, cx)
		end)

		return state
	end,

	view = function(state, cx)
		local v = if state.page_mode == "detail" and state.detail ~= nil
			then view_detail.render(state, cx)
			else view_list.render(state, cx)
		local layer = view_overlays.render(state)
		return {
			main = v.main,
			dock = v.dock,
			layer = layer,
		}
	end,

	title = function(state)
		if state.page_mode == "detail" and state.detail ~= nil then
			local d = state.detail
			if d.mr.status == "error" then
				return "!" .. tostring(d.iid) .. " · Error"
			elseif d.mr.status == "ok" and type(d.mr.data) == "table" then
				local full = "!" .. tostring(d.iid) .. " · " .. tostring(d.mr.data.title or "")
				if #full > 48 then
					return string.sub(full, 1, 47) .. "…"
				end
				return full
			end
			return "!" .. tostring(d.iid) .. " · Loading…"
		end
		if state.context ~= nil and type(state.context.path) == "string" and state.context.path ~= "" then
			return "MRs · " .. state.context.path
		end
		return "MRs · Mine"
	end,

	key = function(state, key, cx)
		local intent = state_mod.handle_key(state, key)
		execute_intent(state, cx, intent)
		if intent.handled == false then
			return false
		end
		return true
	end,

	event = function(state, ev, cx)
		local intent = state_mod.handle_event(state, ev)
		execute_intent(state, cx, intent)
	end,

	save = function(state)
		return state_mod.serialize_saved(state)
	end,
})

tern.on("pane_exited", function(ev: any)
	if type(ev) == "table" and type(ev.pane) == "number" then
		retire(ev.pane)
	end
end)

tern.on("unload", function()
	local ids = {}
	for pane_id in running do
		table.insert(ids, pane_id)
	end
	for _, pane_id in ids do
		retire(pane_id)
	end
end)
