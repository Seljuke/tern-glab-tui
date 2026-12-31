--!strict
-- Native TSP modal overlays and drawers (comment, reply, inline_comment, merge, switcher, job_log, confirm, settings).

local diff = require("./diff")
local state_mod = require("./state")

local M = {}

local function render_comment_overlay(ui: any, state: any, ov: any): any
	local is_reply = ov.kind == "reply"
	local key = ov.kind
	local foot_id = "layer." .. key .. ".foot"
	local busy = state.mutating ~= nil
		and (
			state.mutating.kind == "comment"
			or state.mutating.kind == "reply"
			or state.mutating.kind == "issue_comment"
			or state.mutating.kind == "issue_reply"
		)
	local prefix = if ov.target_kind == "issue" then "#" else "!"

	return ui.node("overlay", {
		key = key,
		anchor = "center",
		size = "md",
		modal = true,
		icon = "message",
		head = if is_reply then "Reply to discussion" else ("New comment on " .. prefix .. tostring(ov.iid)),
		foot = foot_id,
		actions = { outside = "close_overlay" },
	}, {
		ui.node("editor", {
			key = "body",
			text = ov.field.text,
			cursor = ov.field.cursor,
			anchor = ov.field.anchor,
			maxLines = 10,
			variant = "field",
			placeholder = if is_reply
				then "Write a reply… (Ctrl+Enter / Cmd+Enter to post)"
				else "Write a Markdown comment… (Ctrl+Enter / Cmd+Enter to post)",
		}),
		ui.text({ ui.span("Esc keeps draft · Cancel discards · Ctrl+Enter / Cmd+Enter submits", "muted") }),
		ui.node("row", { key = "foot", gap = "sm", justify = "end" }, {
			ui.button("Cancel", {
				key = "cancel_btn",
				variant = "quiet",
				actions = { click = "discard_overlay" },
			}),
			ui.button(if is_reply then "Post Reply" else "Post Comment", {
				key = "submit_btn",
				variant = "primary",
				keys = { "cmd", "enter" },
				busy = busy,
				disabled = state.mutating ~= nil and not busy,
				actions = { click = "submit_overlay" },
			}),
		}),
	})
end

local function render_inline_comment_overlay(ui: any, state: any, ov: any): any
	local filtered = state_mod.filtered_inline_options(ov)
	local snippet = diff.context_snippet(ov.lines, ov.line_select.value or "", 2)
	local busy = state.mutating ~= nil and state.mutating.kind == "inline_comment"
	local short_sha = string.sub(tostring(ov.head_sha or ""), 1, 8)

	local body_children: { any } = {
		ui.node("select", {
			key = "line_select",
			variant = "field",
			search = true,
			label = "Line",
			value = ov.line_select.value,
			options = filtered,
			open = ov.line_select.open,
			active = ov.line_select.active,
			query = ov.line_select.query,
			cursor = ov.line_select.cursor,
			total = #ov.lines,
			placeholder = "Search diff lines…",
		}),
	}

	if snippet ~= "" then
		local snip_node = ui.code(snippet, nil, nil)
		snip_node.p = snip_node.p or {}
		snip_node.p.key = "snippet"
		table.insert(body_children, snip_node)
	end

	if ov.lines_truncated == true then
		table.insert(
			body_children,
			ui.text({ ui.span("Line list capped at 4000 lines.", "warning") })
		)
	end

	table.insert(
		body_children,
		ui.node("editor", {
			key = "body",
			text = ov.field.text,
			cursor = ov.field.cursor,
			anchor = ov.field.anchor,
			maxLines = 8,
			variant = "field",
			placeholder = "Write an inline diff comment… (Ctrl+Enter / Cmd+Enter to post)",
		})
	)

	table.insert(
		body_children,
		ui.text({
			ui.span("Pinned to diff v" .. tostring(ov.version_id or "?") .. " (" .. short_sha .. ") · Ctrl+L picks line", "muted"),
		})
	)

	table.insert(
		body_children,
		ui.node("row", { key = "foot", gap = "sm", justify = "end" }, {
			ui.button("Cancel", {
				key = "cancel_btn",
				variant = "quiet",
				actions = { click = "discard_overlay" },
			}),
			ui.button("Post Inline Comment", {
				key = "submit_btn",
				variant = "primary",
				keys = { "cmd", "enter" },
				busy = busy,
				disabled = state.mutating ~= nil and not busy,
				actions = { click = "submit_overlay" },
			}),
		})
	)

	return ui.node("overlay", {
		key = "inline_comment",
		side = "right",
		size = "lg",
		modal = true,
		icon = "diff",
		head = "Inline comment",
		meta = tostring(ov.new_path or ov.old_path or ""),
		foot = "layer.inline_comment.foot",
		actions = { outside = "close_overlay" },
	}, body_children)
end

local function render_merge_overlay(ui: any, state: any, ov: any): any
	local d = state.detail
	local mr = if d ~= nil and d.mr.status == "ok" then d.mr.data else nil
	local target_branch = if mr ~= nil then tostring(mr.target_branch or "main") else "target"
	local short_sha = string.sub(tostring(ov.reviewed_sha or ""), 1, 10)
	local busy = state.mutating ~= nil and state.mutating.kind == "merge"

	local auto_disabled: any = false
	local auto_hint = "Merge automatically once CI succeeds"
	if state.server_version == nil then
		auto_disabled = "Server version unknown; auto-merge disabled to avoid guessing API field."
		auto_hint = "Unavailable until GitLab /api/v4/version is known."
	elseif state.server_version.supports_auto_merge then
		auto_hint = "Uses auto_merge=true (GitLab " .. state.server_version.raw .. ")"
	else
		auto_hint = "Uses merge_when_pipeline_succeeds=true (GitLab " .. state.server_version.raw .. ")"
	end

	local children: { any } = {
		ui.text({
			ui.span("Merge !" .. tostring(ov.iid) .. " into ", ""),
			ui.span(target_branch, "mono strong"),
			ui.span(" at SHA ", "muted"),
			ui.span(if short_sha ~= "" then short_sha else "(none)", "mono"),
		}),
	}

	if type(ov.conflict_error) == "string" and ov.conflict_error ~= "" then
		table.insert(
			children,
			ui.node("empty", {
				key = "conflict",
				variant = "inline",
				frame = true,
				tone = "error",
				title = "Head SHA mismatch (409)",
				text = ov.conflict_error .. " Close this dialog and refresh before merging.",
			})
		)
	end

	table.insert(
		children,
		ui.node("switch", {
			key = "squash_sw",
			label = "Squash commits",
			hint = "Combine branch commits into one commit (s)",
			on = ov.squash == true,
		})
	)
	table.insert(
		children,
		ui.node("switch", {
			key = "delete_sw",
			label = "Delete source branch",
			hint = "Remove source branch after merge (d)",
			on = ov.delete_source_branch == true,
		})
	)
	table.insert(
		children,
		ui.node("switch", {
			key = "automerge_sw",
			label = "Auto-merge when pipeline succeeds",
			hint = auto_hint,
			on = ov.auto_merge == true and state.server_version ~= nil,
			disabled = auto_disabled,
		})
	)

	local submit_lbl = if ov.auto_merge == true and state.server_version ~= nil then "Set Auto-merge" else "Merge Now"
	table.insert(
		children,
		ui.node("row", { key = "foot", gap = "sm", justify = "end" }, {
			ui.button("Cancel", {
				key = "cancel_btn",
				variant = "quiet",
				keys = { "esc" },
				actions = { click = "close_overlay" },
			}),
			ui.button(submit_lbl, {
				key = "submit_btn",
				variant = "primary",
				icon = "merge",
				keys = { "enter" },
				busy = busy,
				disabled = (ov.conflict_error ~= nil) or (state.mutating ~= nil and not busy),
				actions = { click = "submit_overlay" },
			}),
		})
	)

	return ui.node("overlay", {
		key = "merge",
		anchor = "center",
		size = "md",
		modal = true,
		icon = "merge",
		head = "Merge !" .. tostring(ov.iid),
		foot = "layer.merge.foot",
		actions = { outside = "close_overlay" },
	}, children)
end

local function render_switcher_overlay(ui: any, state: any, ov: any): any
	local items = state_mod.get_switcher_items(state)
	local sel_idx = math.clamp(ov.selected_idx or 1, 1, math.max(1, #items))
	local item_nodes = table.create(#items)
	for i, it in items do
		item_nodes[i] = ui.node("item", {
			key = "sw" .. tostring(i),
			label = it.label,
			detail = it.detail,
			icon = it.icon,
		})
	end

	local selected_id = if #items > 0 then ("layer.switcher.items.sw" .. tostring(sel_idx)) else nil
	local children: { any } = {
		ui.button("", {
			key = "close_btn",
			icon = "x",
			size = "sm",
			variant = "quiet",
			title = "Close",
			actions = { click = "close_overlay" },
		}),
		ui.node("input", {
			key = "input",
			text = ov.field.text,
			cursor = ov.field.cursor,
			anchor = ov.field.anchor,
			icon = "search",
			clear = true,
			placeholder = "Search projects, groups, or all MRs…",
		}),
		ui.node("list", {
			key = "items",
			selected = selected_id,
			filter = ov.field.text,
			max = { lines = 12 },
			empty = if ov.searching then "Searching…" else "No matching repositories or groups.",
		}, item_nodes),
	}

	if type(ov.error) == "string" and ov.error ~= "" then
		table.insert(children, ui.text({ ui.span(ov.error, "warning") }))
	end

	return ui.node("overlay", {
		key = "switcher",
		anchor = "top",
		size = "md",
		modal = true,
		icon = "folder",
		head = "Switch Repository or Group",
		meta = state.host or "",
		["end"] = "layer.switcher.close_btn",
		actions = { outside = "close_overlay" },
	}, children)
end

local function render_labels_overlay(ui: any, state: any, ov: any): any
	local is_issue = ov.kind == "issue_labels"
	local key = if is_issue then "issue_labels" else "mr_labels"
	local items = if is_issue then state_mod.filtered_issue_labels(state) else state_mod.filtered_mr_labels(state)
	local sel_idx = math.clamp(math.floor(tonumber(ov.selected_idx) or 1), 1, math.max(1, #items))
	local is_selected = if is_issue then state_mod.is_issue_label_selected else state_mod.is_mr_label_selected
	local is_excluded = if is_issue then state_mod.is_issue_label_excluded else state_mod.is_mr_label_excluded
	local toggle_act = if is_issue then "toggle_issue_label" else "toggle_mr_label"
	local item_nodes = table.create(#items)
	for i, name in items do
		local prefix = if is_selected(state, name) then "[x] " elseif is_excluded(state, name) then "[-] " else "[ ] "
		item_nodes[i] = ui.node("item", {
			key = "l" .. tostring(i),
			label = prefix .. name,
			actions = { click = toggle_act .. "=" .. tostring(i) },
		})
	end

	local inc = 0
	local exc = 0
	if is_issue then
		local iss = state.issues
		if type(iss) == "table" then
			if type(iss.labels_filter) == "table" then
				inc = #iss.labels_filter
			end
			if type(iss.labels_excluded) == "table" then
				exc = #iss.labels_excluded
			end
		end
	else
		if type(state.labels_filter) == "table" then
			inc = #state.labels_filter
		end
		if type(state.labels_excluded) == "table" then
			exc = #state.labels_excluded
		end
	end

	local clear_act = if is_issue then "clear_issue_labels" else "clear_mr_labels"
	local not_act = if is_issue then "toggle_issue_label_not" else "toggle_mr_label_not"

	local children: { any } = {
		ui.node("input", {
			key = "input",
			text = ov.field.text,
			cursor = ov.field.cursor,
			anchor = ov.field.anchor,
			icon = "search",
			clear = true,
			placeholder = "Search labels… (:not to exclude)",
		}),
		ui.text({
			ui.span(
				string.format(
					"%d included · %d excluded · Up/Down move · Enter toggle · Shift+Enter :not · Esc unfocus/close",
					inc,
					exc
				),
				"muted"
			),
		}),
		ui.node("list", {
			key = "items",
			selected = if #items > 0 then ("layer." .. key .. ".items.l" .. tostring(sel_idx)) else nil,
			max = { lines = 12 },
			empty = if ov.field.text ~= "" then "No matching labels." else "No labels found.",
		}, item_nodes),
		ui.node("row", { key = "foot", gap = "sm", justify = "end" }, {
			ui.button("Clear labels", {
				key = "clear_labels_btn",
				variant = "quiet",
				actions = { click = clear_act },
			}),
			ui.button(":not", {
				key = "not_btn",
				variant = "quiet",
				title = "Exclude selected label (Shift+Enter)",
				actions = { click = not_act },
			}),
			ui.button("Done", {
				key = "done_btn",
				variant = "primary",
				actions = { click = "close_overlay" },
			}),
		}),
	}

	return ui.node("overlay", {
		key = key,
		anchor = "top",
		size = "md",
		modal = true,
		icon = "sliders",
		head = "Filter by Labels",
		meta = state.host or "",
		foot = "layer." .. key .. ".foot",
		actions = { outside = "close_overlay" },
	}, children)
end

local function render_mr_filters_overlay(ui: any, state: any, ov: any): any
	local fields = if type(ov.fields) == "table" then ov.fields else {}
	local children: { any } = {}
	local function add_field(key: string, label: string, placeholder: string)
		local f = fields[key]
		local field = if type(f) == "table" then f else state_mod.new_field("")
		table.insert(children, ui.text({ ui.span(label, "strong") }))
		table.insert(
			children,
			ui.node("input", {
				key = key,
				text = field.text,
				cursor = field.cursor,
				anchor = field.anchor,
				placeholder = placeholder,
			})
		)
	end
	add_field("author", "Author", "username or :not username")
	add_field("assignee", "Assignee", "username or :not username")
	add_field("reviewer", "Reviewer", "username or :not username")
	add_field("milestone", "Milestone", "title or :not title")
	add_field("source_branch", "Source branch", "source branch")
	add_field("target_branch", "Target branch", "target branch")
	table.insert(children, ui.text({ ui.span("Draft", "strong") }))
	table.insert(
		children,
		ui.node("tabs", {
			key = "draft",
			variant = "segmented",
			active = ov.draft,
			items = {
				{ id = "any", label = "Any" },
				{ id = "draft", label = "Draft" },
				{ id = "ready", label = "Ready" },
			},
		})
	)
	table.insert(
		children,
		ui.text({
			ui.span(
				"Prefix Author, Assignee, Reviewer or Milestone with :not to exclude · Tab switches field · Ctrl+Enter / Cmd+Enter applies",
				"muted"
			),
		})
	)
	table.insert(
		children,
		ui.node("row", { key = "foot", gap = "sm", justify = "end" }, {
			ui.button("Clear", {
				key = "clear_filters_btn",
				variant = "quiet",
				actions = { click = "clear_mr_filters_overlay" },
			}),
			ui.button("Cancel", {
				key = "cancel_btn",
				variant = "quiet",
				keys = { "esc" },
				actions = { click = "close_overlay" },
			}),
			ui.button("Apply", {
				key = "submit_btn",
				variant = "primary",
				keys = { "cmd", "enter" },
				actions = { click = "submit_overlay" },
			}),
		})
	)
	return ui.node("overlay", {
		key = "mr_filters",
		anchor = "center",
		size = "md",
		modal = true,
		icon = "sliders",
		head = "Filter Merge Requests",
		meta = state.host or "",
		foot = "layer.mr_filters.foot",
		actions = { outside = "close_overlay" },
	}, children)
end

local function render_job_log_overlay(ui: any, state: any, ov: any): any
	local meta_parts: { string } = {}
	if type(ov.job_stage) == "string" and ov.job_stage ~= "" then
		table.insert(meta_parts, ov.job_stage)
	end
	if type(ov.job_status) == "string" and ov.job_status ~= "" then
		table.insert(meta_parts, ov.job_status)
	end

	local end_buttons: { any } = {
		ui.button("Refresh", {
			key = "refresh_btn",
			size = "sm",
			variant = "quiet",
			icon = "repeat",
			keys = { "r" },
			busy = ov.loading == true,
			actions = { click = "refresh_job_log" },
		}),
	}
	if ov.job_status == "manual" then
		table.insert(
			end_buttons,
			ui.button("Play", {
				key = "play_btn",
				size = "sm",
				variant = "primary",
				icon = "play",
				keys = { "p" },
				busy = state.mutating ~= nil and state.mutating.kind == "play_job",
				disabled = state.mutating ~= nil,
				actions = { click = "play_log_job" },
			})
		)
	end
	table.insert(
		end_buttons,
		ui.button("Retry", {
			key = "retry_btn",
			size = "sm",
			variant = "quiet",
			icon = "play",
			disabled = state.mutating ~= nil,
			actions = { click = "retry_log_job" },
		})
	)
	table.insert(
		end_buttons,
		ui.button("Cancel", {
			key = "cancel_btn",
			size = "sm",
			variant = "quiet",
			icon = "stop",
			disabled = state.mutating ~= nil,
			actions = { click = "cancel_log_job" },
		})
	)
	table.insert(
		end_buttons,
		ui.button("Copy", {
			key = "copy_btn",
			size = "sm",
			variant = "quiet",
			icon = "copy",
			keys = { "y" },
			disabled = (ov.text == nil or ov.text == ""),
			actions = { click = "copy_log" },
		})
	)
	table.insert(
		end_buttons,
		ui.button("", {
			key = "close_btn",
			size = "sm",
			variant = "quiet",
			icon = "x",
			title = "Close (Esc)",
			actions = { click = "close_overlay" },
		})
	)
	local end_row = ui.node("row", { key = "end", gap = "xs", align = "center" }, end_buttons)

	local children: { any } = { end_row }

	if ov.truncated == true then
		table.insert(
			children,
			ui.node("row", { key = "trunc_banner", role = "glab.section-notice" }, {
				ui.text({
					ui.span(
						string.format(
							"Showing last 512 KiB of %.2f MiB streamed job trace.",
							(ov.total_bytes or 0) / (1024 * 1024)
						),
						"warning"
					),
				}),
			})
		)
	end

	if ov.loading == true then
		table.insert(children, ui.node("spinner", { key = "spin", style = "dots", label = "Streaming job log…" }))
	elseif ov.error ~= nil then
		table.insert(
			children,
			ui.node("empty", {
				key = "err",
				variant = "inline",
				frame = true,
				tone = "error",
				title = "Could not load job log",
				text = tostring(ov.error),
			})
		)
	elseif ov.not_found == true then
		table.insert(
			children,
			ui.node("empty", {
				key = "not_found",
				variant = "inline",
				frame = true,
				icon = "terminal",
				title = "No job trace yet",
				text = "GitLab returned 404 for this job's log.",
			})
		)
	else
		table.insert(
			children,
			ui.node("ansi", {
				key = "trace",
				text = tostring(ov.text or ""),
				follow = true,
				max = { h = "24lines" },
			})
		)
	end

	return ui.node("overlay", {
		key = "job_log",
		side = "bottom",
		size = 0.65,
		modal = true,
		icon = "terminal",
		head = tostring(ov.job_name or "Job Log"),
		meta = table.concat(meta_parts, " · "),
		["end"] = "layer.job_log.end",
		actions = { outside = "close_overlay" },
	}, children)
end

local function render_confirm_overlay(ui: any, state: any, ov: any): any
	local busy = state.mutating ~= nil
	return ui.node("overlay", {
		key = "confirm",
		anchor = "center",
		size = "sm",
		modal = true,
		icon = if ov.danger then "warn" else "info",
		head = tostring(ov.title or "Confirm action"),
		foot = "layer.confirm.foot",
		actions = { outside = "close_overlay" },
	}, {
		ui.text({ ui.span(tostring(ov.message or ""), "muted") }),
		ui.node("row", { key = "foot", gap = "sm", justify = "end" }, {
			ui.button("Cancel", {
				key = "cancel_btn",
				variant = "quiet",
				keys = { "esc" },
				actions = { click = "close_overlay" },
			}),
			ui.button(tostring(ov.confirm_label or "Confirm"), {
				key = "submit_btn",
				variant = if ov.danger then "danger" else "primary",
				keys = { "enter" },
				busy = busy,
				actions = { click = "submit_overlay" },
			}),
		}),
	})
end

local function render_run_pipeline_overlay(ui: any, state: any, ov: any): any
	local busy = state.mutating ~= nil and state.mutating.kind == "create_pipeline"
	return ui.node("overlay", {
		key = "run_pipeline",
		anchor = "center",
		size = "md",
		modal = true,
		icon = "play",
		head = "Run Pipeline",
		meta = tostring(ov.project_path or ""),
		foot = "layer.run_pipeline.foot",
		actions = { outside = "close_overlay" },
	}, {
		ui.text({ ui.span("Branch or tag ref", "strong") }),
		ui.node("input", {
			key = "ref_input",
			text = ov.ref_field.text,
			cursor = ov.ref_field.cursor,
			anchor = ov.ref_field.anchor,
			icon = "branch",
			placeholder = "main",
		}),
		ui.text({ ui.span("Variables (optional)", "strong") }),
		ui.node("editor", {
			key = "vars_body",
			text = ov.vars_field.text,
			cursor = ov.vars_field.cursor,
			anchor = ov.vars_field.anchor,
			maxLines = 8,
			variant = "field",
			placeholder = "Optional variables, one per line:\nKEY=VALUE",
		}),
		ui.text({ ui.span("Tab switches field · Ctrl+Enter / Cmd+Enter runs pipeline", "muted") }),
		ui.node("row", { key = "foot", gap = "sm", justify = "end" }, {
			ui.button("Cancel", {
				key = "cancel_btn",
				variant = "quiet",
				keys = { "esc" },
				actions = { click = "close_overlay" },
			}),
			ui.button("Run Pipeline", {
				key = "submit_btn",
				variant = "primary",
				icon = "play",
				keys = { "cmd", "enter" },
				busy = busy,
				disabled = state.mutating ~= nil and not busy,
				actions = { click = "submit_overlay" },
			}),
		}),
	})
end

local function render_create_issue_overlay(ui: any, state: any, ov: any): any
	local busy = state.mutating ~= nil and state.mutating.kind == "create_issue"
	return ui.node("overlay", {
		key = "create_issue",
		anchor = "center",
		size = "md",
		modal = true,
		icon = "plus",
		head = "New Issue",
		meta = tostring(ov.project_path or ""),
		foot = "layer.create_issue.foot",
		actions = { outside = "close_overlay" },
	}, {
		ui.text({ ui.span("Title", "strong") }),
		ui.node("input", {
			key = "title_input",
			text = ov.title_field.text,
			cursor = ov.title_field.cursor,
			anchor = ov.title_field.anchor,
			placeholder = "Issue title…",
		}),
		ui.text({ ui.span("Labels (comma-separated, optional)", "strong") }),
		ui.node("input", {
			key = "labels_input",
			text = ov.labels_field.text,
			cursor = ov.labels_field.cursor,
			anchor = ov.labels_field.anchor,
			placeholder = "bug, ui",
		}),
		ui.text({ ui.span("Description (Markdown, optional)", "strong") }),
		ui.node("editor", {
			key = "body",
			text = ov.body_field.text,
			cursor = ov.body_field.cursor,
			anchor = ov.body_field.anchor,
			maxLines = 10,
			variant = "field",
			placeholder = "Describe the issue… (Ctrl+Enter / Cmd+Enter to create)",
		}),
		ui.text({ ui.span("Tab switches field · Ctrl+Enter / Cmd+Enter creates issue", "muted") }),
		ui.node("row", { key = "foot", gap = "sm", justify = "end" }, {
			ui.button("Cancel", {
				key = "cancel_btn",
				variant = "quiet",
				keys = { "esc" },
				actions = { click = "close_overlay" },
			}),
			ui.button("Create Issue", {
				key = "submit_btn",
				variant = "primary",
				icon = "plus",
				keys = { "cmd", "enter" },
				busy = busy,
				disabled = state.mutating ~= nil and not busy,
				actions = { click = "submit_overlay" },
			}),
		}),
	})
end

local function render_settings_overlay(ui: any, state: any, ov: any): any
	local host_opts = {}
	for _, h in state.trusted_hosts do
		table.insert(host_opts, { value = h, label = h })
	end

	local children: { any } = {}
	if #host_opts > 0 then
		table.insert(
			children,
			ui.node("select", {
				key = "host_select",
				variant = "field",
				label = "GitLab host",
				value = ov.host_select.value,
				options = host_opts,
				open = ov.host_select.open,
				active = ov.host_select.active,
			})
		)
	else
		table.insert(
			children,
			ui.node("empty", {
				key = "no_hosts",
				variant = "inline",
				frame = true,
				tone = "warning",
				title = "No configured glab hosts",
				text = "Run: glab auth login --hostname <host>",
			})
		)
	end

	table.insert(
		children,
		ui.node("select", {
			key = "diff_mode_select",
			variant = "field",
			label = "Diff layout",
			value = ov.diff_mode_select.value,
			options = {
				{ value = "auto", label = "Auto (follow Tern)" },
				{ value = "unified", label = "Unified" },
				{ value = "split", label = "Split" },
			},
			open = ov.diff_mode_select.open,
			active = ov.diff_mode_select.active,
		})
	)

	table.insert(
		children,
		ui.node("switch", {
			key = "diff_wrap_sw",
			label = "Wrap diff lines",
			hint = "Soft-wrap long diff lines instead of horizontal scroll",
			on = ov.diff_wrap == true,
		})
	)

	table.insert(
		children,
		ui.node("switch", {
			key = "sys_notes_sw",
			label = "Show system notes by default",
			hint = "Include GitLab activity notes in MR Overview discussions",
			on = ov.show_system_notes == true,
		})
	)

	table.insert(
		children,
		ui.node("select", {
			key = "refresh_select",
			variant = "field",
			label = "Auto-refresh",
			value = ov.refresh_select.value,
			options = {
				{ value = "0", label = "Off" },
				{ value = "60", label = "Every 60s" },
				{ value = "120", label = "Every 2m" },
				{ value = "300", label = "Every 5m" },
			},
			open = ov.refresh_select.open,
			active = ov.refresh_select.active,
		})
	)

	local ver_txt = if state.server_version ~= nil then state.server_version.raw else "unknown"
	table.insert(
		children,
		ui.text({
			ui.span("Auth: " .. tostring(state.auth_source or "glab") .. " · Server: " .. ver_txt, "muted"),
		})
	)

	table.insert(
		children,
		ui.node("row", { key = "foot", gap = "sm", justify = "end" }, {
			ui.button("Cancel", {
				key = "cancel_btn",
				variant = "quiet",
				keys = { "esc" },
				actions = { click = "close_overlay" },
			}),
			ui.button("Save Settings", {
				key = "submit_btn",
				variant = "primary",
				keys = { "enter" },
				actions = { click = "submit_overlay" },
			}),
		})
	)

	return ui.node("overlay", {
		key = "settings",
		anchor = "center",
		size = "md",
		modal = true,
		icon = "sliders",
		head = "GitLab Settings",
		foot = "layer.settings.foot",
		actions = { outside = "close_overlay" },
	}, children)
end

function M.render(state: any): any?
	local ov = state.overlay
	if ov == nil then
		return nil
	end
	local ui = tern.ui
	local node: any = nil
	if ov.kind == "comment" or ov.kind == "reply" then
		node = render_comment_overlay(ui, state, ov)
	elseif ov.kind == "inline_comment" then
		node = render_inline_comment_overlay(ui, state, ov)
	elseif ov.kind == "merge" then
		node = render_merge_overlay(ui, state, ov)
	elseif ov.kind == "switcher" then
		node = render_switcher_overlay(ui, state, ov)
	elseif ov.kind == "issue_labels" or ov.kind == "mr_labels" then
		node = render_labels_overlay(ui, state, ov)
	elseif ov.kind == "mr_filters" then
		node = render_mr_filters_overlay(ui, state, ov)
	elseif ov.kind == "job_log" then
		node = render_job_log_overlay(ui, state, ov)
	elseif ov.kind == "confirm" then
		node = render_confirm_overlay(ui, state, ov)
	elseif ov.kind == "run_pipeline" then
		node = render_run_pipeline_overlay(ui, state, ov)
	elseif ov.kind == "create_issue" then
		node = render_create_issue_overlay(ui, state, ov)
	elseif ov.kind == "settings" then
		node = render_settings_overlay(ui, state, ov)
	end
	if node == nil then
		return nil
	end
	return ui.col({ node })
end

return M
