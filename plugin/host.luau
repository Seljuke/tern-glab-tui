--!strict
-- Host half entry for tern-glab-tui: block lifecycle, async request isolation, mutations, and timers.

local auth = require("./lib/auth")
local gitlab = require("./lib/gitlab")
local state_mod = require("./lib/state")
local url = require("./lib/url")
local view_detail = require("./lib/view_detail")
local view_issues = require("./lib/view_issues")
local view_list = require("./lib/view_list")
local view_overlays = require("./lib/view_overlays")
local view_pipelines = require("./lib/view_pipelines")

local BROWSER_BYPASS_SUFFIX = "#tern-glab-browser"
local SEARCH_DEBOUNCE_MS = 250

type RunningEntry = {
	state: any,
	cx: any,
	refresh_timer: any?,
	search_timer: any?,
	mr_timer: any?,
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
	cancel_timer(entry.mr_timer)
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
	section_name: string?,
	section_group: ("mr" | "pipeline" | "issue")?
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
		if section_group == "pipeline" then
			if state.pipeline_detail == nil or state.pipe_section_req_ids[section_name] ~= req_id then
				return false
			end
		elseif section_group == "issue" then
			if state.issue_detail == nil or state.issue_section_req_ids[section_name] ~= req_id then
				return false
			end
		else
			if state.detail == nil or state.section_req_ids[section_name] ~= req_id then
				return false
			end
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
local fetch_active_list: (state: any, cx: any) -> ()
local fetch_list: (state: any, cx: any) -> ()
local fetch_detail: (state: any, cx: any) -> ()
local fetch_section: (state: any, cx: any, section: string) -> ()
local fetch_repo_pipelines: (state: any, cx: any) -> ()
local fetch_pipe_section: (state: any, cx: any, section: string) -> ()
local fetch_pipeline_detail: (state: any, cx: any) -> ()
local fetch_issues: (state: any, cx: any) -> ()
local fetch_issue_section: (state: any, cx: any, section: string) -> ()
local fetch_issue_detail: (state: any, cx: any) -> ()
local fetch_job_log: (state: any, cx: any, spec: { project_id: number | string, job_id: number }) -> ()
local open_job_link: (state: any, cx: any, host: string, project_path: string, job_id: number) -> ()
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
		if not is_current(state, nil, nil, nil, nil, nil) then
			return
		end
		if state.overlay == nil and state.focused_field == nil and state.mutating == nil then
			if state.page_mode == "mr_detail" and state.detail ~= nil then
				if state.detail.mr.status ~= "loading" then
					fetch_detail(state, cx)
				end
			elseif state.page_mode == "pipeline_detail" and state.pipeline_detail ~= nil then
				if state.pipeline_detail.pipeline.status ~= "loading" then
					fetch_pipeline_detail(state, cx)
				end
			elseif state.page_mode == "issue_detail" and state.issue_detail ~= nil then
				if state.issue_detail.issue.status ~= "loading" then
					fetch_issue_detail(state, cx)
				end
			elseif state.host ~= nil then
				if state.view_section == "pipelines" then
					if not state.repo_pipelines.loading and state.context.kind == "project" then
						fetch_repo_pipelines(state, cx)
					end
				elseif state.view_section == "issues" then
					if not state.issues.loading then
						fetch_issues(state, cx)
					end
				elseif not state.list_loading then
					fetch_list(state, cx)
				end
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
		local entry = running[state.pane]
		cancel_timer(entry.mr_timer)
		entry.mr_timer = nil
		local polls = 0
		local function on_mr(data: any, err: string?)
			if not is_current(state, profile.host, nil, req_id, "mr") then
				return
			end
			d.mr.refreshing = false
			local was_rebasing = d.mr.data ~= nil and d.mr.data.rebase_in_progress == true
			state.auth_source = auth.cached_source(profile.host)
			if err ~= nil or type(data) ~= "table" then
				if d.mr.data == nil then
					d.mr.status = "error"
					d.mr.error = err or "Failed to load merge request."
				elseif was_rebasing then
					cx:toast("error", "Could not check rebase. Refresh to retry.", err)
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
			if polls == 0 then
				record_kv_recent(profile.host, "project", d.project_path, d.project_id)
			end

			-- A successful PUT only queues the rebase. Poll the MR, not the entire detail view.
			if was_rebasing and data.rebase_in_progress == false then
				polls = 0 -- GitLab may still need to recompute mergeability.
				if type(data.merge_error) == "string" and data.merge_error ~= "" then
					cx:toast("error", "Rebase failed", data.merge_error)
				else
					cx:toast("success", "Rebased !" .. tostring(iid))
					for _, name in { "approvals", "discussions", "diff_version", "commits", "pipelines" } do
						if d[name].status ~= "idle" then
							fetch_section(state, cx, name)
						end
					end
				end
			end
			local elig = state_mod.merge_eligibility(data)
			if data.rebase_in_progress == true or elig.checking then
				local max_polls = if data.rebase_in_progress == true then 15 else 3
				if polls < max_polls then
					entry.mr_timer = tern.timer(2000, function()
						if not is_current(state, profile.host, nil, req_id, "mr") then
							return
						end
						polls += 1
						gitlab.get_mr(profile.host, project_ref, iid, on_mr)
					end)
				elseif data.rebase_in_progress == true then
					cx:toast("info", "Rebase still in progress", "Refresh to check again.")
				end
			elseif elig.can_rebase then
				d.can_skip_pipeline = false
				gitlab.can_skip_pipeline(profile.host, project_ref, function(allowed)
					if is_current(state, profile.host, nil, req_id, "mr") then
						d.can_skip_pipeline = allowed
						cx:render()
					end
				end)
			end
			cx:render()
		end
		gitlab.get_mr(profile.host, project_ref, iid, on_mr)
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

fetch_repo_pipelines = function(state: any, cx: any)
	local rp = state.repo_pipelines
	if state.context.kind ~= "project" then
		rp.loading = false
		rp.error = nil
		cx:render()
		return
	end
	local host = state.host
	if host == nil then
		rp.loading = false
		rp.error = "No configured glab host found. Run: glab auth login --hostname <host>"
		cx:render()
		return
	end
	local profile, perr = auth.get_profile(host)
	if profile == nil then
		rp.loading = false
		rp.error = perr
		cx:render()
		return
	end
	local project_ref: (number | string)? = state.context.project_id or state.context.path
	if project_ref == nil or project_ref == "" then
		rp.loading = false
		rp.error = "Project path is required."
		cx:render()
		return
	end

	local req_id = state_mod.next_req_id(state)
	state.pipe_list_req_id = req_id
	rp.loading = true
	rp.error = nil
	cx:render()

	gitlab.list_project_pipelines(
		profile.host,
		project_ref,
		{
			status = rp.status_filter,
			ref = rp.ref_submitted,
			source = rp.source_select.value,
			page = rp.page,
			per_page = 25,
		},
		function(res, err)
			if not is_current(state, profile.host, "pipe_list_req_id", req_id, nil, nil) then
				return
			end
			rp.loading = false
			state.auth_source = auth.cached_source(profile.host)
			if err ~= nil or res == nil then
				rp.error = err or "Failed to load pipelines."
				cx:render()
				return
			end
			rp.error = nil
			rp.items = res.items or {}
			rp.page = res.page or rp.page
			rp.next_page = res.next_page
			rp.prev_page = res.prev_page
			rp.total = res.total
			rp.total_pages = res.total_pages

			local found = false
			if rp.selected_id ~= nil then
				for _, p in rp.items do
					if p.id == rp.selected_id then
						found = true
						break
					end
				end
			end
			if not found then
				rp.selected_id = if #rp.items > 0 then rp.items[1].id else nil
			end
			if state.context.kind == "project" and #rp.items > 0 and state.context.project_id == nil and rp.items[1].project_id ~= nil then
				state.context.project_id = rp.items[1].project_id
				record_kv_recent(profile.host, "project", state.context.path, state.context.project_id)
			end
			cx:render()
		end
	)
end

fetch_pipe_section = function(state: any, cx: any, section: string)
	local pd = state.pipeline_detail
	if pd == nil then
		return
	end
	local profile, perr = auth.get_profile(pd.host)
	if profile == nil then
		if pd[section] ~= nil then
			pd[section].status = "error"
			pd[section].error = perr
		end
		cx:render()
		return
	end
	local project_ref: string | number = pd.project_id or pd.project_path
	local req_id = state_mod.next_req_id(state)
	state.pipe_section_req_ids[section] = req_id

	local function begin_load(sec: any)
		if sec.data == nil then
			sec.status = "loading"
		end
		sec.refreshing = true
		sec.error = nil
	end

	if section == "pipeline" then
		begin_load(pd.pipeline)
		gitlab.get_pipeline(profile.host, project_ref, pd.pipeline_id, function(data, err)
			if not is_current(state, profile.host, nil, req_id, "pipeline", "pipeline") then
				return
			end
			pd.pipeline.refreshing = false
			state.auth_source = auth.cached_source(profile.host)
			if err ~= nil or type(data) ~= "table" then
				if pd.pipeline.data == nil then
					pd.pipeline.status = "error"
					pd.pipeline.error = err or "Failed to load pipeline."
				end
				cx:render()
				return
			end
			pd.pipeline.status = "ok"
			pd.pipeline.data = data
			pd.pipeline.error = nil
			if data.project_id ~= nil then
				pd.project_id = data.project_id
			end
			local p = url.extract_project_path(data)
			if p ~= nil then
				pd.project_path = p
			end
			record_kv_recent(profile.host, "project", pd.project_path, pd.project_id)
			cx:render()
		end)
	elseif section == "jobs" then
		begin_load(pd.jobs)
		gitlab.get_pipeline_jobs(profile.host, project_ref, pd.pipeline_id, function(data, err)
			if not is_current(state, profile.host, nil, req_id, "jobs", "pipeline") then
				return
			end
			pd.jobs.refreshing = false
			if err ~= nil or data == nil then
				if pd.jobs.data == nil then
					pd.jobs.status = "error"
					pd.jobs.error = err or "Failed to load jobs."
				end
			else
				pd.jobs.status = "ok"
				pd.jobs.data = data
				local ordered = state_mod.ordered_jobs(data.items)
				if pd.pending_job_id ~= nil then
					pd.selected_job_id = pd.pending_job_id
					pd.pending_job_id = nil
				end
				local found = false
				if pd.selected_job_id ~= nil then
					for _, j in ordered do
						if j.id == pd.selected_job_id then
							found = true
							break
						end
					end
				end
				if not found then
					pd.selected_job_id = if #ordered > 0 then ordered[1].id else nil
				end
			end
			cx:render()
		end)
	end
end

fetch_pipeline_detail = function(state: any, cx: any)
	local pd = state.pipeline_detail
	if pd == nil then
		return
	end
	local profile, perr = auth.get_profile(pd.host)
	if profile == nil then
		pd.pipeline.status = "error"
		pd.pipeline.error = perr
		cx:render()
		return
	end
	state.pipe_detail_req_id = state_mod.next_req_id(state)
	fetch_pipe_section(state, cx, "pipeline")
	fetch_pipe_section(state, cx, "jobs")
	cx:render()
end

open_job_link = function(state: any, cx: any, host: string, project_path: string, job_id: number)
	local profile, perr = auth.get_profile(host)
	if profile == nil then
		state.view_section = "pipelines"
		state.page_mode = "pipeline_detail"
		state.pipeline_detail = state_mod.new_pipeline_detail(host, project_path, job_id, nil)
		state.pipeline_detail.pipeline.status = "error"
		state.pipeline_detail.pipeline.error = perr
		cx:render()
		return
	end
	if not auth.is_project_allowed(project_path, nil) then
		state.view_section = "pipelines"
		state.repo_pipelines.error = "Blocked by TERN_GLAB_PIN_PROJECT."
		cx:render()
		return
	end
	state.view_section = "pipelines"
	state.repo_pipelines.loading = true
	state.repo_pipelines.error = nil
	local req_id = state_mod.next_req_id(state)
	state.pipe_detail_req_id = req_id
	cx:render()

	gitlab.get_job(profile.host, project_path, job_id, function(job, err)
		if not is_current(state, profile.host, "pipe_detail_req_id", req_id, nil, nil) then
			return
		end
		state.repo_pipelines.loading = false
		if err ~= nil or type(job) ~= "table" then
			state.repo_pipelines.error = err or ("Failed to load job #" .. tostring(job_id) .. ".")
			cx:render()
			return
		end
		local job_proj_id = (type(job.pipeline) == "table" and job.pipeline.project_id) or nil
		local proj_ref: number | string = job_proj_id or project_path
		if type(job.pipeline) == "table" and type(job.pipeline.id) == "number" then
			state.page_mode = "pipeline_detail"
			state.pipeline_detail = state_mod.new_pipeline_detail(profile.host, project_path, job.pipeline.id, job_proj_id)
			state.pipeline_detail.selected_job_id = job.id
			state.pipeline_detail.pending_job_id = job.id
			fetch_pipeline_detail(state, cx)
		end
		local intent = state_mod.open_job_log_overlay(state, job, proj_ref)
		if intent.fetch_job_log ~= nil then
			fetch_job_log(state, cx, intent.fetch_job_log)
		end
		cx:render()
	end)
end

fetch_issues = function(state: any, cx: any)
	local iss = state.issues
	local host = state.host
	if host == nil then
		iss.loading = false
		iss.error = "No configured glab host found. Run: glab auth login --hostname <host>"
		cx:render()
		return
	end
	local profile, perr = auth.get_profile(host)
	if profile == nil then
		iss.loading = false
		iss.error = perr
		cx:render()
		return
	end

	local req_id = state_mod.next_req_id(state)
	state.issue_list_req_id = req_id
	iss.loading = true
	iss.error = nil
	cx:render()

	gitlab.list_issues(
		profile.host,
		state.context,
		{
			state = iss.state_filter,
			scope = iss.scope_filter,
			search = iss.search_submitted,
			order_by = iss.sort.col,
			sort = iss.sort.dir,
			page = iss.page,
			per_page = 25,
		},
		function(res, err)
			if not is_current(state, profile.host, "issue_list_req_id", req_id, nil, nil) then
				return
			end
			iss.loading = false
			state.auth_source = auth.cached_source(profile.host)
			if err ~= nil or res == nil then
				iss.error = err or "Failed to load issues."
				cx:render()
				return
			end
			iss.error = nil
			iss.items = res.items or {}
			iss.page = res.page or iss.page
			iss.next_page = res.next_page
			iss.prev_page = res.prev_page
			iss.total = res.total
			iss.total_pages = res.total_pages

			local found = false
			if iss.selected_key ~= nil then
				for _, it in iss.items do
					if state_mod.issue_key(it) == iss.selected_key then
						found = true
						break
					end
				end
			end
			if not found then
				iss.selected_key = if #iss.items > 0 then state_mod.issue_key(iss.items[1]) else nil
			end
			if state.context.kind == "project" and #iss.items > 0 and state.context.project_id == nil and iss.items[1].project_id ~= nil then
				state.context.project_id = iss.items[1].project_id
				record_kv_recent(profile.host, "project", state.context.path, state.context.project_id)
			elseif state.context.kind == "group" then
				record_kv_recent(profile.host, "group", state.context.path, nil)
			end
			cx:render()
		end
	)
end

fetch_issue_section = function(state: any, cx: any, section: string)
	local idet = state.issue_detail
	if idet == nil then
		return
	end
	local profile, perr = auth.get_profile(idet.host)
	if profile == nil then
		if idet[section] ~= nil then
			idet[section].status = "error"
			idet[section].error = perr
		end
		cx:render()
		return
	end
	local project_ref: string | number = idet.project_id or idet.project_path
	local req_id = state_mod.next_req_id(state)
	state.issue_section_req_ids[section] = req_id

	local function begin_load(sec: any)
		if sec.data == nil then
			sec.status = "loading"
		end
		sec.refreshing = true
		sec.error = nil
	end

	if section == "issue" then
		begin_load(idet.issue)
		gitlab.get_issue(profile.host, project_ref, idet.iid, function(data, err)
			if not is_current(state, profile.host, nil, req_id, "issue", "issue") then
				return
			end
			idet.issue.refreshing = false
			state.auth_source = auth.cached_source(profile.host)
			if err ~= nil or type(data) ~= "table" then
				if idet.issue.data == nil then
					idet.issue.status = "error"
					idet.issue.error = err or "Failed to load issue."
				end
				cx:render()
				return
			end
			idet.issue.status = "ok"
			idet.issue.data = data
			idet.issue.error = nil
			if data.project_id ~= nil then
				idet.project_id = data.project_id
			end
			local p = url.extract_project_path(data)
			if p ~= nil then
				idet.project_path = p
			end
			record_kv_recent(profile.host, "project", idet.project_path, idet.project_id)
			cx:render()
		end)
	elseif section == "discussions" then
		begin_load(idet.discussions)
		gitlab.get_issue_discussions(profile.host, project_ref, idet.iid, function(data, err)
			if not is_current(state, profile.host, nil, req_id, "discussions", "issue") then
				return
			end
			idet.discussions.refreshing = false
			if err ~= nil then
				if idet.discussions.data == nil then
					idet.discussions.status = "error"
					idet.discussions.error = err
				end
			else
				idet.discussions.status = "ok"
				idet.discussions.data = data
			end
			cx:render()
		end)
	end
end

fetch_issue_detail = function(state: any, cx: any)
	local idet = state.issue_detail
	if idet == nil then
		return
	end
	local profile, perr = auth.get_profile(idet.host)
	if profile == nil then
		idet.issue.status = "error"
		idet.issue.error = perr
		cx:render()
		return
	end
	state.issue_detail_req_id = state_mod.next_req_id(state)
	fetch_issue_section(state, cx, "issue")
	fetch_issue_section(state, cx, "discussions")
	cx:render()
end

fetch_active_list = function(state: any, cx: any)
	if state.view_section == "pipelines" then
		fetch_repo_pipelines(state, cx)
	elseif state.view_section == "issues" then
		fetch_issues(state, cx)
	else
		fetch_list(state, cx)
	end
end

fetch_job_log = function(state: any, cx: any, spec: { project_id: number | string, job_id: number })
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
	local expected_pipe_detail_req = state.pipe_detail_req_id
	local expected_issue_detail_req = state.issue_detail_req_id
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
		return state.page_mode == "mr_detail" and state.detail ~= nil and state.detail_req_id == expected_detail_req
	end

	local function apply_mr_update(data: any)
		if not same_detail() then
			return
		end
		local mr = state.detail.mr
		local elig = state_mod.merge_eligibility(data)
		-- PUT responses lack rebase progress; reopening or marking ready can also reveal a new blocker.
		if type(data) ~= "table" or mr.data.rebase_in_progress == true or elig.can_rebase or elig.checking then
			fetch_section(state, cx, "mr")
		else
			mr.status = "ok"
			mr.data = data
		end
	end

	local function same_pipe_detail(): boolean
		return state.page_mode == "pipeline_detail"
			and state.pipeline_detail ~= nil
			and state.pipe_detail_req_id == expected_pipe_detail_req
	end

	local function same_issue_detail(): boolean
		return state.page_mode == "issue_detail"
			and state.issue_detail ~= nil
			and state.issue_detail_req_id == expected_issue_detail_req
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
				apply_mr_update(data)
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
				apply_mr_update(data)
			end, nil)
		end)
	elseif m.kind == "rebase" then
		local d = state.detail
		gitlab.rebase_mr(host, m.project_id, m.iid, m.skip_ci, function(err)
			finish(err == nil, nil, err, function()
				if state.detail == d then
					d.mr.data.rebase_in_progress = true
					fetch_section(state, cx, "mr")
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
				apply_mr_update(data)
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
				if same_pipe_detail() then
					fetch_pipeline_detail(state, cx)
				elseif state.page_mode == "list" and state.view_section == "pipelines" then
					fetch_repo_pipelines(state, cx)
				end
			end, nil)
		end)
	elseif m.kind == "cancel_pipeline" then
		gitlab.cancel_pipeline(host, m.project_id, m.pipeline_id, function(data, err)
			finish(err == nil, "Canceled pipeline #" .. tostring(m.pipeline_id), err, function()
				if state.overlay ~= nil and state.overlay.kind == "confirm" then
					state.overlay = nil
				end
				if same_pipe_detail() then
					if type(data) == "table" then
						state.pipeline_detail.pipeline.status = "ok"
						state.pipeline_detail.pipeline.data = data
					else
						fetch_pipe_section(state, cx, "pipeline")
					end
					fetch_pipe_section(state, cx, "jobs")
				elseif state.page_mode == "list" and state.view_section == "pipelines" then
					fetch_repo_pipelines(state, cx)
				end
			end, nil)
		end)
	elseif m.kind == "create_pipeline" then
		gitlab.create_pipeline(host, m.project_ref, m.ref, m.variables, function(data, err)
			local msg = if type(data) == "table" and data.id ~= nil
				then ("Started pipeline #" .. tostring(data.id))
				else "Started pipeline"
			finish(err == nil, msg, err, function()
				if state.overlay ~= nil and state.overlay.kind == "run_pipeline" then
					state.overlay = nil
					state.focused_field = nil
					apply_focus(cx, false)
				end
				if type(data) == "table" and type(data.id) == "number" then
					local ppath = url.extract_project_path(data) or m.project_path or state.context.path or ""
					state.view_section = "pipelines"
					state.page_mode = "pipeline_detail"
					state.pipeline_detail =
						state_mod.new_pipeline_detail(host, ppath, data.id, data.project_id or state.context.project_id)
					state.pipeline_detail.pipeline.status = "ok"
					state.pipeline_detail.pipeline.data = data
					fetch_pipeline_detail(state, cx)
				else
					fetch_repo_pipelines(state, cx)
				end
			end, nil)
		end)
	elseif m.kind == "play_job" then
		gitlab.play_job(host, m.project_id, m.job_id, function(data, err)
			finish(err == nil, "Triggered job #" .. tostring(m.job_id), err, function()
				if same_detail() then
					fetch_section(state, cx, "jobs")
					fetch_section(state, cx, "pipelines")
				end
				if same_pipe_detail() then
					fetch_pipe_section(state, cx, "jobs")
					fetch_pipe_section(state, cx, "pipeline")
				end
				if state.overlay ~= nil and state.overlay.kind == "job_log" and state.overlay.job_id == m.job_id then
					state.overlay.job_status = if type(data) == "table" and type(data.status) == "string"
						then data.status
						else "pending"
					state.overlay.loading = true
					fetch_job_log(state, cx, { project_id = state.overlay.project_id, job_id = state.overlay.job_id })
				end
			end, nil)
		end)
	elseif m.kind == "retry_job" then
		gitlab.retry_job(host, m.project_id, m.job_id, function(data, err)
			finish(err == nil, "Retried job #" .. tostring(m.job_id), err, function()
				if same_detail() then
					fetch_section(state, cx, "jobs")
				end
				if same_pipe_detail() then
					fetch_pipe_section(state, cx, "jobs")
					fetch_pipe_section(state, cx, "pipeline")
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
				if same_pipe_detail() then
					fetch_pipe_section(state, cx, "jobs")
					fetch_pipe_section(state, cx, "pipeline")
				end
				if state.overlay ~= nil and state.overlay.kind == "job_log" and state.overlay.job_id == m.job_id then
					state.overlay.job_status = "canceled"
				end
			end, nil)
		end)
	elseif m.kind == "create_issue" then
		gitlab.create_issue(host, m.project_ref, m.fields, function(data, err)
			local msg = if type(data) == "table" and data.iid ~= nil
				then ("Created issue #" .. tostring(data.iid))
				else "Created issue"
			finish(err == nil, msg, err, function()
				if state.overlay ~= nil and state.overlay.kind == "create_issue" then
					state.overlay = nil
					state.focused_field = nil
					apply_focus(cx, false)
				end
				if type(data) == "table" and type(data.iid) == "number" then
					local ppath = url.extract_project_path(data) or m.project_path or state.context.path or ""
					state.view_section = "issues"
					state.page_mode = "issue_detail"
					state.issue_detail =
						state_mod.new_issue_detail(host, ppath, data.iid, data.project_id or state.context.project_id)
					state.issue_detail.show_system_notes = state.show_system_notes_default
					state.issue_detail.issue.status = "ok"
					state.issue_detail.issue.data = data
					fetch_issue_detail(state, cx)
				else
					fetch_issues(state, cx)
				end
			end, nil)
		end)
	elseif m.kind == "issue_comment" then
		gitlab.create_issue_discussion(host, m.project_id, m.iid, m.body, function(_data, err)
			finish(err == nil, "Comment posted", err, function()
				if same_issue_detail() then
					state.issue_detail.drafts["comment"] = nil
				end
				if state.overlay ~= nil and state.overlay.kind == "comment" then
					state.overlay = nil
					state.focused_field = nil
					apply_focus(cx, false)
				end
				if same_issue_detail() then
					fetch_issue_section(state, cx, "discussions")
					fetch_issue_section(state, cx, "issue")
				end
			end, nil)
		end)
	elseif m.kind == "issue_reply" then
		gitlab.reply_issue_discussion(host, m.project_id, m.iid, m.discussion_id, m.body, function(_data, err)
			finish(err == nil, "Reply posted", err, function()
				if same_issue_detail() then
					state.issue_detail.drafts["reply:" .. tostring(m.discussion_id)] = nil
				end
				if state.overlay ~= nil and state.overlay.kind == "reply" then
					state.overlay = nil
					state.focused_field = nil
					apply_focus(cx, false)
				end
				if same_issue_detail() then
					fetch_issue_section(state, cx, "discussions")
				end
			end, nil)
		end)
	elseif m.kind == "close_issue" or m.kind == "reopen_issue" then
		local ev_name = if m.kind == "close_issue" then "close" else "reopen"
		gitlab.update_issue(host, m.project_id, m.iid, { state_event = ev_name }, function(data, err)
			local msg = if m.kind == "close_issue"
				then ("Closed #" .. tostring(m.iid))
				else ("Reopened #" .. tostring(m.iid))
			finish(err == nil, msg, err, function()
				if state.overlay ~= nil and state.overlay.kind == "confirm" then
					state.overlay = nil
				end
				if same_issue_detail() then
					if type(data) == "table" then
						state.issue_detail.issue.status = "ok"
						state.issue_detail.issue.data = data
					else
						fetch_issue_section(state, cx, "issue")
					end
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
			state.pipeline_detail = nil
			state.issue_detail = nil
			state.page = 1
			state.mrs = {}
			state.selected_mr_key = nil
			state.repo_pipelines.page = 1
			state.repo_pipelines.items = {}
			state.repo_pipelines.selected_id = nil
			state.issues.page = 1
			state.issues.items = {}
			state.issues.selected_key = nil
			fetch_user(state, cx)
			fetch_version(state, cx)
			fetch_active_list(state, cx)
		end
	end
	if intent.fetch_active_list then
		fetch_active_list(state, cx)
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
	if intent.fetch_pipe_list then
		fetch_repo_pipelines(state, cx)
	end
	if intent.fetch_pipe_detail then
		fetch_pipeline_detail(state, cx)
	end
	if intent.fetch_issue_list then
		fetch_issues(state, cx)
	end
	if intent.fetch_issue_detail then
		fetch_issue_detail(state, cx)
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

local function parse_launch_args(args: { string }?): { host: string, project_path: string?, iid: number?, tab: string?, kind: string }?
	if type(args) ~= "table" or #args == 0 then
		return nil
	end
	if #args == 1 and type(args[1]) == "string" then
		local parsed_url = url.parse_gitlab_url(args[1])
		if parsed_url ~= nil then
			return {
				host = parsed_url.host,
				project_path = parsed_url.project_path,
				iid = parsed_url.iid,
				tab = parsed_url.tab,
				kind = parsed_url.kind,
			}
		end
		return { host = args[1], kind = "mr" }
	end
	local h = if type(args[1]) == "string" then args[1] else nil
	local p = if type(args[2]) == "string" and args[2] ~= "" then args[2] else nil
	local iid = if type(args[3]) == "string" then tonumber(args[3]) else nil
	local tab = if type(args[4]) == "string" and args[4] ~= "" then args[4] else nil
	local kind = if type(args[5]) == "string" and args[5] ~= "" then args[5] else "mr"
	if h == nil then
		return nil
	end
	return { host = h, project_path = p, iid = iid, tab = tab, kind = kind }
end

tern.block.define("gitlab", {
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
			if saved.view_section == "mrs" or saved.view_section == "pipelines" or saved.view_section == "issues" then
				state.view_section = saved.view_section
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
				state.view_section = "mrs"
				state.page_mode = "mr_detail"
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
			elseif
				type(saved.open_pipeline) == "table"
				and saved.open_pipeline.pipeline_id ~= nil
				and saved.open_pipeline.project_path ~= nil
			then
				local p_host = saved.open_pipeline.host or profile.host
				local p_prof, p_perr = auth.get_profile(p_host)
				state.view_section = "pipelines"
				state.page_mode = "pipeline_detail"
				state.pipeline_detail = state_mod.new_pipeline_detail(
					if p_prof ~= nil then p_prof.host else tostring(p_host),
					tostring(saved.open_pipeline.project_path),
					tonumber(saved.open_pipeline.pipeline_id) or 0,
					saved.open_pipeline.project_id
				)
				if p_prof == nil then
					state.pipeline_detail.pipeline.status = "error"
					state.pipeline_detail.pipeline.error = p_perr
				elseif not auth.is_project_allowed(state.pipeline_detail.project_path, state.pipeline_detail.project_id) then
					state.pipeline_detail.pipeline.status = "error"
					state.pipeline_detail.pipeline.error = "Blocked by TERN_GLAB_PIN_PROJECT."
				else
					fetch_pipeline_detail(state, cx)
				end
			elseif
				type(saved.open_issue) == "table"
				and saved.open_issue.iid ~= nil
				and saved.open_issue.project_path ~= nil
			then
				local i_host = saved.open_issue.host or profile.host
				local i_prof, i_perr = auth.get_profile(i_host)
				state.view_section = "issues"
				state.page_mode = "issue_detail"
				state.issue_detail = state_mod.new_issue_detail(
					if i_prof ~= nil then i_prof.host else tostring(i_host),
					tostring(saved.open_issue.project_path),
					tonumber(saved.open_issue.iid) or 0,
					saved.open_issue.project_id
				)
				state.issue_detail.show_system_notes = state.show_system_notes_default
				if i_prof == nil then
					state.issue_detail.issue.status = "error"
					state.issue_detail.issue.error = i_perr
				elseif not auth.is_project_allowed(state.issue_detail.project_path, state.issue_detail.project_id) then
					state.issue_detail.issue.status = "error"
					state.issue_detail.issue.error = "Blocked by TERN_GLAB_PIN_PROJECT."
				else
					fetch_issue_detail(state, cx)
				end
			else
				fetch_active_list(state, cx)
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
					if launch.kind == "issue" then
						state.view_section = "issues"
						state.page_mode = "issue_detail"
						state.issue_detail = state_mod.new_issue_detail(launch.host, launch.project_path, launch.iid, nil)
						state.issue_detail.issue.status = "error"
						state.issue_detail.issue.error = perr
					elseif launch.kind == "pipeline" or launch.kind == "job" then
						state.view_section = "pipelines"
						state.page_mode = "pipeline_detail"
						state.pipeline_detail = state_mod.new_pipeline_detail(launch.host, launch.project_path, launch.iid, nil)
						state.pipeline_detail.pipeline.status = "error"
						state.pipeline_detail.pipeline.error = perr
					else
						state.view_section = "mrs"
						state.page_mode = "mr_detail"
						state.detail = state_mod.new_detail(launch.host, launch.project_path, launch.iid, nil, "overview")
						state.detail.mr.status = "error"
						state.detail.mr.error = perr
					end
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
				if launch.kind == "issue" then
					state.view_section = "issues"
					state.page_mode = "issue_detail"
					state.issue_detail = state_mod.new_issue_detail(profile.host, launch.project_path, launch.iid, nil)
					state.issue_detail.show_system_notes = state.show_system_notes_default
					fetch_issue_detail(state, cx)
				elseif launch.kind == "pipeline" then
					state.view_section = "pipelines"
					state.page_mode = "pipeline_detail"
					state.pipeline_detail = state_mod.new_pipeline_detail(profile.host, launch.project_path, launch.iid, nil)
					fetch_pipeline_detail(state, cx)
				elseif launch.kind == "job" then
					open_job_link(state, cx, profile.host, launch.project_path, launch.iid)
				else
					state.view_section = "mrs"
					state.page_mode = "mr_detail"
					state.detail = state_mod.new_detail(profile.host, launch.project_path, launch.iid, nil, launch.tab or "overview")
					state.detail.show_system_notes = state.show_system_notes_default
					fetch_detail(state, cx)
				end
			else
				fetch_active_list(state, cx)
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
		local v: { main: any, dock: any }
		if state.page_mode == "mr_detail" and state.detail ~= nil then
			v = view_detail.render(state, cx)
		elseif state.page_mode == "pipeline_detail" and state.pipeline_detail ~= nil then
			v = view_pipelines.render_detail(state, cx)
		elseif state.page_mode == "issue_detail" and state.issue_detail ~= nil then
			v = view_issues.render_detail(state, cx)
		elseif state.view_section == "pipelines" then
			v = view_pipelines.render_list(state, cx)
		elseif state.view_section == "issues" then
			v = view_issues.render_list(state, cx)
		else
			v = view_list.render(state, cx)
		end
		local layer = view_overlays.render(state)
		return {
			main = v.main,
			dock = v.dock,
			layer = layer,
		}
	end,

	title = function(state)
		if state.page_mode == "mr_detail" and state.detail ~= nil then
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
		elseif state.page_mode == "pipeline_detail" and state.pipeline_detail ~= nil then
			local pd = state.pipeline_detail
			if pd.pipeline.status == "error" then
				return "#" .. tostring(pd.pipeline_id) .. " · Error"
			elseif pd.pipeline.status == "ok" then
				return "#" .. tostring(pd.pipeline_id) .. " · Pipeline"
			end
			return "#" .. tostring(pd.pipeline_id) .. " · Loading…"
		elseif state.page_mode == "issue_detail" and state.issue_detail ~= nil then
			local idet = state.issue_detail
			if idet.issue.status == "error" then
				return "#" .. tostring(idet.iid) .. " · Error"
			elseif idet.issue.status == "ok" and type(idet.issue.data) == "table" then
				local full = "#" .. tostring(idet.iid) .. " · " .. tostring(idet.issue.data.title or "")
				if #full > 48 then
					return string.sub(full, 1, 47) .. "…"
				end
				return full
			end
			return "#" .. tostring(idet.iid) .. " · Loading…"
		end
		local path = if state.context ~= nil and type(state.context.path) == "string" and state.context.path ~= ""
			then state.context.path
			else nil
		if state.view_section == "pipelines" then
			return if path ~= nil then ("Pipelines · " .. path) else "Pipelines"
		elseif state.view_section == "issues" then
			return if path ~= nil then ("Issues · " .. path) else "Issues · Mine"
		end
		return if path ~= nil then ("MRs · " .. path) else "MRs · Mine"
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
