--!strict
-- Pure state model, canonical node IDs, input/editor editing, and keyboard/event dispatch.

local diff = require("./diff")
local url = require("./url")
local utf16 = require("./utf16")

local M = {}

local MAX_UNDO = 50

M.IDS = {
	-- List view
	LIST_SEARCH = "main.toolbar.list_search",
	STATE_TABS = "main.toolbar.state_tabs",
	SCOPE_TABS = "main.toolbar.scope_tabs",
	MR_TABLE = "main.mr_table",
	MR_PAGER = "main.mr_pager",

	-- Detail view
	DETAIL_CRUMB = "main.nav.crumb",
	DETAIL_TABS = "main.detail_tabs",
	SYS_SWITCH = "main.tab_overview.disc_bar.sys_switch",
	UNRESOLVED_SWITCH = "main.tab_overview.disc_bar.unresolved_switch",
	DIFF_MODE_TABS = "main.tab_changes.toolbar.diff_mode",
	DIFF_WRAP_SW = "main.tab_changes.toolbar.diff_wrap",
	ALL_FILES_SW = "main.tab_changes.toolbar.all_files",
	CHANGES_SPLIT = "main.tab_changes.changes_split",
	DIFF_FILES_SPLIT = "main.tab_changes.changes_split.diff_files",
	DIFF_FILES_STACK = "main.tab_changes.diff_files",
	COMMITS_TABLE = "main.tab_commits.commits_table",
	PIPELINE_SELECT = "main.tab_pipelines.pipe_bar.pipeline_select",
	JOBS_TABLE = "main.tab_pipelines.jobs_table",

	-- Overlays
	COMMENT_BODY = "layer.comment.body",
	REPLY_BODY = "layer.reply.body",
	INLINE_LINE_SELECT = "layer.inline_comment.line_select",
	INLINE_BODY = "layer.inline_comment.body",
	MERGE_SQUASH_SW = "layer.merge.squash_sw",
	MERGE_DELETE_SW = "layer.merge.delete_sw",
	MERGE_AUTOMERGE_SW = "layer.merge.automerge_sw",
	SWITCHER_INPUT = "layer.switcher.input",
	SWITCHER_ITEMS = "layer.switcher.items",
	SETTINGS_HOST_SELECT = "layer.settings.host_select",
	SETTINGS_DIFF_MODE_SELECT = "layer.settings.diff_mode_select",
	SETTINGS_DIFF_WRAP_SW = "layer.settings.diff_wrap_sw",
	SETTINGS_SYS_NOTES_SW = "layer.settings.sys_notes_sw",
	SETTINGS_REFRESH_SELECT = "layer.settings.refresh_select",
}

export type TextField = {
	text: string,
	cursor: number,
	anchor: number?,
	undo: { { text: string, cursor: number } },
}

export type SelectState = {
	value: string?,
	open: boolean,
	active: string?,
	search: boolean,
	query: string,
	cursor: number,
}

export type Section<T> = {
	status: "idle" | "loading" | "ok" | "error",
	data: T?,
	error: string?,
	has_more: boolean?,
}

export type ContextSpec = {
	kind: "global" | "group" | "project",
	path: string?,
	project_id: number?,
}

export type Intent = {
	handled: boolean?,
	focus_node: (string | false)?,
	fetch_list: boolean?,
	fetch_detail: boolean?,
	fetch_section: string?,
	fetch_job_log: {
		project_id: number | string,
		job_id: number,
		job_name: string,
		job_status: string,
	}?,
	switcher_search: string?,
	switch_host: { host: string, save_default: boolean }?,
	save_prefs_kv: boolean?,
	mutate: { [string]: any }?,
	copy: { text: string, label: string }?,
	open_browser: string?,
	toast: { level: "success" | "info" | "error", text: string, sub: string? }?,
}

local function trim(s: string?): string
	if type(s) ~= "string" then
		return ""
	end
	return string.match(s, "^%s*(.-)%s*$") or ""
end

function M.new_field(initial_text: string?): TextField
	local t = initial_text or ""
	return {
		text = t,
		cursor = utf16.len(t),
		anchor = nil,
		undo = {},
	}
end

function M.new_select(value: string?, searchable: boolean?): SelectState
	return {
		value = value,
		open = false,
		active = value,
		search = searchable == true,
		query = "",
		cursor = 0,
	}
end

function M.new_section(): Section<any>
	return {
		status = "idle",
		data = nil,
		error = nil,
		has_more = false,
	}
end

function M.mr_key(mr: any): string
	return tostring(mr.project_id or 0) .. ":" .. tostring(mr.iid or 0)
end

function M.file_key(file: any): string
	return tostring(file.old_path or "") .. "->" .. tostring(file.new_path or "")
end

function M.next_req_id(state: any): number
	state.req_seq += 1
	return state.req_seq
end

function M.new_detail(host: string, project_path: string, iid: number, project_id: number?, tab: string?): any
	local valid_tab = if tab == "changes" or tab == "commits" or tab == "pipelines" then tab else "overview"
	return {
		host = host,
		project_id = project_id,
		project_path = project_path,
		iid = iid,
		tab = valid_tab,
		mr = M.new_section(),
		approvals = M.new_section(),
		discussions = M.new_section(),
		diff_version = M.new_section(),
		commits = M.new_section(),
		pipelines = M.new_section(),
		jobs = M.new_section(),
		selected_file_key = nil,
		selected_commit_id = nil,
		selected_pipeline_id = nil,
		selected_pipeline_project_id = nil,
		selected_job_id = nil,
		pipeline_select = M.new_select(nil, false),
		changes_all_files = false,
		changes_split_sizes = { 0.28, 0.72 },
		show_system_notes = false,
		unresolved_only = false,
		drafts = {},
	}
end

function M.new_state(pane: number, cwd: string?, host: string?, prefs: { [string]: any }?): any
	local p = prefs or {}
	local diff_mode = p.diff_mode
	if diff_mode ~= "auto" and diff_mode ~= "unified" and diff_mode ~= "split" then
		diff_mode = "auto"
	end
	local refresh_secs = tonumber(p.refresh_secs)
	if refresh_secs == nil then
		refresh_secs = 120
	end
	return {
		pane = pane,
		cwd = cwd,
		host = host,
		auth_source = nil,
		trusted_hosts = {},
		server_version = nil,
		user = nil,
		context = { kind = "global", path = nil, project_id = nil },
		page_mode = "list",
		stopped = false,

		req_seq = 0,
		list_req_id = 0,
		detail_req_id = 0,
		section_req_ids = {
			mr = 0,
			approvals = 0,
			discussions = 0,
			diff_version = 0,
			commits = 0,
			pipelines = 0,
			jobs = 0,
		},
		log_req_id = 0,
		switcher_req_id = 0,
		user_req_id = 0,
		version_req_id = 0,

		state_filter = "opened",
		scope_filter = "all",
		search = M.new_field(""),
		search_submitted = "",
		sort = { col = "updated", dir = "desc" },
		page = 1,
		next_page = nil,
		prev_page = nil,
		total = nil,
		total_pages = nil,
		mrs = {},
		selected_mr_key = nil,
		list_loading = false,
		list_error = nil,

		detail = nil,
		mutating = nil,

		diff_mode = diff_mode,
		diff_wrap = if type(p.diff_wrap) == "boolean" then p.diff_wrap else true,
		show_system_notes_default = p.show_system_notes == true,
		refresh_secs = refresh_secs,

		focused_field = nil,
		overlay = nil,

		recent_repos = {},
		recent_groups = {},
		kv_recents = {},
	}
end

function M.serialize_saved(state: any): { [string]: any }
	local open_mr: { [string]: any }? = nil
	if state.page_mode == "detail" and state.detail ~= nil then
		open_mr = {
			host = state.detail.host,
			project_id = state.detail.project_id,
			project_path = state.detail.project_path,
			iid = state.detail.iid,
			tab = state.detail.tab,
		}
	end
	return {
		host = state.host,
		context = {
			kind = state.context.kind,
			path = state.context.path,
			project_id = state.context.project_id,
		},
		state_filter = state.state_filter,
		scope_filter = state.scope_filter,
		search_submitted = state.search_submitted,
		sort = { col = state.sort.col, dir = state.sort.dir },
		page = state.page,
		diff_mode = state.diff_mode,
		diff_wrap = state.diff_wrap,
		show_system_notes = state.show_system_notes_default,
		refresh_secs = state.refresh_secs,
		open_mr = open_mr,
	}
end

function M.discussion_meta(disc: any): {
	is_resolvable: boolean,
	is_resolved: boolean,
	is_system: boolean,
	is_inline: boolean,
	position: any?,
	first_note: any?,
}
	local notes = if type(disc) == "table" and type(disc.notes) == "table" then disc.notes else {}
	local first_note = notes[1]
	local all_system = (#notes > 0)
	local has_resolvable = false
	local all_resolved = true
	for _, n in notes do
		if type(n) == "table" then
			if n.system ~= true then
				all_system = false
			end
			if n.resolvable == true then
				has_resolvable = true
				if n.resolved ~= true then
					all_resolved = false
				end
			end
		end
	end
	local is_resolvable = (disc.individual_note ~= true) and has_resolvable
	local is_resolved = is_resolvable and all_resolved
	local pos = if type(first_note) == "table" and type(first_note.position) == "table"
		then first_note.position
		else nil
	local is_inline = (pos ~= nil) and (first_note.type == "DiffNote" or pos.new_path ~= nil or pos.old_path ~= nil)
	return {
		is_resolvable = is_resolvable,
		is_resolved = is_resolved,
		is_system = all_system,
		is_inline = is_inline,
		position = pos,
		first_note = first_note,
	}
end

function M.count_unresolved(discussions: { any }?): number
	if type(discussions) ~= "table" then
		return 0
	end
	local count = 0
	for _, d in discussions do
		local meta = M.discussion_meta(d)
		if meta.is_resolvable and not meta.is_resolved then
			count += 1
		end
	end
	return count
end

function M.toggle_draft_title(mr: any): (boolean, string)
	local title = tostring(mr.title or "")
	local stripped = title
	local matched = false
	local patterns = {
		"^[Dd][Rr][Aa][Ff][Tt]:%s*",
		"^%[[Dd][Rr][Aa][Ff][Tt]%]%s*",
		"^%([Dd][Rr][Aa][Ff][Tt]%)%s*",
		"^[Ww][Ii][Pp]:%s*",
		"^%[[Ww][Ii][Pp]%]%s*",
	}
	for _, pat in patterns do
		local next_title, count = string.gsub(title, pat, "", 1)
		if count > 0 then
			stripped = next_title
			matched = true
			break
		end
	end
	local is_draft = (mr.draft == true) or (mr.work_in_progress == true) or matched
	if is_draft then
		return true, stripped
	else
		return false, "Draft: " .. title
	end
end

function M.merge_eligibility(mr: any): { can_merge: boolean, reason: string?, needs_auto_merge: boolean }
	if type(mr) ~= "table" then
		return { can_merge = false, reason = "MR details not loaded.", needs_auto_merge = false }
	end
	if mr.state ~= "opened" then
		return { can_merge = false, reason = "MR is " .. tostring(mr.state) .. ".", needs_auto_merge = false }
	end
	if mr.draft == true or mr.work_in_progress == true then
		return { can_merge = false, reason = "MR is marked as Draft.", needs_auto_merge = false }
	end
	if mr.has_conflicts == true then
		return { can_merge = false, reason = "Resolve merge conflicts first.", needs_auto_merge = false }
	end
	local dms = mr.detailed_merge_status
	if dms == "not_approved" then
		return { can_merge = false, reason = "Required approvals not met.", needs_auto_merge = false }
	elseif dms == "discussions_not_resolved" then
		return { can_merge = false, reason = "Unresolved discussions remain.", needs_auto_merge = false }
	elseif dms == "draft_status" then
		return { can_merge = false, reason = "MR is marked as Draft.", needs_auto_merge = false }
	elseif dms == "conflict" then
		return { can_merge = false, reason = "Resolve merge conflicts first.", needs_auto_merge = false }
	elseif dms == "ci_still_running" or dms == "ci_must_pass" then
		return { can_merge = true, reason = nil, needs_auto_merge = true }
	elseif mr.merge_status == "cannot_be_merged" then
		return { can_merge = false, reason = "MR cannot be merged.", needs_auto_merge = false }
	end
	return { can_merge = true, reason = nil, needs_auto_merge = false }
end

function M.approve_state(mr: any, approvals: any, user: any): {
	approved_by_me: boolean,
	can_act: boolean,
	disabled_reason: string?,
}
	if type(mr) ~= "table" then
		return { approved_by_me = false, can_act = false, disabled_reason = "MR not loaded" }
	end
	if mr.state ~= "opened" then
		return { approved_by_me = false, can_act = false, disabled_reason = "MR is " .. tostring(mr.state) }
	end
	local approved_by_me = false
	if type(approvals) == "table" then
		if approvals.user_has_approved == true then
			approved_by_me = true
		elseif type(approvals.approved_by) == "table" and type(user) == "table" and user.id ~= nil then
			for _, entry in approvals.approved_by do
				if type(entry) == "table" and type(entry.user) == "table" and entry.user.id == user.id then
					approved_by_me = true
					break
				end
			end
		end
	end
	if approved_by_me then
		return { approved_by_me = true, can_act = true, disabled_reason = nil }
	end
	if type(approvals) == "table" and approvals.user_can_approve == false then
		return { approved_by_me = false, can_act = false, disabled_reason = "You cannot approve this MR" }
	end
	return { approved_by_me = false, can_act = true, disabled_reason = nil }
end

function M.get_selected_file(detail: any): (any?, number?)
	if detail == nil or detail.diff_version.status ~= "ok" or detail.diff_version.data == nil then
		return nil, nil
	end
	local files = detail.diff_version.data.files or {}
	if #files == 0 then
		return nil, nil
	end
	if detail.selected_file_key ~= nil then
		for i, f in files do
			if M.file_key(f) == detail.selected_file_key then
				return f, i
			end
		end
	end
	detail.selected_file_key = M.file_key(files[1])
	return files[1], 1
end

function M.get_switcher_items(state: any): { { id: string, kind: string, label: string, detail: string?, path: string?, host: string?, project_id: number?, icon: string } }
	local ov = state.overlay
	if ov == nil or ov.kind ~= "switcher" then
		return {}
	end
	local q = string.lower(trim(ov.field.text))
	local out = {}
	local seen: { [string]: boolean } = {}

	local function add(item: any)
		if seen[item.id] then
			return
		end
		if q ~= "" then
			local hay = string.lower((item.label or "") .. " " .. (item.detail or "") .. " " .. (item.path or ""))
			if string.find(hay, q, 1, true) == nil then
				return
			end
		end
		seen[item.id] = true
		table.insert(out, item)
	end

	-- Global scope always available unless pinned.
	add({
		id = "global",
		kind = "global",
		label = "All my merge requests",
		detail = state.host or "Global",
		icon = "globe",
	})

	-- Recent repos from glab-tui & kv for current host.
	for _, r in state.recent_repos do
		if state.host == nil or r.host == state.host then
			add({
				id = "project:" .. r.project_path,
				kind = "project",
				label = r.project_path,
				detail = "Recent repo",
				path = r.project_path,
				host = r.host,
				icon = "folder",
			})
		end
	end
	for _, r in state.kv_recents do
		if r.host == state.host then
			add({
				id = r.kind .. ":" .. tostring(r.path or ""),
				kind = r.kind,
				label = tostring(r.path or ""),
				detail = if r.kind == "group" then "Recent group" else "Recent project",
				path = r.path,
				host = r.host,
				project_id = r.project_id,
				icon = if r.kind == "group" then "users" else "folder",
			})
		end
	end
	for _, g in state.recent_groups do
		add({
			id = "group:" .. g,
			kind = "group",
			label = g,
			detail = "Recent group",
			path = g,
			host = state.host,
			icon = "users",
		})
	end

	-- Remote search results.
	for _, p in ov.remote_projects do
		local path = p.path_with_namespace
		if type(path) == "string" and path ~= "" then
			add({
				id = "project:" .. path,
				kind = "project",
				label = path,
				detail = "Project #" .. tostring(p.id or ""),
				path = path,
				host = state.host,
				project_id = p.id,
				icon = "folder",
			})
		end
	end
	for _, g in ov.remote_groups do
		local path = g.full_path
		if type(path) == "string" and path ~= "" then
			add({
				id = "group:" .. path,
				kind = "group",
				label = path,
				detail = "Group",
				path = path,
				host = state.host,
				icon = "users",
			})
		end
	end

	return out
end

function M.filtered_inline_options(ov: any): { { value: string, label: string } }
	local q = string.lower(trim(ov.line_select.query or ""))
	local out = {}
	for _, ln in ov.lines do
		if q == "" or string.find(string.lower(ln.label), q, 1, true) ~= nil then
			table.insert(out, { value = ln.id, label = ln.label })
		end
	end
	return out
end

local function push_undo(field: TextField)
	table.insert(field.undo, { text = field.text, cursor = field.cursor })
	if #field.undo > MAX_UNDO then
		table.remove(field.undo, 1)
	end
end

local function pop_undo(field: TextField): boolean
	if #field.undo == 0 then
		return false
	end
	local snap = table.remove(field.undo)
	if snap ~= nil then
		field.text = snap.text
		field.cursor = snap.cursor
		field.anchor = nil
		return true
	end
	return false
end

local function sync_overlay_draft(state: any)
	local ov = state.overlay
	local d = state.detail
	if ov == nil or d == nil or ov.draft_key == nil or ov.field == nil then
		return
	end
	d.drafts[ov.draft_key] = {
		text = ov.field.text,
		cursor = ov.field.cursor,
	}
end

local function clear_overlay_draft(state: any)
	local ov = state.overlay
	local d = state.detail
	if ov == nil or d == nil or ov.draft_key == nil then
		return
	end
	d.drafts[ov.draft_key] = nil
end

local function get_open_select(state: any): {
	id: string,
	sel: SelectState,
	options: { { value: string, label: string, disabled: boolean? } },
	on_commit: (value: string) -> Intent,
}?
	local ov = state.overlay
	if ov ~= nil then
		if ov.kind == "inline_comment" and ov.line_select.open then
			return {
				id = M.IDS.INLINE_LINE_SELECT,
				sel = ov.line_select,
				options = M.filtered_inline_options(ov),
				on_commit = function(v: string): Intent
					ov.line_select.value = v
					ov.line_select.open = false
					ov.line_select.query = ""
					ov.line_select.cursor = 0
					return { handled = true }
				end,
			}
		elseif ov.kind == "settings" then
			if ov.host_select.open then
				local opts = {}
				for _, h in state.trusted_hosts do
					table.insert(opts, { value = h, label = h })
				end
				return {
					id = M.IDS.SETTINGS_HOST_SELECT,
					sel = ov.host_select,
					options = opts,
					on_commit = function(v: string): Intent
						ov.host_select.value = v
						ov.host_select.open = false
						return { handled = true }
					end,
				}
			elseif ov.diff_mode_select.open then
				return {
					id = M.IDS.SETTINGS_DIFF_MODE_SELECT,
					sel = ov.diff_mode_select,
					options = {
						{ value = "auto", label = "Auto (follow Tern)" },
						{ value = "unified", label = "Unified" },
						{ value = "split", label = "Split" },
					},
					on_commit = function(v: string): Intent
						ov.diff_mode_select.value = v
						ov.diff_mode_select.open = false
						return { handled = true }
					end,
				}
			elseif ov.refresh_select.open then
				return {
					id = M.IDS.SETTINGS_REFRESH_SELECT,
					sel = ov.refresh_select,
					options = {
						{ value = "0", label = "Off" },
						{ value = "60", label = "Every 60s" },
						{ value = "120", label = "Every 2m" },
						{ value = "300", label = "Every 5m" },
					},
					on_commit = function(v: string): Intent
						ov.refresh_select.value = v
						ov.refresh_select.open = false
						return { handled = true }
					end,
				}
			end
		end
		return nil
	end

	if state.page_mode == "detail" and state.detail ~= nil and state.detail.tab == "pipelines" then
		local d = state.detail
		if d.pipeline_select.open then
			local opts = {}
			local pipes = if d.pipelines.status == "ok" and d.pipelines.data ~= nil then d.pipelines.data.items else {}
			for _, p in pipes do
				table.insert(opts, {
					value = tostring(p.id),
					label = "#" .. tostring(p.id) .. " · " .. tostring(p.status or ""),
				})
			end
			return {
				id = M.IDS.PIPELINE_SELECT,
				sel = d.pipeline_select,
				options = opts,
				on_commit = function(v: string): Intent
					d.pipeline_select.value = v
					d.pipeline_select.open = false
					local pid = tonumber(v)
					if pid ~= nil then
						for _, p in pipes do
							if p.id == pid then
								d.selected_pipeline_id = p.id
								d.selected_pipeline_project_id = p.project_id or d.project_id
								d.selected_job_id = nil
								return { handled = true, fetch_section = "jobs" }
							end
						end
					end
					return { handled = true }
				end,
			}
		end
	end

	return nil
end

local function close_all_selects(state: any)
	if state.overlay ~= nil then
		if state.overlay.line_select ~= nil then
			state.overlay.line_select.open = false
		end
		if state.overlay.host_select ~= nil then
			state.overlay.host_select.open = false
		end
		if state.overlay.diff_mode_select ~= nil then
			state.overlay.diff_mode_select.open = false
		end
		if state.overlay.refresh_select ~= nil then
			state.overlay.refresh_select.open = false
		end
	end
	if state.detail ~= nil and state.detail.pipeline_select ~= nil then
		state.detail.pipeline_select.open = false
	end
end

function M.open_comment_overlay(state: any): Intent
	local d = state.detail
	if d == nil or d.mr.status ~= "ok" or d.mr.data == nil then
		return { handled = false }
	end
	local draft = d.drafts["comment"]
	local field = M.new_field(if draft ~= nil then draft.text else "")
	if draft ~= nil then
		field.cursor = math.min(draft.cursor, utf16.len(field.text))
	end
	state.overlay = {
		kind = "comment",
		draft_key = "comment",
		field = field,
		project_id = d.project_id or d.mr.data.project_id,
		iid = d.iid,
	}
	state.focused_field = M.IDS.COMMENT_BODY
	return { handled = true, focus_node = M.IDS.COMMENT_BODY }
end

function M.open_reply_overlay(state: any, discussion_id: string, author_hint: string?): Intent
	local d = state.detail
	if d == nil or d.mr.status ~= "ok" or d.mr.data == nil then
		return { handled = false }
	end
	local draft_key = "reply:" .. discussion_id
	local draft = d.drafts[draft_key]
	local field = M.new_field(if draft ~= nil then draft.text else "")
	if draft ~= nil then
		field.cursor = math.min(draft.cursor, utf16.len(field.text))
	end
	state.overlay = {
		kind = "reply",
		draft_key = draft_key,
		discussion_id = discussion_id,
		author_hint = author_hint,
		field = field,
		project_id = d.project_id or d.mr.data.project_id,
		iid = d.iid,
	}
	state.focused_field = M.IDS.REPLY_BODY
	return { handled = true, focus_node = M.IDS.REPLY_BODY }
end

function M.open_inline_comment_overlay(state: any): Intent
	local d = state.detail
	if d == nil or d.mr.status ~= "ok" or d.mr.data == nil then
		return { handled = false }
	end
	if d.diff_version.status ~= "ok" or d.diff_version.data == nil then
		return {
			handled = true,
			toast = { level = "info", text = "Diff is not loaded yet." },
		}
	end
	local dv = d.diff_version.data
	if dv.can_inline_comment ~= true or dv.base_sha == nil or dv.start_sha == nil or dv.head_sha == nil then
		return {
			handled = true,
			toast = { level = "error", text = "Inline comments unavailable", sub = dv.fallback_notice or "Missing diff version SHAs." },
		}
	end
	local file = M.get_selected_file(d)
	if file == nil then
		return { handled = true, toast = { level = "info", text = "No file selected." } }
	end
	local lines, parsed_trunc = diff.parse_lines(file.diff)
	if #lines == 0 then
		return {
			handled = true,
			toast = {
				level = "info",
				text = "No commentable diff lines in this file",
				sub = if parsed_trunc then "Diff exceeds 256 KiB parser bound." else "File may be binary or empty.",
			},
		}
	end
	-- Default to first added/deleted line if any, else first line.
	local default_id = lines[1].id
	for _, ln in lines do
		if ln.kind == "add" or ln.kind == "del" then
			default_id = ln.id
			break
		end
	end
	local fk = M.file_key(file)
	local draft_key = "inline:" .. fk
	local draft = d.drafts[draft_key]
	local field = M.new_field(if draft ~= nil then draft.text else "")
	if draft ~= nil then
		field.cursor = math.min(draft.cursor, utf16.len(field.text))
	end
	state.overlay = {
		kind = "inline_comment",
		draft_key = draft_key,
		host = d.host,
		project_id = d.project_id or d.mr.data.project_id,
		iid = d.iid,
		version_id = dv.version_id,
		base_sha = dv.base_sha,
		start_sha = dv.start_sha,
		head_sha = dv.head_sha,
		old_path = file.old_path or file.new_path,
		new_path = file.new_path or file.old_path,
		lines = lines,
		lines_truncated = parsed_trunc,
		line_select = M.new_select(default_id, true),
		field = field,
	}
	state.focused_field = M.IDS.INLINE_BODY
	return { handled = true, focus_node = M.IDS.INLINE_BODY }
end

function M.open_merge_overlay(state: any): Intent
	local d = state.detail
	if d == nil or d.mr.status ~= "ok" or d.mr.data == nil then
		return { handled = false }
	end
	local mr = d.mr.data
	local elig = M.merge_eligibility(mr)
	if not elig.can_merge then
		return {
			handled = true,
			toast = { level = "error", text = "Cannot merge MR", sub = elig.reason },
		}
	end
	local known_ver = state.server_version ~= nil
	local auto_on = if known_ver then elig.needs_auto_merge else false
	state.overlay = {
		kind = "merge",
		project_id = d.project_id or mr.project_id,
		iid = d.iid,
		reviewed_sha = mr.sha or (mr.diff_refs and mr.diff_refs.head_sha) or "",
		squash = mr.squash == true,
		delete_source_branch = mr.force_remove_source_branch == true or mr.should_remove_source_branch == true,
		auto_merge = auto_on,
		conflict_error = nil,
	}
	state.focused_field = nil
	return { handled = true, focus_node = false }
end

function M.open_confirm_close_reopen(state: any): Intent
	local d = state.detail
	if d == nil or d.mr.status ~= "ok" or d.mr.data == nil then
		return { handled = false }
	end
	local mr = d.mr.data
	if mr.state == "merged" then
		return {
			handled = true,
			toast = { level = "info", text = "Merged MRs cannot be closed or reopened." },
		}
	end
	local is_closed = mr.state == "closed"
	state.overlay = {
		kind = "confirm",
		action = if is_closed then "reopen_mr" else "close_mr",
		title = if is_closed then ("Reopen !" .. tostring(d.iid) .. "?") else ("Close !" .. tostring(d.iid) .. "?"),
		message = tostring(mr.title or ""),
		confirm_label = if is_closed then "Reopen MR" else "Close MR",
		danger = not is_closed,
		project_id = d.project_id or mr.project_id,
		iid = d.iid,
	}
	state.focused_field = nil
	return { handled = true, focus_node = false }
end

function M.open_switcher_overlay(state: any): Intent
	state.overlay = {
		kind = "switcher",
		field = M.new_field(""),
		selected_idx = 1,
		remote_projects = {},
		remote_groups = {},
		searching = false,
		error = nil,
	}
	state.focused_field = M.IDS.SWITCHER_INPUT
	return {
		handled = true,
		focus_node = M.IDS.SWITCHER_INPUT,
		switcher_search = "",
	}
end

function M.open_settings_overlay(state: any): Intent
	state.overlay = {
		kind = "settings",
		host_select = M.new_select(state.host, false),
		diff_mode_select = M.new_select(state.diff_mode, false),
		diff_wrap = state.diff_wrap,
		show_system_notes = state.show_system_notes_default,
		refresh_select = M.new_select(tostring(state.refresh_secs), false),
	}
	state.focused_field = nil
	return { handled = true, focus_node = false }
end

function M.open_job_log_overlay(state: any, job: any): Intent
	local d = state.detail
	if d == nil or type(job) ~= "table" then
		return { handled = false }
	end
	local job_proj = (type(job.pipeline) == "table" and job.pipeline.project_id)
		or d.selected_pipeline_project_id
		or d.project_id
	state.overlay = {
		kind = "job_log",
		project_id = job_proj,
		job_id = job.id,
		job_name = tostring(job.name or ("Job #" .. tostring(job.id))),
		job_stage = tostring(job.stage or ""),
		job_status = tostring(job.status or ""),
		loading = true,
		error = nil,
		text = "",
		truncated = false,
		total_bytes = 0,
		not_found = false,
	}
	state.focused_field = nil
	return {
		handled = true,
		focus_node = false,
		fetch_job_log = {
			project_id = job_proj,
			job_id = job.id,
			job_name = state.overlay.job_name,
			job_status = state.overlay.job_status,
		},
	}
end

local function submit_overlay(state: any): Intent
	local ov = state.overlay
	if ov == nil then
		return { handled = false }
	end
	if state.mutating ~= nil then
		return { handled = true }
	end

	if ov.kind == "comment" then
		local body = trim(ov.field.text)
		if body == "" then
			return { handled = true, toast = { level = "info", text = "Comment cannot be empty." } }
		end
		return {
			handled = true,
			mutate = {
				kind = "comment",
				project_id = ov.project_id,
				iid = ov.iid,
				body = body,
			},
		}
	elseif ov.kind == "reply" then
		local body = trim(ov.field.text)
		if body == "" then
			return { handled = true, toast = { level = "info", text = "Reply cannot be empty." } }
		end
		return {
			handled = true,
			mutate = {
				kind = "reply",
				project_id = ov.project_id,
				iid = ov.iid,
				discussion_id = ov.discussion_id,
				body = body,
			},
		}
	elseif ov.kind == "inline_comment" then
		local body = trim(ov.field.text)
		if body == "" then
			return { handled = true, toast = { level = "info", text = "Comment cannot be empty." } }
		end
		local selected_line: diff.DiffLine? = nil
		for _, ln in ov.lines do
			if ln.id == ov.line_select.value then
				selected_line = ln
				break
			end
		end
		if selected_line == nil then
			return { handled = true, toast = { level = "error", text = "Select a diff line first." } }
		end
		return {
			handled = true,
			mutate = {
				kind = "inline_comment",
				project_id = ov.project_id,
				iid = ov.iid,
				body = body,
				position = {
					base_sha = ov.base_sha,
					start_sha = ov.start_sha,
					head_sha = ov.head_sha,
					old_path = ov.old_path,
					new_path = ov.new_path,
					kind = selected_line.kind,
					old_line = selected_line.old_line,
					new_line = selected_line.new_line,
				},
			},
		}
	elseif ov.kind == "merge" then
		if ov.conflict_error ~= nil then
			return {
				handled = true,
				toast = { level = "error", text = "Head SHA changed; refresh and re-review before merging." },
			}
		end
		local use_auto = ov.auto_merge == true and state.server_version ~= nil
		return {
			handled = true,
			mutate = {
				kind = "merge",
				project_id = ov.project_id,
				iid = ov.iid,
				sha = ov.reviewed_sha,
				squash = ov.squash == true,
				should_remove_source_branch = ov.delete_source_branch == true,
				auto_merge = use_auto,
			},
		}
	elseif ov.kind == "confirm" then
		return {
			handled = true,
			mutate = {
				kind = ov.action,
				project_id = ov.project_id,
				iid = ov.iid,
			},
		}
	elseif ov.kind == "settings" then
		local prev_host = state.host
		local next_host = ov.host_select.value or state.host
		state.diff_mode = ov.diff_mode_select.value or state.diff_mode
		state.diff_wrap = ov.diff_wrap == true
		state.show_system_notes_default = ov.show_system_notes == true
		if state.detail ~= nil then
			state.detail.show_system_notes = state.show_system_notes_default
		end
		local rsecs = tonumber(ov.refresh_select.value)
		if rsecs ~= nil then
			state.refresh_secs = rsecs
		end
		state.overlay = nil
		state.focused_field = nil
		if next_host ~= nil and next_host ~= prev_host then
			return {
				handled = true,
				focus_node = false,
				save_prefs_kv = true,
				switch_host = { host = next_host, save_default = true },
			}
		end
		return {
			handled = true,
			focus_node = false,
			save_prefs_kv = true,
			toast = { level = "success", text = "Settings saved" },
		}
	end
	return { handled = false }
end

local function activate_switcher_item(state: any, item_id: string?): Intent
	local items = M.get_switcher_items(state)
	local chosen = nil
	if item_id ~= nil then
		for _, it in items do
			if it.id == item_id then
				chosen = it
				break
			end
		end
	else
		local idx = math.clamp(state.overlay.selected_idx or 1, 1, math.max(1, #items))
		chosen = items[idx]
	end
	if chosen == nil then
		return { handled = true }
	end
	state.overlay = nil
	state.focused_field = nil
	state.page_mode = "list"
	state.detail = nil
	state.page = 1
	state.selected_mr_key = nil
	if chosen.kind == "global" then
		state.context = { kind = "global", path = nil, project_id = nil }
		if state.scope_filter == "all" then
			state.scope_filter = "created_by_me"
		end
	elseif chosen.kind == "group" then
		state.context = { kind = "group", path = chosen.path, project_id = nil }
		state.scope_filter = "all"
	else
		state.context = { kind = "project", path = chosen.path, project_id = chosen.project_id }
		state.scope_filter = "all"
	end
	return {
		handled = true,
		focus_node = false,
		fetch_list = true,
	}
end

local function open_mr_from_list(state: any, mr: any): Intent
	if type(mr) ~= "table" or state.host == nil then
		return { handled = false }
	end
	local proj_path = url.extract_project_path(mr) or state.context.path or ("project-" .. tostring(mr.project_id or ""))
	state.page_mode = "detail"
	state.detail = M.new_detail(state.host, proj_path, mr.iid, mr.project_id, "overview")
	state.detail.show_system_notes = state.show_system_notes_default
	state.focused_field = nil
	return {
		handled = true,
		focus_node = false,
		fetch_detail = true,
	}
end

local function get_focused_field_binding(state: any): {
	id: string,
	field: TextField,
	multiline: boolean,
	on_submit: () -> Intent,
	on_escape: () -> Intent,
	on_change: (() -> Intent)?,
}?
	local fid = state.focused_field
	if fid == nil then
		return nil
	end
	local ov = state.overlay
	if ov ~= nil then
		if ov.kind == "comment" and fid == M.IDS.COMMENT_BODY then
			return {
				id = fid,
				field = ov.field,
				multiline = true,
				on_submit = function() return submit_overlay(state) end,
				on_escape = function()
					sync_overlay_draft(state)
					state.overlay = nil
					state.focused_field = nil
					return { handled = true, focus_node = false }
				end,
				on_change = function()
					sync_overlay_draft(state)
					return { handled = true }
				end,
			}
		elseif ov.kind == "reply" and fid == M.IDS.REPLY_BODY then
			return {
				id = fid,
				field = ov.field,
				multiline = true,
				on_submit = function() return submit_overlay(state) end,
				on_escape = function()
					sync_overlay_draft(state)
					state.overlay = nil
					state.focused_field = nil
					return { handled = true, focus_node = false }
				end,
				on_change = function()
					sync_overlay_draft(state)
					return { handled = true }
				end,
			}
		elseif ov.kind == "inline_comment" and fid == M.IDS.INLINE_BODY then
			return {
				id = fid,
				field = ov.field,
				multiline = true,
				on_submit = function() return submit_overlay(state) end,
				on_escape = function()
					sync_overlay_draft(state)
					state.overlay = nil
					state.focused_field = nil
					return { handled = true, focus_node = false }
				end,
				on_change = function()
					sync_overlay_draft(state)
					return { handled = true }
				end,
			}
		elseif ov.kind == "switcher" and fid == M.IDS.SWITCHER_INPUT then
			return {
				id = fid,
				field = ov.field,
				multiline = false,
				on_submit = function() return activate_switcher_item(state, nil) end,
				on_escape = function()
					state.overlay = nil
					state.focused_field = nil
					return { handled = true, focus_node = false }
				end,
				on_change = function()
					ov.selected_idx = 1
					return { handled = true, switcher_search = ov.field.text }
				end,
			}
		end
		return nil
	end

	if state.page_mode == "list" and fid == M.IDS.LIST_SEARCH then
		return {
			id = fid,
			field = state.search,
			multiline = false,
			on_submit = function()
				state.search_submitted = trim(state.search.text)
				state.page = 1
				state.focused_field = nil
				return { handled = true, focus_node = false, fetch_list = true }
			end,
			on_escape = function()
				state.focused_field = nil
				return { handled = true, focus_node = false }
			end,
		}
	end

	return nil
end

local function handle_select_key(sel_ctx: any, k: any): Intent
	local sel: SelectState = sel_ctx.sel
	local options = sel_ctx.options

	local function move(delta: number)
		local enabled = {}
		for _, opt in options do
			if opt.disabled ~= true then
				table.insert(enabled, opt.value)
			end
		end
		if #enabled == 0 then
			return
		end
		local idx = 1
		for i, v in enabled do
			if v == sel.active then
				idx = i
				break
			end
		end
		local next_idx = math.clamp(idx + delta, 1, #enabled)
		sel.active = enabled[next_idx]
	end

	if k.name == "escape" then
		sel.open = false
		if sel.search then
			sel.query = ""
			sel.cursor = 0
		end
		return { handled = true }
	elseif k.name == "up" or (k.ctrl and k.name == "p") then
		move(-1)
		return { handled = true }
	elseif k.name == "down" or (k.ctrl and k.name == "n") then
		move(1)
		return { handled = true }
	elseif k.name == "enter" then
		if sel.active ~= nil then
			for _, opt in options do
				if opt.value == sel.active and opt.disabled ~= true then
					return sel_ctx.on_commit(opt.value)
				end
			end
		end
		if #options > 0 and options[1].disabled ~= true then
			return sel_ctx.on_commit(options[1].value)
		end
		sel.open = false
		return { handled = true }
	end

	if sel.search then
		local changed = false
		if k.name == "backspace" then
			if sel.cursor > 0 then
				local prev = utf16.prev_pos(sel.query, sel.cursor)
				local nt, nc = utf16.splice(sel.query, prev, sel.cursor, "")
				sel.query = nt
				sel.cursor = nc
				changed = true
			end
		elseif k.name == "delete" then
			local nxt = utf16.next_pos(sel.query, sel.cursor)
			if nxt > sel.cursor then
				local nt, nc = utf16.splice(sel.query, sel.cursor, nxt, "")
				sel.query = nt
				sel.cursor = nc
				changed = true
			end
		elseif k.name == "left" then
			sel.cursor = utf16.prev_pos(sel.query, sel.cursor)
			return { handled = true }
		elseif k.name == "right" then
			sel.cursor = utf16.next_pos(sel.query, sel.cursor)
			return { handled = true }
		elseif k.name == "home" then
			sel.cursor = 0
			return { handled = true }
		elseif k.name == "end" then
			sel.cursor = utf16.len(sel.query)
			return { handled = true }
		elseif k.name == "paste" and type(k.text) == "string" and k.text ~= "" then
			local clean = string.gsub(string.gsub(k.text, "\r\n", " "), "[\r\n]", " ")
			local nt, nc = utf16.splice(sel.query, sel.cursor, sel.cursor, clean)
			sel.query = nt
			sel.cursor = nc
			changed = true
		elseif type(k.text) == "string" and k.text ~= "" and not k.ctrl and not k.meta then
			local b = string.byte(k.text, 1)
			if b ~= nil and b >= 32 then
				local nt, nc = utf16.splice(sel.query, sel.cursor, sel.cursor, k.text)
				sel.query = nt
				sel.cursor = nc
				changed = true
			end
		else
			-- Swallow keys while searchable select is open so nothing leaks to MR shortcuts.
			return { handled = false }
		end

		if changed then
			return { handled = true }
		end
	end

	return { handled = false }
end

local function handle_field_key(state: any, binding: any, k: any): Intent
	local f: TextField = binding.field

	if k.name == "escape" then
		return binding.on_escape()
	end

	-- Switcher keeps up/down list navigation active while typing in its search box.
	if state.overlay ~= nil and state.overlay.kind == "switcher" then
		if k.name == "up" or (k.ctrl and k.name == "p") then
			local items = M.get_switcher_items(state)
			if #items > 0 then
				state.overlay.selected_idx = math.clamp((state.overlay.selected_idx or 1) - 1, 1, #items)
			end
			return { handled = true }
		elseif k.name == "down" or (k.ctrl and k.name == "n") then
			local items = M.get_switcher_items(state)
			if #items > 0 then
				state.overlay.selected_idx = math.clamp((state.overlay.selected_idx or 1) + 1, 1, #items)
			end
			return { handled = true }
		end
	end

	-- Ctrl+L inside inline_comment opens line picker.
	if state.overlay ~= nil and state.overlay.kind == "inline_comment" and k.ctrl and k.name == "l" then
		state.overlay.line_select.open = true
		state.overlay.line_select.active = state.overlay.line_select.value
		return { handled = true }
	end

	if (k.ctrl or k.meta) and k.name == "z" then
		if pop_undo(f) then
			if binding.on_change ~= nil then
				return binding.on_change()
			end
			return { handled = true }
		end
		return { handled = false }
	end

	if k.name == "enter" then
		if binding.multiline then
			if k.ctrl or k.meta then
				return binding.on_submit()
			end
			push_undo(f)
			local nt, nc = utf16.splice(f.text, f.cursor, f.cursor, "\n")
			f.text = nt
			f.cursor = nc
			f.anchor = nil
			if binding.on_change ~= nil then
				return binding.on_change()
			end
			return { handled = true }
		else
			return binding.on_submit()
		end
	elseif k.name == "backspace" then
		if f.cursor > 0 then
			push_undo(f)
			local prev = utf16.prev_pos(f.text, f.cursor)
			local nt, nc = utf16.splice(f.text, prev, f.cursor, "")
			f.text = nt
			f.cursor = nc
			f.anchor = nil
			if binding.on_change ~= nil then
				return binding.on_change()
			end
			return { handled = true }
		end
		return { handled = false }
	elseif k.name == "delete" then
		local nxt = utf16.next_pos(f.text, f.cursor)
		if nxt > f.cursor then
			push_undo(f)
			local nt, nc = utf16.splice(f.text, f.cursor, nxt, "")
			f.text = nt
			f.cursor = nc
			f.anchor = nil
			if binding.on_change ~= nil then
				return binding.on_change()
			end
			return { handled = true }
		end
		return { handled = false }
	elseif k.name == "left" then
		f.cursor = utf16.prev_pos(f.text, f.cursor)
		f.anchor = nil
		return { handled = true }
	elseif k.name == "right" then
		f.cursor = utf16.next_pos(f.text, f.cursor)
		f.anchor = nil
		return { handled = true }
	elseif k.name == "home" or (k.ctrl and k.name == "a") then
		f.cursor = if binding.multiline then utf16.line_start(f.text, f.cursor) else 0
		f.anchor = nil
		return { handled = true }
	elseif k.name == "end" or (k.ctrl and k.name == "e") then
		f.cursor = if binding.multiline then utf16.line_end(f.text, f.cursor) else utf16.len(f.text)
		f.anchor = nil
		return { handled = true }
	elseif k.name == "paste" and type(k.text) == "string" and k.text ~= "" then
		local ins = string.gsub(k.text, "\r\n", "\n")
		if not binding.multiline then
			ins = string.gsub(ins, "[\r\n]", " ")
		else
			ins = string.gsub(ins, "\r", "\n")
		end
		push_undo(f)
		local nt, nc = utf16.splice(f.text, f.cursor, f.cursor, ins)
		f.text = nt
		f.cursor = nc
		f.anchor = nil
		if binding.on_change ~= nil then
			return binding.on_change()
		end
		return { handled = true }
	elseif type(k.text) == "string" and k.text ~= "" and not k.ctrl and not k.meta then
		local b = string.byte(k.text, 1)
		if b ~= nil and b >= 32 then
			push_undo(f)
			local nt, nc = utf16.splice(f.text, f.cursor, f.cursor, k.text)
			f.text = nt
			f.cursor = nc
			f.anchor = nil
			if binding.on_change ~= nil then
				return binding.on_change()
			end
			return { handled = true }
		end
	end

	-- Swallow unhandled keys while editing so shortcuts never fire.
	return { handled = false }
end

local function handle_overlay_key(state: any, k: any): Intent
	local ov = state.overlay
	if ov == nil then
		return { handled = false }
	end

	if k.name == "escape" then
		sync_overlay_draft(state)
		state.overlay = nil
		state.focused_field = nil
		return { handled = true, focus_node = false }
	end

	if ov.kind == "merge" then
		if k.name == "enter" then
			return submit_overlay(state)
		elseif k.name == "s" then
			ov.squash = not ov.squash
			return { handled = true }
		elseif k.name == "d" then
			ov.delete_source_branch = not ov.delete_source_branch
			return { handled = true }
		elseif k.name == "a" and state.server_version ~= nil then
			ov.auto_merge = not ov.auto_merge
			return { handled = true }
		end
	elseif ov.kind == "confirm" then
		if k.name == "enter" then
			return submit_overlay(state)
		end
	elseif ov.kind == "settings" then
		if k.name == "enter" then
			return submit_overlay(state)
		end
	elseif ov.kind == "job_log" then
		if k.name == "r" then
			ov.loading = true
			ov.error = nil
			return {
				handled = true,
				fetch_job_log = {
					project_id = ov.project_id,
					job_id = ov.job_id,
					job_name = ov.job_name,
					job_status = ov.job_status,
				},
			}
		elseif k.name == "y" and ov.text ~= "" then
			return { handled = true, copy = { text = ov.text, label = "Job log copied" } }
		end
	elseif ov.kind == "comment" or ov.kind == "reply" or ov.kind == "inline_comment" then
		if (k.ctrl or k.meta) and k.name == "enter" then
			return submit_overlay(state)
		elseif ov.kind == "inline_comment" and k.ctrl and k.name == "l" then
			ov.line_select.open = true
			ov.line_select.active = ov.line_select.value
			return { handled = true }
		end
	elseif ov.kind == "switcher" then
		if k.name == "up" or k.name == "k" then
			local items = M.get_switcher_items(state)
			if #items > 0 then
				ov.selected_idx = math.clamp((ov.selected_idx or 1) - 1, 1, #items)
			end
			return { handled = true }
		elseif k.name == "down" or k.name == "j" then
			local items = M.get_switcher_items(state)
			if #items > 0 then
				ov.selected_idx = math.clamp((ov.selected_idx or 1) + 1, 1, #items)
			end
			return { handled = true }
		elseif k.name == "enter" then
			return activate_switcher_item(state, nil)
		end
	end

	return { handled = false }
end

local function move_mr_selection(state: any, delta: number): boolean
	local mrs = state.mrs
	if #mrs == 0 then
		return false
	end
	local idx = 0
	if state.selected_mr_key ~= nil then
		for i, mr in mrs do
			if M.mr_key(mr) == state.selected_mr_key then
				idx = i
				break
			end
		end
	end
	local next_idx = if idx == 0 then (if delta >= 0 then 1 else #mrs) else math.clamp(idx + delta, 1, #mrs)
	local next_key = M.mr_key(mrs[next_idx])
	if next_key == state.selected_mr_key then
		return false
	end
	state.selected_mr_key = next_key
	return true
end

local function trigger_approve_or_unapprove(state: any): Intent
	local d = state.detail
	if d == nil or d.mr.status ~= "ok" or d.mr.data == nil or state.mutating ~= nil then
		return { handled = false }
	end
	local mr = d.mr.data
	local approvals = if d.approvals.status == "ok" then d.approvals.data else nil
	local ap = M.approve_state(mr, approvals, state.user)
	if not ap.can_act then
		return {
			handled = true,
			toast = { level = "info", text = ap.disabled_reason or "Approval not available." },
		}
	end
	if ap.approved_by_me then
		return {
			handled = true,
			mutate = {
				kind = "unapprove",
				project_id = d.project_id or mr.project_id,
				iid = d.iid,
			},
		}
	end
	return {
		handled = true,
		mutate = {
			kind = "approve",
			project_id = d.project_id or mr.project_id,
			iid = d.iid,
			sha = mr.sha or (mr.diff_refs and mr.diff_refs.head_sha),
		},
	}
end

local function trigger_draft_toggle(state: any): Intent
	local d = state.detail
	if d == nil or d.mr.status ~= "ok" or d.mr.data == nil or state.mutating ~= nil then
		return { handled = false }
	end
	local mr = d.mr.data
	if mr.state ~= "opened" then
		return { handled = true, toast = { level = "info", text = "Only open MRs can toggle Draft." } }
	end
	local was_draft, new_title = M.toggle_draft_title(mr)
	return {
		handled = true,
		mutate = {
			kind = "toggle_draft",
			project_id = d.project_id or mr.project_id,
			iid = d.iid,
			was_draft = was_draft,
			title = new_title,
		},
	}
end

local function switch_detail_tab(state: any, tab: string): Intent
	local d = state.detail
	if d == nil then
		return { handled = false }
	end
	if d.tab == tab then
		return { handled = false }
	end
	d.tab = tab
	local fetch_section: string? = nil
	if tab == "changes" and d.diff_version.status == "idle" then
		fetch_section = "diff_version"
	elseif tab == "commits" and d.commits.status == "idle" then
		fetch_section = "commits"
	elseif tab == "pipelines" and d.pipelines.status == "idle" then
		fetch_section = "pipelines"
	end
	return { handled = true, fetch_section = fetch_section }
end

function M.handle_key(state: any, k: any): Intent
	-- 1) Open select menu takes strict precedence over everything.
	local open_sel = get_open_select(state)
	if open_sel ~= nil then
		local res = handle_select_key(open_sel, k)
		-- If searchable combobox query changed, keep active pointed at first match.
		if open_sel.sel.search and open_sel.sel.open then
			local opts = M.filtered_inline_options(state.overlay)
			local found = false
			for _, o in opts do
				if o.value == open_sel.sel.active then
					found = true
					break
				end
			end
			if not found then
				open_sel.sel.active = if #opts > 0 then opts[1].value else nil
			end
		end
		return res
	end

	-- 2) Active text field (focused_field).
	local field_binding = get_focused_field_binding(state)
	if field_binding ~= nil then
		return handle_field_key(state, field_binding, k)
	end

	-- 3) Active modal / overlay controls.
	if state.overlay ~= nil then
		return handle_overlay_key(state, k)
	end

	-- 4) Active view shortcuts.
	if state.page_mode == "list" then
		if k.ctrl or k.meta or k.alt then
			return { handled = false }
		end
		if k.name == "j" or k.name == "down" then
			return { handled = move_mr_selection(state, 1) }
		elseif k.name == "k" or k.name == "up" then
			return { handled = move_mr_selection(state, -1) }
		elseif k.name == "enter" or k.name == "o" then
			for _, mr in state.mrs do
				if M.mr_key(mr) == state.selected_mr_key then
					return open_mr_from_list(state, mr)
				end
			end
			if #state.mrs > 0 then
				state.selected_mr_key = M.mr_key(state.mrs[1])
				return open_mr_from_list(state, state.mrs[1])
			end
			return { handled = false }
		elseif k.name == "/" then
			state.focused_field = M.IDS.LIST_SEARCH
			return { handled = true, focus_node = M.IDS.LIST_SEARCH }
		elseif k.name == "escape" then
			if state.search_submitted ~= "" or state.search.text ~= "" then
				state.search = M.new_field("")
				state.search_submitted = ""
				state.page = 1
				return { handled = true, fetch_list = true }
			end
			return { handled = false }
		elseif k.name == "g" then
			return M.open_switcher_overlay(state)
		elseif k.name == "r" then
			return { handled = true, fetch_list = true }
		elseif k.name == "," then
			return M.open_settings_overlay(state)
		elseif k.name == "1" then
			state.state_filter = "opened"
			state.page = 1
			return { handled = true, fetch_list = true }
		elseif k.name == "2" then
			state.state_filter = "merged"
			state.page = 1
			return { handled = true, fetch_list = true }
		elseif k.name == "3" then
			state.state_filter = "closed"
			state.page = 1
			return { handled = true, fetch_list = true }
		elseif k.name == "4" then
			state.state_filter = "all"
			state.page = 1
			return { handled = true, fetch_list = true }
		elseif k.name == "[" then
			if state.page > 1 then
				state.page -= 1
				return { handled = true, fetch_list = true }
			end
			return { handled = false }
		elseif k.name == "]" then
			local can_next = (state.next_page ~= nil)
				or (state.total_pages ~= nil and state.page < state.total_pages)
			if can_next then
				state.page = state.next_page or (state.page + 1)
				return { handled = true, fetch_list = true }
			end
			return { handled = false }
		end
		return { handled = false }
	end

	-- Detail view shortcuts.
	local d = state.detail
	if d == nil then
		return { handled = false }
	end
	if k.ctrl or k.meta or k.alt then
		return { handled = false }
	end

	if k.name == "escape" or k.name == "backspace" then
		state.page_mode = "list"
		state.detail = nil
		state.focused_field = nil
		return { handled = true, focus_node = false }
	elseif k.name == "tab" then
		local order = { "overview", "changes", "commits", "pipelines" }
		local idx = 1
		for i, t in order do
			if t == d.tab then
				idx = i
				break
			end
		end
		local next_idx = if k.shift then (((idx - 2) % #order) + 1) else ((idx % #order) + 1)
		return switch_detail_tab(state, order[next_idx])
	elseif k.name == "1" then
		return switch_detail_tab(state, "overview")
	elseif k.name == "2" then
		return switch_detail_tab(state, "changes")
	elseif k.name == "3" then
		return switch_detail_tab(state, "commits")
	elseif k.name == "4" then
		return switch_detail_tab(state, "pipelines")
	elseif k.name == "r" and not k.shift then
		return { handled = true, fetch_detail = true }
	elseif k.name == "a" and not k.shift then
		return trigger_approve_or_unapprove(state)
	elseif k.name == "m" and not k.shift then
		return M.open_merge_overlay(state)
	elseif k.name == "c" and not k.shift then
		if d.tab == "changes" then
			return M.open_inline_comment_overlay(state)
		end
		return M.open_comment_overlay(state)
	elseif k.name == "d" and not k.shift then
		return trigger_draft_toggle(state)
	elseif k.name == "x" and k.shift then
		return M.open_confirm_close_reopen(state)
	elseif k.name == "y" and not k.shift then
		if d.mr.status == "ok" and d.mr.data ~= nil and type(d.mr.data.web_url) == "string" then
			return { handled = true, copy = { text = d.mr.data.web_url, label = "MR URL copied" } }
		end
		return { handled = false }
	elseif k.name == "b" and k.shift then
		if d.mr.status == "ok" and d.mr.data ~= nil and type(d.mr.data.web_url) == "string" then
			return { handled = true, open_browser = d.mr.data.web_url }
		end
		return { handled = false }
	elseif k.name == "," then
		return M.open_settings_overlay(state)
	end

	-- Tab-specific shortcuts.
	if d.tab == "overview" then
		if k.name == "s" and not k.shift then
			d.show_system_notes = not d.show_system_notes
			return { handled = true }
		elseif k.name == "u" and not k.shift then
			d.unresolved_only = not d.unresolved_only
			return { handled = true }
		end
	elseif d.tab == "changes" then
		if k.name == "v" and not k.shift then
			if state.diff_mode == "auto" then
				state.diff_mode = "unified"
			elseif state.diff_mode == "unified" then
				state.diff_mode = "split"
			else
				state.diff_mode = "auto"
			end
			return { handled = true }
		elseif k.name == "w" and not k.shift then
			state.diff_wrap = not state.diff_wrap
			return { handled = true }
		elseif k.name == "f" and not k.shift then
			d.changes_all_files = not d.changes_all_files
			return { handled = true }
		elseif k.name == "j" or k.name == "down" or k.name == "k" or k.name == "up" then
			if d.diff_version.status == "ok" and d.diff_version.data ~= nil then
				local files = d.diff_version.data.files or {}
				if #files > 0 then
					local _, cur_idx = M.get_selected_file(d)
					local delta = if (k.name == "j" or k.name == "down") then 1 else -1
					local next_idx = math.clamp((cur_idx or 1) + delta, 1, #files)
					d.selected_file_key = M.file_key(files[next_idx])
					return { handled = true }
				end
			end
		end
	elseif d.tab == "commits" then
		if d.commits.status == "ok" and d.commits.data ~= nil then
			local commits = d.commits.data.items or {}
			if #commits > 0 and (k.name == "j" or k.name == "down" or k.name == "k" or k.name == "up") then
				local idx = 1
				for i, c in commits do
					if c.id == d.selected_commit_id then
						idx = i
						break
					end
				end
				local delta = if (k.name == "j" or k.name == "down") then 1 else -1
				d.selected_commit_id = commits[math.clamp(idx + delta, 1, #commits)].id
				return { handled = true }
			end
		end
	elseif d.tab == "pipelines" then
		if d.jobs.status == "ok" and d.jobs.data ~= nil then
			local jobs = d.jobs.data.items or {}
			if #jobs > 0 then
				local idx = 1
				for i, j in jobs do
					if j.id == d.selected_job_id then
						idx = i
						break
					end
				end
				if k.name == "j" or k.name == "down" then
					d.selected_job_id = jobs[math.clamp(idx + 1, 1, #jobs)].id
					return { handled = true }
				elseif k.name == "k" or k.name == "up" then
					d.selected_job_id = jobs[math.clamp(idx - 1, 1, #jobs)].id
					return { handled = true }
				elseif k.name == "enter" or k.name == "l" then
					local chosen = jobs[idx]
					if chosen ~= nil then
						return M.open_job_log_overlay(state, chosen)
					end
				end
			end
		end
	end

	return { handled = false }
end

local function find_job_by_id(detail: any, id_str: string?): any?
	if detail == nil or detail.jobs.status ~= "ok" or detail.jobs.data == nil or id_str == nil then
		return nil
	end
	local jid = tonumber(id_str)
	if jid == nil then
		return nil
	end
	for _, j in detail.jobs.data.items or {} do
		if j.id == jid then
			return j
		end
	end
	return nil
end

function M.handle_event(state: any, ev: any): Intent
	local etype = ev.ev
	local id = ev.id

	-- Native text editing events.
	if etype == "focus" and type(id) == "string" then
		-- Ignore focus requests for main-view fields while a modal overlay is active.
		if state.overlay ~= nil and string.sub(id, 1, 6) ~= "layer." then
			return { handled = false }
		end
		close_all_selects(state)
		state.focused_field = id
		return { handled = true, focus_node = id }
	elseif etype == "edit" then
		local binding = get_focused_field_binding(state)
		if binding == nil or binding.id ~= id then
			return { handled = false }
		end
		local f = binding.field
		if ev.len ~= utf16.len(f.text) then
			return { handled = false }
		end
		local ins = tostring(ev.text or "")
		if not binding.multiline then
			ins = string.gsub(string.gsub(ins, "\r\n", " "), "[\r\n]", " ")
		else
			ins = string.gsub(ins, "\r\n", "\n")
		end
		local is_caret_only = (ev.from == ev.to and ins == "")
		if not is_caret_only then
			push_undo(f)
			local nt = utf16.splice(f.text, ev.from, ev.to, ins)
			f.text = nt
		end
		f.cursor = math.clamp(tonumber(ev.cursor) or 0, 0, utf16.len(f.text))
		f.anchor = nil
		if not is_caret_only and binding.on_change ~= nil then
			return binding.on_change()
		end
		return { handled = true }
	elseif etype == "undo" then
		local binding = get_focused_field_binding(state)
		if binding == nil or binding.id ~= id then
			return { handled = false }
		end
		if pop_undo(binding.field) then
			if binding.on_change ~= nil then
				return binding.on_change()
			end
			return { handled = true }
		end
		return { handled = false }
	end

	-- Overlay events (modal isolation).
	if state.overlay ~= nil then
		local ov = state.overlay
		if etype == "action" then
			local act = ev.act
			if act == "close_overlay" then
				sync_overlay_draft(state)
				state.overlay = nil
				state.focused_field = nil
				return { handled = true, focus_node = false }
			elseif act == "discard_overlay" then
				clear_overlay_draft(state)
				state.overlay = nil
				state.focused_field = nil
				return { handled = true, focus_node = false }
			elseif act == "submit_overlay" then
				return submit_overlay(state)
			elseif act == "clear" and id == M.IDS.SWITCHER_INPUT and ov.kind == "switcher" then
				ov.field = M.new_field("")
				ov.selected_idx = 1
				return { handled = true, switcher_search = "" }
			elseif act == "refresh_job_log" and ov.kind == "job_log" then
				ov.loading = true
				ov.error = nil
				return {
					handled = true,
					fetch_job_log = {
						project_id = ov.project_id,
						job_id = ov.job_id,
						job_name = ov.job_name,
						job_status = ov.job_status,
					},
				}
			elseif act == "retry_log_job" and ov.kind == "job_log" then
				return {
					handled = true,
					mutate = { kind = "retry_job", project_id = ov.project_id, job_id = ov.job_id },
				}
			elseif act == "cancel_log_job" and ov.kind == "job_log" then
				return {
					handled = true,
					mutate = { kind = "cancel_job", project_id = ov.project_id, job_id = ov.job_id },
				}
			elseif act == "copy_log" and ov.kind == "job_log" then
				return { handled = true, copy = { text = ov.text or "", label = "Job log copied" } }
			end
		elseif etype == "toggle" then
			if ov.kind == "inline_comment" and id == M.IDS.INLINE_LINE_SELECT then
				ov.line_select.open = ev.open == true
				ov.line_select.active = ov.line_select.value
				if ov.line_select.open then
					state.focused_field = nil
					return { handled = true, focus_node = false }
				end
				return { handled = true }
			elseif ov.kind == "settings" then
				if id == M.IDS.SETTINGS_HOST_SELECT then
					ov.host_select.open = ev.open == true
					ov.host_select.active = ov.host_select.value
					return { handled = true }
				elseif id == M.IDS.SETTINGS_DIFF_MODE_SELECT then
					ov.diff_mode_select.open = ev.open == true
					ov.diff_mode_select.active = ov.diff_mode_select.value
					return { handled = true }
				elseif id == M.IDS.SETTINGS_REFRESH_SELECT then
					ov.refresh_select.open = ev.open == true
					ov.refresh_select.active = ov.refresh_select.value
					return { handled = true }
				end
			end
		elseif etype == "change" then
			if ov.kind == "inline_comment" and id == M.IDS.INLINE_LINE_SELECT then
				ov.line_select.value = tostring(ev.value)
				ov.line_select.open = false
				ov.line_select.query = ""
				ov.line_select.cursor = 0
				return { handled = true }
			elseif ov.kind == "merge" then
				if id == M.IDS.MERGE_SQUASH_SW then
					ov.squash = ev.value == true
					return { handled = true }
				elseif id == M.IDS.MERGE_DELETE_SW then
					ov.delete_source_branch = ev.value == true
					return { handled = true }
				elseif id == M.IDS.MERGE_AUTOMERGE_SW and state.server_version ~= nil then
					ov.auto_merge = ev.value == true
					return { handled = true }
				end
			elseif ov.kind == "settings" then
				if id == M.IDS.SETTINGS_HOST_SELECT then
					ov.host_select.value = tostring(ev.value)
					ov.host_select.open = false
					return { handled = true }
				elseif id == M.IDS.SETTINGS_DIFF_MODE_SELECT then
					ov.diff_mode_select.value = tostring(ev.value)
					ov.diff_mode_select.open = false
					return { handled = true }
				elseif id == M.IDS.SETTINGS_REFRESH_SELECT then
					ov.refresh_select.value = tostring(ev.value)
					ov.refresh_select.open = false
					return { handled = true }
				elseif id == M.IDS.SETTINGS_DIFF_WRAP_SW then
					ov.diff_wrap = ev.value == true
					return { handled = true }
				elseif id == M.IDS.SETTINGS_SYS_NOTES_SW then
					ov.show_system_notes = ev.value == true
					return { handled = true }
				end
			end
		elseif (etype == "select" or etype == "activate") and ov.kind == "switcher" and id == M.IDS.SWITCHER_ITEMS then
			local idx_str = type(ev.item) == "string" and string.match(ev.item, "%.sw(%d+)$") or nil
			local idx = tonumber(idx_str)
			if idx ~= nil then
				ov.selected_idx = idx
				local items = M.get_switcher_items(state)
				if items[idx] ~= nil then
					return activate_switcher_item(state, items[idx].id)
				end
			end
			return { handled = true }
		end
		return { handled = false }
	end

	-- Global non-overlay actions.
	if etype == "action" then
		local act = ev.act
		if act == "open_switcher" then
			return M.open_switcher_overlay(state)
		elseif act == "open_settings" then
			return M.open_settings_overlay(state)
		elseif act == "refresh" then
			if state.page_mode == "detail" then
				return { handled = true, fetch_detail = true }
			end
			return { handled = true, fetch_list = true }
		elseif act == "clear" and id == M.IDS.LIST_SEARCH then
			state.search = M.new_field("")
			state.search_submitted = ""
			state.page = 1
			state.focused_field = nil
			return { handled = true, focus_node = false, fetch_list = true }
		elseif act == "reset_filters" then
			state.state_filter = "opened"
			state.scope_filter = if state.context.kind == "global" then "created_by_me" else "all"
			state.search = M.new_field("")
			state.search_submitted = ""
			state.page = 1
			return { handled = true, fetch_list = true }
		elseif act == "prev_page" then
			if state.page > 1 then
				state.page -= 1
				return { handled = true, fetch_list = true }
			end
			return { handled = false }
		elseif act == "next_page" then
			if state.next_page ~= nil or (state.total_pages ~= nil and state.page < state.total_pages) then
				state.page = state.next_page or (state.page + 1)
				return { handled = true, fetch_list = true }
			end
			return { handled = false }
		elseif act == "sort" and id == M.IDS.MR_TABLE and type(ev.value) == "table" then
			local col = ev.value.col
			local dir = if ev.value.dir == "asc" then "asc" else "desc"
			if col == "updated" or col == "title" then
				state.sort = { col = col, dir = dir }
				state.page = 1
				return { handled = true, fetch_list = true }
			end
			return { handled = false }
		elseif act == "back" then
			state.page_mode = "list"
			state.detail = nil
			state.focused_field = nil
			return { handled = true, focus_node = false }
		elseif act == "copy_url" then
			local target_url: string? = nil
			if id == M.IDS.MR_TABLE and type(ev.item) == "string" then
				for _, mr in state.mrs do
					if M.mr_key(mr) == ev.item then
						target_url = mr.web_url
						break
					end
				end
			elseif state.detail ~= nil and state.detail.mr.status == "ok" and state.detail.mr.data ~= nil then
				target_url = state.detail.mr.data.web_url
			end
			if type(target_url) == "string" and target_url ~= "" then
				return { handled = true, copy = { text = target_url, label = "MR URL copied" } }
			end
			return { handled = false }
		elseif act == "open_browser" then
			local target_url: string? = nil
			if id == M.IDS.MR_TABLE and type(ev.item) == "string" then
				for _, mr in state.mrs do
					if M.mr_key(mr) == ev.item then
						target_url = mr.web_url
						break
					end
				end
			elseif state.detail ~= nil and state.detail.mr.status == "ok" and state.detail.mr.data ~= nil then
				target_url = state.detail.mr.data.web_url
			end
			if type(target_url) == "string" and target_url ~= "" then
				return { handled = true, open_browser = target_url }
			end
			return { handled = false }
		elseif act == "open_mr" and id == M.IDS.MR_TABLE and type(ev.item) == "string" then
			for _, mr in state.mrs do
				if M.mr_key(mr) == ev.item then
					state.selected_mr_key = ev.item
					return open_mr_from_list(state, mr)
				end
			end
			return { handled = false }
		elseif act == "copy_branch" and state.detail ~= nil and state.detail.mr.status == "ok" and state.detail.mr.data ~= nil then
			local br = tostring(state.detail.mr.data.source_branch or "")
			if br ~= "" then
				return { handled = true, copy = { text = br, label = "Branch copied" } }
			end
			return { handled = false }
		elseif act == "approve_toggle" then
			return trigger_approve_or_unapprove(state)
		elseif act == "open_merge" then
			return M.open_merge_overlay(state)
		elseif act == "open_comment" then
			return M.open_comment_overlay(state)
		elseif act == "open_inline_comment" then
			return M.open_inline_comment_overlay(state)
		elseif act == "toggle_draft" then
			return trigger_draft_toggle(state)
		elseif act == "open_close_reopen" then
			return M.open_confirm_close_reopen(state)
		elseif act == "view_pipelines" then
			return switch_detail_tab(state, "pipelines")
		elseif act == "reply_disc" and type(ev.value) == "string" then
			return M.open_reply_overlay(state, ev.value, nil)
		elseif act == "resolve_disc" and type(ev.value) == "string" and state.detail ~= nil then
			local d = state.detail
			if d.mr.status == "ok" and d.mr.data ~= nil then
				return {
					handled = true,
					mutate = {
						kind = "resolve_discussion",
						project_id = d.project_id or d.mr.data.project_id,
						iid = d.iid,
						discussion_id = ev.value,
						resolved = true,
					},
				}
			end
		elseif act == "unresolve_disc" and type(ev.value) == "string" and state.detail ~= nil then
			local d = state.detail
			if d.mr.status == "ok" and d.mr.data ~= nil then
				return {
					handled = true,
					mutate = {
						kind = "resolve_discussion",
						project_id = d.project_id or d.mr.data.project_id,
						iid = d.iid,
						discussion_id = ev.value,
						resolved = false,
					},
				}
			end
		elseif act == "jump_file" and type(ev.value) == "string" and state.detail ~= nil then
			local d = state.detail
			d.tab = "changes"
			if d.diff_version.status == "ok" and d.diff_version.data ~= nil then
				for _, f in d.diff_version.data.files or {} do
					if f.new_path == ev.value or f.old_path == ev.value then
						d.selected_file_key = M.file_key(f)
						break
					end
				end
				return { handled = true }
			end
			d.pending_jump_path = ev.value
			return { handled = true, fetch_section = "diff_version" }
		elseif act == "Copy SHA" and id == M.IDS.COMMITS_TABLE and type(ev.item) == "string" then
			return { handled = true, copy = { text = ev.item, label = "Commit SHA copied" } }
		elseif act == "retry_pipeline" and state.detail ~= nil then
			local d = state.detail
			if d.selected_pipeline_id ~= nil and d.selected_pipeline_project_id ~= nil then
				return {
					handled = true,
					mutate = {
						kind = "retry_pipeline",
						project_id = d.selected_pipeline_project_id,
						pipeline_id = d.selected_pipeline_id,
					},
				}
			end
		elseif id == M.IDS.JOBS_TABLE and type(ev.item) == "string" then
			-- Act strictly on ev.item (clicked/menu row), never previously selected row.
			local job = find_job_by_id(state.detail, ev.item)
			if job == nil then
				return { handled = false }
			end
			local job_proj = (type(job.pipeline) == "table" and job.pipeline.project_id)
				or (state.detail and state.detail.selected_pipeline_project_id)
				or (state.detail and state.detail.project_id)
			if act == "view_log" or act == "View log" then
				return M.open_job_log_overlay(state, job)
			elseif act == "Retry job" then
				return {
					handled = true,
					mutate = { kind = "retry_job", project_id = job_proj, job_id = job.id },
				}
			elseif act == "Cancel job" then
				return {
					handled = true,
					mutate = { kind = "cancel_job", project_id = job_proj, job_id = job.id },
				}
			end
		elseif act == "Open MR" and id == M.IDS.MR_TABLE and type(ev.item) == "string" then
			for _, mr in state.mrs do
				if M.mr_key(mr) == ev.item then
					state.selected_mr_key = ev.item
					return open_mr_from_list(state, mr)
				end
			end
		elseif act == "Copy URL" and id == M.IDS.MR_TABLE and type(ev.item) == "string" then
			for _, mr in state.mrs do
				if M.mr_key(mr) == ev.item and type(mr.web_url) == "string" then
					return { handled = true, copy = { text = mr.web_url, label = "MR URL copied" } }
				end
			end
		elseif act == "Open in Browser" and id == M.IDS.MR_TABLE and type(ev.item) == "string" then
			for _, mr in state.mrs do
				if M.mr_key(mr) == ev.item and type(mr.web_url) == "string" then
					return { handled = true, open_browser = mr.web_url }
				end
			end
		end
	elseif etype == "select" then
		if id == M.IDS.STATE_TABS and type(ev.item) == "string" then
			state.state_filter = ev.item
			state.page = 1
			return { handled = true, fetch_list = true }
		elseif id == M.IDS.SCOPE_TABS and type(ev.item) == "string" then
			state.scope_filter = ev.item
			state.page = 1
			return { handled = true, fetch_list = true }
		elseif id == M.IDS.MR_TABLE and type(ev.item) == "string" then
			state.selected_mr_key = ev.item
			return { handled = true }
		elseif id == M.IDS.DETAIL_CRUMB and type(ev.item) == "string" then
			if ev.item == "host" or ev.item == "project" then
				if ev.item == "project" and state.detail ~= nil then
					state.context = {
						kind = "project",
						path = state.detail.project_path,
						project_id = state.detail.project_id,
					}
					state.page_mode = "list"
					state.detail = nil
					state.page = 1
					return { handled = true, fetch_list = true }
				end
				state.page_mode = "list"
				state.detail = nil
				return { handled = true }
			end
		elseif id == M.IDS.DETAIL_TABS and type(ev.item) == "string" then
			return switch_detail_tab(state, ev.item)
		elseif id == M.IDS.DIFF_MODE_TABS and type(ev.item) == "string" then
			state.diff_mode = ev.item
			return { handled = true }
		elseif (id == M.IDS.DIFF_FILES_SPLIT or id == M.IDS.DIFF_FILES_STACK) and type(ev.item) == "string" then
			local d = state.detail
			if d ~= nil and d.diff_version.status == "ok" and d.diff_version.data ~= nil then
				local idx_s = string.match(ev.item, "%.f(%d+)$")
				local idx = tonumber(idx_s)
				local files = d.diff_version.data.files or {}
				if idx ~= nil and files[idx] ~= nil then
					d.selected_file_key = M.file_key(files[idx])
					return { handled = true }
				end
			end
		elseif id == M.IDS.COMMITS_TABLE and type(ev.item) == "string" and state.detail ~= nil then
			state.detail.selected_commit_id = ev.item
			return { handled = true }
		elseif id == M.IDS.JOBS_TABLE and type(ev.item) == "string" and state.detail ~= nil then
			state.detail.selected_job_id = tonumber(ev.item)
			return { handled = true }
		end
	elseif etype == "activate" then
		if id == M.IDS.MR_TABLE and type(ev.item) == "string" then
			for _, mr in state.mrs do
				if M.mr_key(mr) == ev.item then
					state.selected_mr_key = ev.item
					return open_mr_from_list(state, mr)
				end
			end
		elseif id == M.IDS.JOBS_TABLE and type(ev.item) == "string" then
			local job = find_job_by_id(state.detail, ev.item)
			if job ~= nil then
				state.detail.selected_job_id = job.id
				return M.open_job_log_overlay(state, job)
			end
		end
	elseif etype == "change" then
		if id == M.IDS.MR_PAGER and type(ev.value) == "number" then
			state.page = math.max(1, math.floor(ev.value))
			return { handled = true, fetch_list = true }
		elseif id == M.IDS.SYS_SWITCH and state.detail ~= nil then
			state.detail.show_system_notes = ev.value == true
			return { handled = true }
		elseif id == M.IDS.UNRESOLVED_SWITCH and state.detail ~= nil then
			state.detail.unresolved_only = ev.value == true
			return { handled = true }
		elseif id == M.IDS.DIFF_WRAP_SW then
			state.diff_wrap = ev.value == true
			return { handled = true }
		elseif id == M.IDS.ALL_FILES_SW and state.detail ~= nil then
			state.detail.changes_all_files = ev.value == true
			return { handled = true }
		elseif id == M.IDS.CHANGES_SPLIT and state.detail ~= nil and type(ev.value) == "table" and #ev.value == 2 then
			state.detail.changes_split_sizes = { ev.value[1], ev.value[2] }
			return { handled = true }
		elseif id == M.IDS.PIPELINE_SELECT and state.detail ~= nil then
			local d = state.detail
			d.pipeline_select.value = tostring(ev.value)
			d.pipeline_select.open = false
			local pid = tonumber(ev.value)
			if pid ~= nil and d.pipelines.status == "ok" and d.pipelines.data ~= nil then
				for _, p in d.pipelines.data.items or {} do
					if p.id == pid then
						d.selected_pipeline_id = p.id
						d.selected_pipeline_project_id = p.project_id or d.project_id
						d.selected_job_id = nil
						return { handled = true, fetch_section = "jobs" }
					end
				end
			end
			return { handled = true }
		end
	elseif etype == "toggle" then
		if id == M.IDS.PIPELINE_SELECT and state.detail ~= nil then
			state.detail.pipeline_select.open = ev.open == true
			state.detail.pipeline_select.active = state.detail.pipeline_select.value
			return { handled = true }
		end
	end

	return { handled = false }
end

return M
