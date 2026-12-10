--!strict
-- Native TSP views for Repo-Level Pipelines (list and detail).

local state_mod = require("./state")
local url = require("./url")
local view_list = require("./view_list")

local M = {}

local SOURCE_OPTIONS = {
	{ value = "all", label = "All sources" },
	{ value = "push", label = "Push" },
	{ value = "merge_request_event", label = "Merge request" },
	{ value = "schedule", label = "Schedule" },
	{ value = "web", label = "Web" },
	{ value = "trigger", label = "Trigger" },
	{ value = "api", label = "API" },
}

function M.render_list(state: any, _cx: any): { main: any, dock: any }
	local ui = tern.ui
	local rp = state.repo_pipelines
	local now_unix = os.time()
	local chrome = view_list.render_chrome(state, { title = "GitLab", busy = rp.loading })
	local main_children: { any } = { chrome[1], chrome[2] }

	if state.context.kind ~= "project" then
		table.insert(
			main_children,
			ui.node("empty", {
				key = "pipe_need_project",
				icon = "activity",
				title = "Select a project for pipelines",
				text = "GitLab CI pipelines are scoped to a single project.",
				grow = 1,
			}, {
				ui.button("Switch Repo", {
					key = "switch_btn",
					variant = "primary",
					icon = "folder",
					keys = { "g" },
					actions = { click = "open_switcher" },
				}),
			})
		)
	else
		local toolbar = ui.node("row", { key = "pipe_toolbar", gap = "sm", align = "center", wrap = true }, {
			ui.node("tabs", {
				key = "pipe_status_tabs",
				variant = "segmented",
				active = rp.status_filter,
				items = {
					{ id = "all", label = "All" },
					{ id = "running", label = "Running" },
					{ id = "success", label = "Passed" },
					{ id = "failed", label = "Failed" },
					{ id = "manual", label = "Manual" },
				},
			}),
			ui.node("select", {
				key = "pipe_source_select",
				variant = "field",
				size = "sm",
				label = "Source",
				value = rp.source_select.value or "all",
				options = SOURCE_OPTIONS,
				open = rp.source_select.open,
				active = rp.source_select.active or rp.source_select.value or "all",
			}),
			ui.node("input", {
				key = "pipe_ref_input",
				text = rp.ref_field.text,
				cursor = rp.ref_field.cursor,
				anchor = rp.ref_field.anchor,
				icon = "branch",
				clear = true,
				keys = { "/" },
				placeholder = "Filter ref (/)…",
				grow = 1,
			}),
			ui.button("Run Pipeline", {
				key = "run_pipe_btn",
				variant = "primary",
				icon = "play",
				keys = { "n" },
				actions = { click = "open_run_pipeline" },
			}),
		})
		table.insert(main_children, toolbar)

		if rp.loading and #rp.items == 0 and rp.error == nil then
			table.insert(
				main_children,
				ui.node("col", { key = "loading_box", align = "center", justify = "center", grow = 1 }, {
					ui.node("spinner", { key = "spin", style = "dots", label = "Loading pipelines…" }),
				})
			)
		elseif rp.error ~= nil then
			table.insert(
				main_children,
				ui.node("empty", {
					key = "pipe_error",
					tone = "error",
					icon = "warn",
					title = "Could not load pipelines",
					text = tostring(rp.error),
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
		elseif #rp.items == 0 then
			table.insert(
				main_children,
				ui.node("empty", {
					key = "pipe_empty",
					icon = "activity",
					title = "No pipelines",
					text = "No CI pipelines match the current filter.",
					grow = 1,
				}, {
					ui.button("Reset Filters", {
						key = "reset_btn",
						actions = { click = "reset_filters" },
					}),
					ui.button("Run Pipeline", {
						key = "empty_run_btn",
						variant = "primary",
						icon = "play",
						actions = { click = "open_run_pipeline" },
					}),
				})
			)
		else
			local rows = table.create(#rp.items)
			for i, p in rp.items do
				local tone, lbl = view_list.pipeline_dot(p.status)
				rows[i] = {
					id = tostring(p.id),
					menu = { "Open Pipeline", "Retry pipeline", "Cancel pipeline", "Copy URL", "Open in Browser" },
					cells = {
						id = "#" .. tostring(p.id or ""),
						status = { text = lbl, dot = tone },
						ref = tostring(p.ref or ""),
						sha = string.sub(tostring(p.sha or ""), 1, 8),
						source = tostring(p.source or "—"),
						updated = url.format_age(p.updated_at or p.created_at, now_unix),
					},
				}
			end

			table.insert(
				main_children,
				ui.node("table", {
					key = "pipe_table",
					selectable = true,
					selected = if rp.selected_id ~= nil then tostring(rp.selected_id) else nil,
					cols = {
						{ id = "id", head = "Pipeline", align = "end", mono = true, priority = 9 },
						{ id = "status", head = "Status", priority = 10 },
						{ id = "ref", head = "Ref", mono = true, grow = 1, truncate = "middle", priority = 8 },
						{ id = "sha", head = "SHA", mono = true, priority = 5 },
						{ id = "source", head = "Source", priority = 6 },
						{ id = "updated", head = "Updated", align = "end", mono = true, priority = 7 },
					},
					rows = rows,
				})
			)

			if rp.total ~= nil then
				table.insert(
					main_children,
					ui.node("pager", {
						key = "pipe_pager",
						variant = "range",
						page = rp.page,
						total = rp.total,
						size = 25,
						label = "pipelines",
						loading = rp.loading,
					})
				)
			else
				local has_prev = (rp.prev_page ~= nil) or (rp.page > 1)
				local has_next = (rp.next_page ~= nil)
				table.insert(
					main_children,
					ui.node("row", { key = "pipe_pager", justify = "between", align = "center" }, {
						ui.text({ ui.span("Page " .. tostring(rp.page) .. " · " .. tostring(#rp.items) .. " shown", "muted") }),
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
	end

	local dock = ui.col({
		ui.text({
			ui.span("Tab", "key"),
			ui.span(" section · ", "muted"),
			ui.span("j/k", "key"),
			ui.span(" move · ", "muted"),
			ui.span("Enter", "key"),
			ui.span(" open · ", "muted"),
			ui.span("n", "key"),
			ui.span(" run · ", "muted"),
			ui.span("/", "key"),
			ui.span(" ref · ", "muted"),
			ui.span("1-5", "key"),
			ui.span(" status · ", "muted"),
			ui.span("g", "key"),
			ui.span(" switch repo · ", "muted"),
			ui.span("[/]", "key"),
			ui.span(" page · ", "muted"),
			ui.span("r", "key"),
			ui.span(" refresh", "muted"),
		}),
	})

	return {
		main = ui.col(main_children),
		dock = dock,
	}
end

function M.render_detail(state: any, _cx: any): { main: any, dock: any }
	local ui = tern.ui
	local pd = state.pipeline_detail
	local now_unix = os.time()

	if pd == nil then
		return { main = ui.col({}), dock = ui.col({}) }
	end

	local pipe = if pd.pipeline.status == "ok" then pd.pipeline.data else nil
	local has_url = type(pipe) == "table" and type(pipe.web_url) == "string" and pipe.web_url ~= ""

	local nav = ui.node("row", { key = "pipe_nav", gap = "sm", align = "center", wrap = true }, {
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
				{ id = "host", label = pd.host, icon = "globe" },
				{ id = "project", label = pd.project_path, icon = "folder" },
				{ id = "pipeline", label = "#" .. tostring(pd.pipeline_id) },
			},
		}),
		ui.button("Refresh", {
			key = "refresh_btn",
			icon = "repeat",
			size = "sm",
			keys = { "r" },
			busy = pd.pipeline.status == "loading" or pd.pipeline.refreshing == true,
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
			ui.span("j/k", "key"),
			ui.span(" select job · ", "muted"),
			ui.span("Enter/l", "key"),
			ui.span(" log · ", "muted"),
			ui.span("p", "key"),
			ui.span(" play manual · ", "muted"),
			ui.span("⇧R", "key"),
			ui.span(" retry · ", "muted"),
			ui.span("⇧X", "key"),
			ui.span(" cancel · ", "muted"),
			ui.span("y", "key"),
			ui.span(" copy · ", "muted"),
			ui.span("r", "key"),
			ui.span(" refresh", "muted"),
		}),
	})

	if pd.pipeline.status == "loading" or pd.pipeline.status == "idle" then
		return {
			main = ui.col({
				nav,
				ui.text({ ui.span("Pipeline #" .. tostring(pd.pipeline_id) .. " · Loading…", "title") }),
				ui.node("col", { key = "loading_box", align = "center", justify = "center", grow = 1 }, {
					ui.node("spinner", { key = "spin", style = "dots", label = "Loading pipeline #" .. tostring(pd.pipeline_id) .. "…" }),
				}),
			}),
			dock = dock,
		}
	end

	if pd.pipeline.status == "error" or pipe == nil then
		return {
			main = ui.col({
				nav,
				ui.node("empty", {
					key = "pipe_err",
					tone = "error",
					icon = "warn",
					title = "Could not load pipeline #" .. tostring(pd.pipeline_id),
					text = tostring(pd.pipeline.error or "Unknown error"),
					grow = 1,
				}, {
					ui.button("Retry", { key = "retry", variant = "primary", icon = "repeat", actions = { click = "refresh" } }),
					ui.button("Back", { key = "back", icon = "back", actions = { click = "back" } }),
				}),
			}),
			dock = dock,
		}
	end

	local tone, status_lbl = view_list.pipeline_dot(pipe.status)
	local mut = state.mutating
	local cancelable = state_mod.is_pipeline_cancelable(pipe.status)

	local meta_row = ui.node("row", { key = "pipe_meta", gap = "xs", align = "center", wrap = true }, {
		ui.node("badge", { key = "st_badge", text = status_lbl, tone = tone }),
		ui.text({
			ui.span(tostring(pipe.ref or ""), "mono strong"),
			ui.span(" · " .. string.sub(tostring(pipe.sha or ""), 1, 8), "mono muted"),
			ui.span(" · updated " .. url.format_age(pipe.updated_at or pipe.created_at, now_unix), "muted"),
		}),
	})

	local action_bar = ui.node("row", { key = "pipe_actions", gap = "xs", align = "center", wrap = true }, {
		ui.button("Retry Pipeline", {
			key = "retry_pipe_btn",
			icon = "repeat",
			keys = { "shift", "r" },
			busy = mut ~= nil and mut.kind == "retry_pipeline",
			disabled = mut ~= nil and mut.kind ~= "retry_pipeline",
			actions = { click = "retry_pipeline" },
		}),
		ui.button("Cancel Pipeline", {
			key = "cancel_pipe_btn",
			variant = "danger",
			icon = "stop",
			keys = { "shift", "x" },
			busy = mut ~= nil and mut.kind == "cancel_pipeline",
			disabled = if not cancelable
				then "Pipeline is not running"
				elseif mut ~= nil and mut.kind ~= "cancel_pipeline" then true
				else false,
			actions = { click = "open_cancel_pipeline" },
		}),
	})

	local triggered_by = if type(pipe.user) == "table" and type(pipe.user.username) == "string"
		then ("@" .. pipe.user.username)
		else "—"
	local summary_kv = ui.kv({
		{ "Status", { ui.span(status_lbl, tone) } },
		{ "Ref", { ui.span(tostring(pipe.ref or "—"), "mono") } },
		{ "SHA", { ui.span(string.sub(tostring(pipe.sha or "—"), 1, 12), "mono") } },
		{ "Source", tostring(pipe.source or "—") },
		{ "Triggered by", triggered_by },
		{ "Duration", url.format_duration(pipe.duration) },
		{ "Updated", url.format_age(pipe.updated_at or pipe.created_at, now_unix) },
	})
	summary_kv.p = summary_kv.p or {}
	summary_kv.p.key = "kv"

	local summary_card = ui.node("card", {
		key = "pipe_summary",
		head = "Summary",
		icon = "activity",
	}, { summary_kv })

	local children: { any } = {
		nav,
		ui.text({
			ui.span("Pipeline ", "muted"),
			ui.span("#" .. tostring(pd.pipeline_id), "mono title"),
		}),
		meta_row,
		action_bar,
		summary_card,
	}

	if pd.jobs.status == "loading" or pd.jobs.status == "idle" then
		table.insert(children, ui.node("spinner", { key = "jobs_spin", style = "dots", label = "Loading jobs…" }))
	elseif pd.jobs.status == "error" then
		table.insert(
			children,
			ui.node("empty", {
				key = "jobs_err",
				variant = "inline",
				frame = true,
				tone = "error",
				title = "Could not load jobs",
				text = tostring(pd.jobs.error or ""),
			}, {
				ui.button("Retry", { key = "retry", variant = "quiet", size = "sm", actions = { click = "refresh" } }),
			})
		)
	else
		local jobs = state_mod.ordered_jobs(pd.jobs.data and pd.jobs.data.items)
		local rows = table.create(#jobs)
		for i, j in jobs do
			local st = tostring(j.status or "")
			local jtone, _ = view_list.pipeline_dot(st)
			local action_cell: any = if st == "manual"
				then { button = { text = "Play", act = "play_job", icon = "play", variant = "primary" } }
				else { button = { text = "Log", act = "view_log", icon = "terminal" } }
			rows[i] = {
				id = tostring(j.id),
				menu = { "View log", "Play job", "Retry job", "Cancel job" },
				cells = {
					stage = tostring(j.stage or ""),
					name = tostring(j.name or ""),
					status = { text = st, dot = jtone },
					duration = url.format_duration(j.duration),
					action = action_cell,
				},
			}
		end

		table.insert(
			children,
			ui.node("table", {
				key = "pipe_jobs_table",
				selectable = true,
				selected = if pd.selected_job_id ~= nil then tostring(pd.selected_job_id) else nil,
				empty = "No jobs in this pipeline.",
				cols = {
					{ id = "stage", head = "Stage", priority = 6 },
					{ id = "name", head = "Job", grow = 1, truncate = "end", priority = 10 },
					{ id = "status", head = "Status", priority = 8 },
					{ id = "duration", head = "Duration", align = "end", mono = true, priority = 7 },
					{ id = "action", head = "", align = "end", priority = 9 },
				},
				rows = rows,
			})
		)

		if pd.jobs.data ~= nil and pd.jobs.data.has_more == true then
			table.insert(
				children,
				ui.node("row", { key = "jobs_more", role = "glab.section-notice" }, {
					ui.text({ ui.span("Showing first " .. tostring(#jobs) .. " jobs; more available in GitLab.", "muted") }),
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
