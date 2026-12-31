--!strict
-- Native TSP views for GitLab Issues (list and detail).

local issue_marks = require("./issue_marks")
local state_mod = require("./state")
local url = require("./url")
local view_detail = require("./view_detail")
local view_list = require("./view_list")

local M = {}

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

local function format_assignees_text(assignees: any): string
	if type(assignees) ~= "table" then
		return "—"
	end
	local out: { string } = {}
	for i = 1, #assignees do
		local u = assignees[i]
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

local function search_active(state: any): boolean
	local iss = state.issues
	if iss == nil then
		return false
	end
	if type(iss.search_submitted) == "string" and iss.search_submitted ~= "" then
		return true
	end
	if type(iss.search) == "table" and type(iss.search.text) == "string" and iss.search.text ~= "" then
		return true
	end
	return false
end

-- Plain-text form of the marks footer (tests + pinned copy).
function M.issues_footer_text(state: any): string
	local iss = state.issues
	local n = if iss.marks ~= nil then issue_marks.count(iss.marks) else 0
	if n == 0 then
		if search_active(state) then
			return "Tab section · j/k move · Enter open · n new · / search · 1-3 state · g switch repo · [/] page · r refresh · Space mark · a page · Esc clear search"
		end
		return "Tab section · j/k move · Enter open · n new · / search · 1-3 state · g switch repo · [/] page · r refresh · Space mark · a page · t work with agent"
	end
	local snaps = issue_marks.list(iss.marks)
	local shown: { string } = {}
	for i = 1, math.min(2, #snaps) do
		table.insert(shown, "#" .. tostring(snaps[i].iid))
	end
	local extra = if n > 2 then string.format(" +%d", n - 2) else ""
	local ids = table.concat(shown, " ") .. extra
	local last = if search_active(state)
		then "Esc clear search"
		elseif n == 1 then "T work with agent · Esc clear marks"
		else "T swarm · Esc clear marks"
	return string.format("%d selected: %s · Space mark · a page · %s", n, ids, last)
end

function M.issues_footer_spans(state: any): { any }
	local ui = tern.ui
	local iss = state.issues
	local n = if iss.marks ~= nil then issue_marks.count(iss.marks) else 0
	local esc_search = search_active(state)
	if n == 0 then
		local spans: { any } = {
			ui.span("Tab", "key"),
			ui.span(" section · ", "muted"),
			ui.span("j/k", "key"),
			ui.span(" move · ", "muted"),
			ui.span("Enter", "key"),
			ui.span(" open · ", "muted"),
			ui.span("n", "key"),
			ui.span(" new · ", "muted"),
			ui.span("/", "key"),
			ui.span(" search · ", "muted"),
			ui.span("1-3", "key"),
			ui.span(" state · ", "muted"),
			ui.span("g", "key"),
			ui.span(" switch repo · ", "muted"),
			ui.span("[/]", "key"),
			ui.span(" page · ", "muted"),
			ui.span("r", "key"),
			ui.span(" refresh · ", "muted"),
			ui.span("Space", "key"),
			ui.span(" mark · ", "muted"),
			ui.span("a", "key"),
			ui.span(" page · ", "muted"),
		}
		if esc_search then
			table.insert(spans, ui.span("Esc", "key"))
			table.insert(spans, ui.span(" clear search", "muted"))
		else
			table.insert(spans, ui.span("t", "key"))
			table.insert(spans, ui.span(" work with agent", "muted"))
		end
		return spans
	end
	local snaps = issue_marks.list(iss.marks)
	local shown: { string } = {}
	for i = 1, math.min(2, #snaps) do
		table.insert(shown, "#" .. tostring(snaps[i].iid))
	end
	local extra = if n > 2 then string.format(" +%d", n - 2) else ""
	local ids = table.concat(shown, " ") .. extra
	local spans2: { any } = {
		ui.span(string.format("%d selected: %s · ", n, ids), "muted"),
		ui.span("Space", "key"),
		ui.span(" mark · ", "muted"),
		ui.span("a", "key"),
		ui.span(" page · ", "muted"),
	}
	if esc_search then
		table.insert(spans2, ui.span("Esc", "key"))
		table.insert(spans2, ui.span(" clear search", "muted"))
	elseif n == 1 then
		table.insert(spans2, ui.span("T", "key"))
		table.insert(spans2, ui.span(" work with agent · ", "muted"))
		table.insert(spans2, ui.span("Esc", "key"))
		table.insert(spans2, ui.span(" clear marks", "muted"))
	else
		table.insert(spans2, ui.span("T", "key"))
		table.insert(spans2, ui.span(" swarm · ", "muted"))
		table.insert(spans2, ui.span("Esc", "key"))
		table.insert(spans2, ui.span(" clear marks", "muted"))
	end
	return spans2
end

function M.render_list(state: any, _cx: any): { main: any, dock: any }
	local ui = tern.ui
	local iss = state.issues
	local now_unix = os.time()
	local chrome = view_list.render_chrome(state, { title = "GitLab", busy = iss.loading })

	local selected_labels = if type(iss.labels_filter) == "table" then iss.labels_filter else {}
	local excluded_labels = if type(iss.labels_excluded) == "table" then iss.labels_excluded else {}
	local label_count = #selected_labels + #excluded_labels
	local mark_n = if iss.marks ~= nil then issue_marks.count(iss.marks) else 0
	local trail: { any } = {}
	view_list.checkout_controls(state, trail)
	if mark_n >= 2 then
		table.insert(
			trail,
			ui.button(string.format("Swarm %d issues", mark_n), {
				key = "swarm_issues_btn",
				variant = "primary",
				icon = "sparkle",
				keys = { "T" },
				actions = { click = "swarm_marked" },
			})
		)
		table.insert(
			trail,
			ui.button("", {
				key = "new_issue_btn",
				variant = "default",
				icon = "plus",
				title = "New Issue",
				keys = { "n" },
				disabled = if state.context.kind ~= "project" then "Select a project to create an issue" else false,
				actions = { click = "open_create_issue" },
			})
		)
	else
		table.insert(
			trail,
			ui.button("New Issue", {
				key = "new_issue_btn",
				variant = "primary",
				icon = "plus",
				keys = { "n" },
				disabled = if state.context.kind ~= "project" then "Select a project to create an issue" else false,
				actions = { click = "open_create_issue" },
			})
		)
	end
	local toolbar_kids: { any } = {
		ui.node("tabs", {
			key = "issue_state_tabs",
			variant = "segmented",
			active = iss.state_filter,
			items = {
				{ id = "opened", label = "Open" },
				{ id = "closed", label = "Closed" },
				{ id = "all", label = "All" },
			},
		}),
		ui.node("tabs", {
			key = "issue_scope_tabs",
			variant = "segmented",
			active = iss.scope_filter,
			items = {
				{ id = "all", label = "Everyone" },
				{ id = "assigned_to_me", label = "Assigned" },
				{ id = "created_by_me", label = "Created" },
			},
		}),
		ui.node("input", {
			key = "issue_search",
			text = iss.search.text,
			cursor = iss.search.cursor,
			anchor = iss.search.anchor,
			icon = "search",
			clear = true,
			keys = { "/" },
			placeholder = "Search issues (/)…",
			grow = 1,
		}),
		ui.button(if label_count > 0 then string.format("Labels (%d)", label_count) else "Labels", {
			key = "issue_labels_btn",
			variant = "default",
			keys = { "l" },
			title = "Filter by labels",
			actions = { click = "open_issue_labels" },
		}),
	}
	for _, b in ipairs(trail) do
		table.insert(toolbar_kids, b)
	end
	local toolbar = ui.node("row", { key = "issue_toolbar", gap = "sm", align = "center", wrap = true }, toolbar_kids)

	local main_children: { any } = { chrome[1], chrome[2], toolbar }

	if iss.loading and #iss.items == 0 and iss.error == nil then
		table.insert(
			main_children,
			ui.node("col", { key = "loading_box", align = "center", justify = "center", grow = 1 }, {
				ui.node("spinner", { key = "spin", style = "dots", label = "Loading issues…" }),
			})
		)
	elseif iss.error ~= nil then
		table.insert(
			main_children,
			ui.node("empty", {
				key = "issue_error",
				tone = "error",
				icon = "warn",
				title = "Could not load issues",
				text = tostring(iss.error),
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
			})
		)
	elseif #iss.items == 0 then
		local empty_actions: { any } = {
			ui.button("Reset Filters", {
				key = "reset_btn",
				actions = { click = "reset_filters" },
			}),
		}
		if state.context.kind == "project" then
			table.insert(
				empty_actions,
				ui.button("New Issue", {
					key = "empty_new_btn",
					variant = "primary",
					icon = "plus",
					actions = { click = "open_create_issue" },
				})
			)
		end
		table.insert(
			main_children,
			ui.node("empty", {
				key = "issue_empty",
				icon = "inbox",
				title = "No issues",
				text = "No issues match the current filter.",
				grow = 1,
			}, empty_actions)
		)
	else
		local show_project = state.context.kind ~= "project"
		local cols: { any } = {
			{ id = "mark", head = "", priority = 11 },
			{ id = "iid", head = "Issue", align = "end", mono = true, priority = 8 },
			{ id = "title", head = "Title", grow = 1, truncate = "end", priority = 10, sortable = true },
		}
		if show_project then
			table.insert(cols, { id = "project", head = "Project", truncate = "middle", priority = 5, sortable = true })
		end
		table.insert(cols, { id = "author", head = "Author", priority = 6 })
		table.insert(cols, { id = "assignee", head = "Assignee", truncate = "end", priority = 6 })
		table.insert(cols, { id = "labels", head = "Labels", truncate = "end", priority = 4 })
		table.insert(cols, { id = "status", head = "Status", priority = 7, sortable = true })
		table.insert(cols, { id = "notes", head = "Notes", align = "end", mono = true, priority = 3 })
		table.insert(
			cols,
			{ id = "updated", head = "Updated", align = "end", mono = true, priority = 9, sortable = true }
		)

		local rows = table.create(#iss.items)
		for i, it in iss.items do
			local author_name = if type(it.author) == "table"
				then ("@" .. tostring(it.author.username or it.author.name or ""))
				else "—"
			local status_cell = if it.state == "closed"
				then { text = "Closed", dot = "error" }
				else { text = "Open", dot = "success" }
			local row_key = state_mod.issue_key(it)
			local host = if type(state.host) == "string" then state.host else ""
			local pid = if type(it.project_id) == "number" then it.project_id else (state.context and state.context.project_id)
			local marked = type(pid) == "number"
				and iss.marks ~= nil
				and issue_marks.has(iss.marks, host, pid, it.iid)
			local mark_label = if marked then "■" else "□"
			local mark_title = if marked then "Marked" else "Mark"
			local cells: { [string]: any } = {
				mark = {
					button = {
						text = mark_label,
						act = "toggle_mark",
						variant = "quiet",
						title = mark_title,
					},
				},
				iid = "#" .. tostring(it.iid or ""),
				title = tostring(it.title or "(untitled)"),
				author = author_name,
				assignee = format_assignees_text(it.assignees),
				labels = format_labels_text(it.labels),
				status = status_cell,
				notes = tostring(it.user_notes_count or 0),
				updated = url.format_age(it.updated_at or it.created_at, now_unix),
			}
			if show_project then
				cells.project = url.extract_project_path(it) or ("#" .. tostring(it.project_id or ""))
			end
			local menu = { "Open Issue", "Open in agent", "Work with agent", "Copy URL", "Open in Browser" }
			if marked then
				table.insert(menu, 2, "Unmark")
			else
				table.insert(menu, 2, "Mark")
			end
			if mark_n >= 2 then
				table.insert(menu, 3, string.format("Swarm %d marked issues", mark_n))
			end
			rows[i] = {
				id = row_key,
				menu = menu,
				cells = cells,
			}
		end

		table.insert(
			main_children,
			ui.node("table", {
				key = "issue_table",
				selectable = true,
				selected = iss.selected_key,
				sort = iss.sort,
				cols = cols,
				rows = rows,
			})
		)

		if iss.total ~= nil then
			table.insert(
				main_children,
				ui.node("pager", {
					key = "issue_pager",
					variant = "range",
					page = iss.page,
					total = iss.total,
					size = 25,
					label = "issues",
					loading = iss.loading,
				})
			)
		else
			local has_prev = (iss.prev_page ~= nil) or (iss.page > 1)
			local has_next = (iss.next_page ~= nil)
			table.insert(
				main_children,
				ui.node("row", { key = "issue_pager", justify = "between", align = "center" }, {
					ui.text({ ui.span("Page " .. tostring(iss.page) .. " · " .. tostring(#iss.items) .. " shown", "muted") }),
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

	local dock = ui.col({
		ui.text(M.issues_footer_spans(state)),
	})

	return {
		main = ui.col(main_children),
		dock = dock,
	}
end

function M.render_detail(state: any, _cx: any): { main: any, dock: any }
	local ui = tern.ui
	local idet = state.issue_detail
	local now_unix = os.time()

	if idet == nil then
		return { main = ui.col({}), dock = ui.col({}) }
	end

	local issue = if idet.issue.status == "ok" then idet.issue.data else nil
	local has_url = type(issue) == "table" and type(issue.web_url) == "string" and issue.web_url ~= ""

	local nav = ui.node("row", { key = "issue_nav", gap = "sm", align = "center", wrap = true }, {
		ui.button("Back", {
			key = "back_btn",
			icon = "back",
			variant = "quiet",
			keys = { "esc" },
			actions = { click = "back" },
		}),
		ui.node("breadcrumb", {
			key = "crumb",
			grow = 1,
			items = {
				{ id = "host", label = idet.host, icon = "globe" },
				{ id = "project", label = idet.project_path, icon = "folder" },
				{ id = "issue", label = "#" .. tostring(idet.iid) },
			},
		}),
		ui.button("Refresh", {
			key = "refresh_btn",
			icon = "repeat",
			size = "sm",
			keys = { "r" },
			busy = idet.issue.status == "loading" or idet.issue.refreshing == true,
			actions = { click = "refresh" },
		}),
		ui.button("Copy URL", {
			key = "copy_url_btn",
			icon = "copy",
			size = "sm",
			variant = "quiet",
			keys = { "y" },
			disabled = not has_url,
			actions = { click = "copy_url" },
		}),
		ui.button("Open link", {
			key = "browser_btn",
			icon = "open",
			size = "sm",
			variant = "quiet",
			keys = { "shift", "b" },
			disabled = not has_url,
			actions = { click = "open_browser" },
		}),
	})

	local dock = ui.col({
		ui.text({
			ui.span("Esc", "key"),
			ui.span(" back · ", "muted"),
			ui.span("c", "key"),
			ui.span(" comment · ", "muted"),
			ui.span("⇧X", "key"),
			ui.span(" close/reopen · ", "muted"),
			ui.span("s", "key"),
			ui.span(" system notes · ", "muted"),
			ui.span("y", "key"),
			ui.span(" copy · ", "muted"),
			ui.span("⇧B", "key"),
			ui.span(" browser · ", "muted"),
			ui.span("r", "key"),
			ui.span(" refresh · ", "muted"),
			ui.span("t", "key"),
			ui.span(" work with agent", "muted"),
		}),
	})

	if idet.issue.status == "loading" or idet.issue.status == "idle" then
		return {
			main = ui.col({
				nav,
				ui.text({ ui.span("#" .. tostring(idet.iid) .. " · Loading…", "title") }),
				ui.node("col", { key = "loading_box", align = "center", justify = "center", grow = 1 }, {
					ui.node("spinner", { key = "spin", style = "dots", label = "Loading issue #" .. tostring(idet.iid) .. "…" }),
				}),
			}),
			dock = dock,
		}
	end

	if idet.issue.status == "error" or issue == nil then
		return {
			main = ui.col({
				nav,
				ui.node("empty", {
					key = "issue_err",
					tone = "error",
					icon = "warn",
					title = "Could not load #" .. tostring(idet.iid),
					text = tostring(idet.issue.error or "Unknown error"),
					grow = 1,
				}, {
					ui.button("Retry", { key = "retry", variant = "primary", icon = "repeat", actions = { click = "refresh" } }),
					ui.button("Back", { key = "back", icon = "back", actions = { click = "back" } }),
				}),
			}),
			dock = dock,
		}
	end

	local is_closed = issue.state == "closed"
	local author_txt = if type(issue.author) == "table"
		then ("@" .. tostring(issue.author.username or issue.author.name or "user"))
		else "unknown"
	local meta_children: { any } = {
		ui.node("badge", {
			key = "st_badge",
			text = if is_closed then "Closed" else "Open",
			tone = if is_closed then "error" else "success",
		}),
		ui.text({
			ui.span(author_txt, "strong"),
			ui.span(" · updated " .. url.format_age(issue.updated_at or issue.created_at, now_unix), "muted"),
		}),
	}
	local labels = if type(issue.labels) == "table" then issue.labels else {}
	for i = 1, math.min(#labels, 6) do
		if type(labels[i]) == "string" then
			table.insert(meta_children, ui.node("badge", { key = "lbl_" .. tostring(i), text = labels[i], tone = "neutral" }))
		end
	end

	local mut = state.mutating
	local action_bar = ui.node("row", { key = "issue_actions", gap = "xs", align = "center", wrap = true }, {
		ui.button("Open in agent", {
			key = "agent_open_btn",
			icon = "sparkle",
			keys = { "t" },
			actions = { click = "agent_open" },
		}),
		ui.button("Work with agent", {
			key = "agent_work_btn",
			icon = "sparkle",
			keys = { "shift", "t" },
			actions = { click = "agent_work" },
		}),
		ui.button("Comment", {
			key = "comment_btn",
			icon = "message",
			keys = { "c" },
			disabled = mut ~= nil,
			actions = { click = "open_comment" },
		}),
		ui.button(if is_closed then "Reopen" else "Close", {
			key = "close_btn",
			variant = if is_closed then "default" else "danger",
			icon = if is_closed then "repeat" else "x",
			keys = { "shift", "x" },
			busy = mut ~= nil and (mut.kind == "close_issue" or mut.kind == "reopen_issue"),
			disabled = mut ~= nil and mut.kind ~= "close_issue" and mut.kind ~= "reopen_issue",
			actions = { click = "open_close_reopen" },
		}),
	})

	local milestone_txt = if type(issue.milestone) == "table" and type(issue.milestone.title) == "string"
		then issue.milestone.title
		else "None"
	local labels_kv = if #labels > 0 then table.concat(labels, ", ") else "None"
	local summary_kv = ui.kv({
		{ "State", if is_closed then "Closed" else "Open" },
		{ "Author", author_txt },
		{ "Assignees", view_detail.safe_user_list(issue.assignees) },
		{ "Milestone", milestone_txt },
		{ "Labels", labels_kv },
	})
	summary_kv.p = summary_kv.p or {}
	summary_kv.p.key = "kv"

	local summary_card = ui.node("card", {
		key = "issue_summary",
		head = "Summary",
		icon = "info",
	}, { summary_kv })

	local desc_raw = tostring(issue.description or "")
	local desc_body: any
	if desc_raw == "" then
		desc_body = ui.text({ ui.span("No description provided.", "muted") })
		desc_body.p = desc_body.p or {}
		desc_body.p.key = "empty_desc"
	else
		desc_body = ui.md(url.strip_remote_images(desc_raw), { run = false })
		desc_body.p = desc_body.p or {}
		desc_body.p.key = "desc_md"
	end
	local desc_card = ui.node("card", {
		key = "desc_card",
		head = "Description",
		icon = "doc",
		collapsible = true,
	}, { desc_body })

	local disc_bar = ui.node("row", { key = "issue_disc_bar", gap = "sm", align = "center", wrap = true }, {
		ui.text({ ui.span("Discussions", "strong") }),
		ui.node("switch", {
			key = "sys_switch",
			variant = "compact",
			label = "System notes",
			on = idet.show_system_notes,
		}),
		ui.button("+ Comment", {
			key = "new_comment_btn",
			size = "sm",
			icon = "message",
			keys = { "c" },
			actions = { click = "open_comment" },
		}),
	})

	local children: { any } = {
		nav,
		ui.text({
			ui.span("#" .. tostring(idet.iid) .. " ", "mono muted"),
			ui.span(tostring(issue.title or "(untitled)"), "title"),
		}),
		ui.node("row", { key = "issue_meta", gap = "xs", align = "center", wrap = true }, meta_children),
		action_bar,
		summary_card,
		desc_card,
		disc_bar,
	}
	view_list.checkout_controls(state, children, 2)

	if idet.discussions.status == "loading" then
		table.insert(children, ui.node("spinner", { key = "disc_spin", style = "dots", label = "Loading discussions…" }))
	elseif idet.discussions.status == "error" then
		table.insert(
			children,
			ui.node("empty", {
				key = "disc_err",
				variant = "inline",
				frame = true,
				tone = "error",
				title = "Could not load discussions",
				text = tostring(idet.discussions.error or ""),
			}, {
				ui.button("Retry", { key = "retry", variant = "quiet", size = "sm", actions = { click = "refresh" } }),
			})
		)
	else
		local discs = if idet.discussions.status == "ok" and idet.discussions.data ~= nil
			then idet.discussions.data.items
			else {}
		local shown_count = 0
		local used_keys: { [string]: boolean } = {}
		for idx, disc in discs do
			local meta = state_mod.discussion_meta(disc)
			if not (meta.is_system and not idet.show_system_notes) then
				shown_count += 1
				local base_key = "disc_" .. view_detail.sanitize_key(disc.id or idx)
				local ckey = if used_keys[base_key] then (base_key .. "_" .. tostring(idx)) else base_key
				used_keys[ckey] = true
				if meta.is_system then
					table.insert(children, view_detail.render_system_note(ui, meta.first_note, ckey, idet.host, now_unix))
				else
					table.insert(
						children,
						view_detail.render_discussion_card(
							ui,
							disc,
							"main",
							ckey,
							now_unix,
							state.mutating,
							false,
							nil,
							false
						)
					)
				end
			end
		end

		if shown_count == 0 then
			table.insert(
				children,
				ui.node("empty", {
					key = "disc_empty",
					variant = "inline",
					frame = true,
					icon = "message",
					text = "No discussions yet.",
				})
			)
		end

		if idet.discussions.data ~= nil and idet.discussions.data.has_more == true then
			table.insert(
				children,
				ui.node("row", { key = "disc_more", role = "glab.section-notice" }, {
					ui.text({
						ui.span(
							"Showing " .. tostring(#discs) .. " discussions; more available in GitLab.",
							"muted"
						),
					}),
				})
			)
		end
	end

	return {
		main = ui.col(children),
		dock = dock,
	}
end

return M
