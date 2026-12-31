--!strict
-- Native TSP view for the MR List screen.

local diff = require("./diff")
local state_mod = require("./state")
local url = require("./url")

local M = {}

function M.pipeline_dot(status: string?): (string, string)
	if status == "success" then
		return "success", "Passed"
	elseif status == "failed" then
		return "error", "Failed"
	elseif status == "running" then
		return "info", "Running"
	elseif status == "pending" or status == "created" or status == "waiting_for_resource" or status == "preparing" then
		return "warning", "Pending"
	elseif status == "canceled" or status == "skipped" then
		return "muted", tostring(status)
	elseif status == "manual" then
		return "accent", "Manual"
	end
	return "muted", "—"
end

local function mr_status_cell(mr: any): { text: string, dot: string }
	if mr.state == "merged" then
		return { text = "Merged", dot = "accent" }
	elseif mr.state == "closed" then
		return { text = "Closed", dot = "error" }
	elseif mr.draft == true or mr.work_in_progress == true then
		return { text = "Draft", dot = "muted" }
	elseif mr.has_conflicts == true then
		return { text = "Conflicts", dot = "error" }
	end
	local hp = mr.head_pipeline
	if type(hp) == "table" and type(hp.status) == "string" then
		local tone, lbl = M.pipeline_dot(hp.status)
		return { text = lbl, dot = tone }
	end
	return { text = "Open", dot = "success" }
end

local function format_users(users: any): string
	if type(users) ~= "table" then
		return "—"
	end
	local out: { string } = {}
	for i = 1, #users do
		local u = users[i]
		if type(u) == "table" then
			local name: string? = nil
			if type(u.username) == "string" and u.username ~= "" then
				name = u.username
			elseif type(u.name) == "string" and u.name ~= "" then
				name = u.name
			end
			if name ~= nil then
				table.insert(out, "@" .. name)
			end
		end
	end
	if #out == 0 then
		return "—"
	end
	return table.concat(out, ", ")
end

local function format_labels_text(labels: any): string
	if type(labels) ~= "table" or #labels == 0 then
		return "—"
	end
	local out: { string } = {}
	for i = 1, math.min(#labels, 4) do
		if type(labels[i]) == "string" and labels[i] ~= "" then
			table.insert(out, labels[i])
		end
	end
	if #out == 0 then
		return "—"
	end
	if #labels > 4 then
		table.insert(out, "+" .. tostring(#labels - 4))
	end
	return table.concat(out, ", ")
end

local function context_button_label(state: any): (string, string)
	if state.context.kind == "project" and type(state.context.path) == "string" then
		return state.context.path, "folder"
	elseif state.context.kind == "group" and type(state.context.path) == "string" then
		return state.context.path .. " (group)", "users"
	end
	return "All projects", "globe"
end

-- Keep the stage and its action together. In Issues the controls share
-- the existing toolbar; detail and MR screens use a row below their nav.
function M.checkout_controls(state: any, children: { any }, at: number?)
	local notice = state.clone_notice
	if not state.clone_status and not notice then return end
	local ui = tern.ui
	local row = if at then {} else children
	if state.clone_status then
		table.insert(row, ui.node("spinner", { key = "clone_progress", style = "dots", label = state.clone_status }))
		table.insert(row, ui.button("Cancel clone", { key = "cancel_clone_btn", actions = { click = "cancel_clone" } }))
	else
		table.insert(row, ui.text({ ui.span(notice.text, "warning") }))
		table.insert(row, ui.button("Dismiss", { key = "dismiss_clone_btn", variant = "quiet", actions = { click = "dismiss_clone" } }))
	end
	if at then
		table.insert(children, at, ui.node("row", { key = "checkout", align = "center", gap = "sm", wrap = true }, row))
	end
end

function M.render_chrome(state: any, opts: { title: string, busy: boolean }): { any }
	local ui = tern.ui
	local ctx_label, ctx_icon = context_button_label(state)
	local who_parts: { string } = {}
	if type(state.host) == "string" and state.host ~= "" then
		table.insert(who_parts, state.host)
	end
	if type(state.user) == "table" and type(state.user.username) == "string" then
		table.insert(who_parts, "@" .. state.user.username)
	end
	local who_text = table.concat(who_parts, " · ")

	local head = ui.node("row", { key = "head", justify = "between", align = "center", wrap = true }, {
		ui.node("row", { key = "left", gap = "sm", align = "center", wrap = true }, {
			ui.text({ ui.span(opts.title, "title") }),
			ui.button(ctx_label, {
				key = "context_btn",
				icon = ctx_icon,
				keys = { "g" },
				actions = { click = "open_switcher" },
			}),
			ui.text({ ui.span(who_text, "muted") }),
		}),
		ui.node("row", { key = "right", gap = "xs", align = "center" }, {
			ui.button("Refresh", {
				key = "refresh_btn",
				icon = "repeat",
				keys = { "r" },
				busy = opts.busy,
				actions = { click = "refresh" },
			}),
			ui.button("", {
				key = "settings_btn",
				icon = "sliders",
				variant = "quiet",
				title = "Settings (,)",
				keys = { "," },
				actions = { click = "open_settings" },
			}),
		}),
	})

	local section_tabs = ui.node("tabs", {
		key = "section_tabs",
		variant = "underline",
		active = state.view_section or "mrs",
		items = {
			{ id = "mrs", label = "Merge Requests" },
			{ id = "pipelines", label = "Pipelines" },
			{ id = "issues", label = "Issues" },
		},
	})

	return { head, section_tabs }
end

function M.render(state: any, _cx: any): { main: any, dock: any }
	local ui = tern.ui
	local now_unix = os.time()
	local chrome = M.render_chrome(state, { title = "GitLab", busy = state.list_loading })

	local mr_label_count = 0
	if type(state.labels_filter) == "table" then
		mr_label_count += #state.labels_filter
	end
	if type(state.labels_excluded) == "table" then
		mr_label_count += #state.labels_excluded
	end
	local mr_filter_count = state_mod.mr_filter_count(state)

	-- Toolbar row
	local toolbar = ui.node("row", { key = "toolbar", gap = "sm", align = "center", wrap = true }, {
		ui.node("tabs", {
			key = "state_tabs",
			variant = "segmented",
			active = state.state_filter,
			items = {
				{ id = "opened", label = "Open" },
				{ id = "merged", label = "Merged" },
				{ id = "closed", label = "Closed" },
				{ id = "all", label = "All" },
			},
		}),
		ui.node("tabs", {
			key = "scope_tabs",
			variant = "segmented",
			active = state.scope_filter,
			items = {
				{ id = "all", label = "Everyone" },
				{ id = "review_requested", label = "Reviewing" },
				{ id = "assigned_to_me", label = "Assigned" },
				{ id = "created_by_me", label = "Created" },
			},
		}),
		ui.node("input", {
			key = "list_search",
			text = state.search.text,
			cursor = state.search.cursor,
			anchor = state.search.anchor,
			icon = "search",
			clear = true,
			keys = { "/" },
			placeholder = "Search MRs (/)…",
			grow = 1,
		}),
		ui.button(if mr_label_count > 0 then string.format("Labels (%d)", mr_label_count) else "Labels", {
			key = "mr_labels_btn",
			variant = "default",
			keys = { "l" },
			title = "Filter by labels",
			actions = { click = "open_mr_labels" },
		}),
		ui.button(if mr_filter_count > 0 then string.format("Filters (%d)", mr_filter_count) else "Filters", {
			key = "mr_filters_btn",
			variant = "default",
			keys = { "f" },
			title = "Filter merge requests",
			actions = { click = "open_mr_filters" },
		}),
	})

	local main_children: { any } = { chrome[1], chrome[2], toolbar }
	M.checkout_controls(state, main_children, 4)

	-- 4-state body
	if state.list_loading and #state.mrs == 0 and state.list_error == nil then
		table.insert(
			main_children,
			ui.node("col", { key = "loading_box", align = "center", justify = "center", grow = 1 }, {
				ui.node("spinner", { key = "spin", style = "dots", label = "Loading merge requests…" }),
			})
		)
	elseif state.list_error ~= nil then
		table.insert(
			main_children,
			ui.node("empty", {
				key = "mr_error",
				tone = "error",
				icon = "warn",
				title = "Could not load merge requests",
				text = tostring(state.list_error),
				grow = 1,
			}, {
				ui.button("Retry", {
					key = "retry_btn",
					variant = "primary",
					icon = "repeat",
					actions = { click = "refresh" },
				}),
				ui.button("Switch Repo", {
					key = "switch_btn",
					icon = "folder",
					actions = { click = "open_switcher" },
				}),
				ui.button("Settings", {
					key = "err_settings_btn",
					variant = "quiet",
					icon = "sliders",
					actions = { click = "open_settings" },
				}),
			})
		)
	elseif #state.mrs == 0 then
		table.insert(
			main_children,
			ui.node("empty", {
				key = "mr_empty",
				icon = "inbox",
				title = "No merge requests",
				text = "No merge requests match the current filter.",
				grow = 1,
			}, {
				ui.button("Reset Filters", {
					key = "reset_btn",
					variant = "primary",
					actions = { click = "reset_filters" },
				}),
				ui.button("Switch Repo", {
					key = "empty_switch_btn",
					icon = "folder",
					actions = { click = "open_switcher" },
				}),
			})
		)
	else
		local show_project = state.context.kind ~= "project"
		local cols: { any } = {
			{ id = "iid", head = "MR", align = "end", mono = true, priority = 8 },
			{ id = "title", head = "Title", grow = 1, truncate = "end", priority = 10, sortable = true },
		}
		if show_project then
			table.insert(cols, { id = "project", head = "Project", truncate = "middle", priority = 5 })
		end
		table.insert(cols, { id = "author", head = "Author", priority = 6 })
		table.insert(cols, { id = "assignee", head = "Assignee", truncate = "end", priority = 6 })
		table.insert(cols, { id = "reviewers", head = "Reviewers", truncate = "end", priority = 5 })
		table.insert(cols, { id = "labels", head = "Labels", truncate = "end", priority = 4 })
		table.insert(cols, { id = "branch", head = "Branch", mono = true, truncate = "middle", priority = 3 })
		table.insert(cols, { id = "status", head = "Status", priority = 7 })
		table.insert(cols, { id = "notes", head = "Notes", align = "end", mono = true, priority = 4 })
		table.insert(
			cols,
			{ id = "updated", head = "Updated", align = "end", mono = true, priority = 9, sortable = true }
		)

		local rows = table.create(#state.mrs)
		for i, mr in state.mrs do
			local author_name = if type(mr.author) == "table"
				then ("@" .. tostring(mr.author.username or mr.author.name or ""))
				else "—"
			local branch_str = tostring(mr.source_branch or "")
			if type(mr.target_branch) == "string" and mr.target_branch ~= "" then
				branch_str = branch_str .. " → " .. mr.target_branch
			end
			local assignee_list = mr.assignees
			if (type(assignee_list) ~= "table" or #assignee_list == 0) and type(mr.assignee) == "table" then
				assignee_list = { mr.assignee }
			end
			local cells: { [string]: any } = {
				iid = "!" .. tostring(mr.iid or ""),
				title = tostring(mr.title or "(untitled)"),
				author = author_name,
				assignee = format_users(assignee_list),
				reviewers = format_users(mr.reviewers),
				labels = format_labels_text(mr.labels),
				branch = branch_str,
				status = mr_status_cell(mr),
				notes = tostring(mr.user_notes_count or 0),
				updated = url.format_age(mr.updated_at, now_unix),
			}
			if show_project then
				cells.project = url.extract_project_path(mr) or ("#" .. tostring(mr.project_id or ""))
			end
			rows[i] = {
				id = state_mod.mr_key(mr),
				menu = { "Open MR", "Open in agent", "Review with agent", "Copy URL", "Open in Browser" },
				cells = cells,
			}
		end

		table.insert(
			main_children,
			ui.node("table", {
				key = "mr_table",
				selectable = true,
				selected = state.selected_mr_key,
				sort = state.sort,
				cols = cols,
				rows = rows,
			})
		)

		-- Pagination: range pager when GitLab reports x-total, compact Prev/Next row when x-total is omitted.
		if state.total ~= nil then
			table.insert(
				main_children,
				ui.node("pager", {
					key = "mr_pager",
					variant = "range",
					page = state.page,
					total = state.total,
					size = 25,
					label = "merge requests",
					loading = state.list_loading,
				})
			)
		else
			local has_prev = (state.prev_page ~= nil) or (state.page > 1)
			local has_next = (state.next_page ~= nil)
			table.insert(
				main_children,
				ui.node("row", { key = "mr_pager", justify = "between", align = "center" }, {
					ui.text({ ui.span("Page " .. tostring(state.page) .. " · " .. tostring(#state.mrs) .. " shown", "muted") }),
					ui.node("row", { key = "nav", gap = "xs" }, {
						ui.button("Prev", {
							key = "prev_btn",
							size = "sm",
							disabled = not has_prev,
							keys = { "[" },
							actions = { click = "prev_page" },
						}),
						ui.button("Next", {
							key = "next_btn",
							size = "sm",
							disabled = not has_next,
							keys = { "]" },
							actions = { click = "next_page" },
						}),
					}),
				})
			)
		end
	end

	-- Keep diff imported cleanly (suppress unused warning if any).
	local _ = diff.MAX_DIFF_BYTES

	local dock = ui.col({
		ui.text({
			ui.span("Tab", "key"),
			ui.span(" section · ", "muted"),
			ui.span("j/k", "key"),
			ui.span(" move · ", "muted"),
			ui.span("Enter", "key"),
			ui.span(" open · ", "muted"),
			ui.span("/", "key"),
			ui.span(" search · ", "muted"),
			ui.span("g", "key"),
			ui.span(" switch repo · ", "muted"),
			ui.span("1-4", "key"),
			ui.span(" state · ", "muted"),
			ui.span("[/]", "key"),
			ui.span(" page · ", "muted"),
			ui.span("l", "key"),
			ui.span(" labels · ", "muted"),
			ui.span("f", "key"),
			ui.span(" filters · ", "muted"),
			ui.span("r", "key"),
			ui.span(" refresh · ", "muted"),
			ui.span("t", "key"),
			ui.span(" review with agent · ", "muted"),
			ui.span(",", "key"),
			ui.span(" settings", "muted"),
		}),
	})

	return {
		main = ui.col(main_children),
		dock = dock,
	}
end

return M
