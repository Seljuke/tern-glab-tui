--!strict
-- Native TSP view for the MR Detail screen (Overview, Changes, Commits, Pipelines).

local diff = require("./diff")
local state_mod = require("./state")
local view_list = require("./view_list")
local url = require("./url")

local M = {}

local MAX_ALL_FILES_COUNT = 100
local MAX_ALL_FILES_BYTES = 524288 -- 512 KiB cumulative rendered diff bytes cap

function M.sanitize_key(raw: any): string
	local s = tostring(raw or "item")
	return (string.gsub(s, "[^A-Za-z0-9_%-]", "_"))
end
local sanitize_key = M.sanitize_key

local function pipeline_status_tone(status: string?): string
	if status == "success" then
		return "success"
	elseif status == "failed" then
		return "error"
	elseif status == "running" then
		return "info"
	elseif status == "pending" or status == "created" or status == "waiting_for_resource" then
		return "warning"
	elseif status == "manual" then
		return "accent"
	end
	return "muted"
end

function M.safe_user_list(users: any): string
	if type(users) ~= "table" or #users == 0 then
		return "None"
	end
	local names: { string } = {}
	for i = 1, #users do
		local u = users[i]
		if type(u) == "table" then
			local n = u.username or u.name
			if type(n) == "string" and n ~= "" then
				table.insert(names, "@" .. n)
			end
		end
	end
	if #names == 0 then
		return "None"
	end
	return table.concat(names, ", ")
end
local safe_user_list = M.safe_user_list

local function is_binary_diff(file: any): boolean
	if type(file) ~= "table" then
		return false
	end
	local d = file.diff
	if type(d) ~= "string" then
		return false
	end
	return string.find(d, "Binary files ", 1, true) ~= nil or string.find(d, "GIT binary patch", 1, true) ~= nil
end

function M.render_discussion_card(
	ui: any,
	disc: any,
	parent_id: string,
	card_key: string,
	now_unix: number,
	mutating: any,
	show_jump_badge: boolean,
	role_override: string?,
	allow_resolve: boolean?
): any
	local meta = state_mod.discussion_meta(disc)
	local notes = if type(disc.notes) == "table" then disc.notes else {}
	local first = meta.first_note
	local card_id = parent_id .. "." .. card_key

	local author_name = if type(first) == "table" and type(first.author) == "table"
		then ("@" .. tostring(first.author.username or first.author.name or "user"))
		else "Discussion"
	local age = if type(first) == "table" then url.format_age(first.created_at, now_unix) else ""

	local head_spans: { any } = { ui.span(author_name, "strong") }
	if meta.is_inline and meta.position ~= nil then
		local ln = meta.position.new_line or meta.position.old_line
		local tag_txt = if meta.position.new_line ~= nil
			then ("New L" .. tostring(meta.position.new_line))
			elseif meta.position.old_line ~= nil then ("Old L" .. tostring(meta.position.old_line))
			else "File"
		table.insert(head_spans, ui.span(" · " .. tag_txt, "mono muted"))
		local _ = ln
	end
	if meta.is_resolvable then
		if meta.is_resolved then
			table.insert(head_spans, ui.span(" · Resolved", "success"))
		else
			table.insert(head_spans, ui.span(" · Unresolved", "warning"))
		end
	end

	local end_buttons: { any } = {}
	if show_jump_badge and meta.is_inline and meta.position ~= nil then
		local path = meta.position.new_path or meta.position.old_path
		if type(path) == "string" and path ~= "" then
			local ln = meta.position.new_line or meta.position.old_line
			local label = if ln ~= nil then (path .. ":" .. tostring(ln)) else path
			table.insert(
				end_buttons,
				ui.node("badge", {
					key = "jump",
					text = label,
					tone = "info",
					actions = { click = "jump_file=" .. path },
				})
			)
		end
	end

	if not meta.is_system and type(disc.id) == "string" then
		table.insert(
			end_buttons,
			ui.button("Reply", {
				key = "reply_btn",
				size = "sm",
				variant = "quiet",
				icon = "message",
				disabled = mutating ~= nil,
				actions = { click = "reply_disc=" .. disc.id },
			})
		)
	end

	if allow_resolve ~= false and meta.is_resolvable and type(disc.id) == "string" then
		local is_busy = mutating ~= nil and mutating.kind == "resolve_discussion" and mutating.target_key == disc.id
		table.insert(
			end_buttons,
			ui.button(if meta.is_resolved then "Reopen" else "Resolve", {
				key = "resolve_btn",
				size = "sm",
				variant = "quiet",
				icon = if meta.is_resolved then "repeat" else "check",
				busy = is_busy,
				disabled = mutating ~= nil and not is_busy,
				actions = {
					click = (if meta.is_resolved then "unresolve_disc=" else "resolve_disc=") .. disc.id,
				},
			})
		)
	end

	local card_children: { any } = {}
	local end_id: string? = nil
	if #end_buttons > 0 then
		end_id = card_id .. ".end"
		table.insert(card_children, ui.node("row", { key = "end", gap = "xs", align = "center" }, end_buttons))
	end

	for idx, note in notes do
		if type(note) == "table" then
			if idx > 1 then
				local na = if type(note.author) == "table"
					then ("@" .. tostring(note.author.username or note.author.name or "user"))
					else "user"
				local nage = url.format_age(note.created_at, now_unix)
				table.insert(
					card_children,
					ui.node("rule", {
						key = "sep_" .. tostring(idx),
						label = { ui.span(na, "strong"), ui.span(" · " .. nage, "muted") },
					})
				)
			end
			local safe_md = url.strip_remote_images(tostring(note.body or ""))
			local md_node = ui.md(safe_md, { run = false })
			md_node.p = md_node.p or {}
			md_node.p.key = "n_" .. tostring(note.id or idx)
			table.insert(card_children, md_node)
		end
	end

	local card_tone: string? = nil
	if meta.is_resolvable then
		card_tone = if meta.is_resolved then "success" else "warning"
	end

	return ui.node("card", {
		key = card_key,
		head = head_spans,
		meta = if age ~= "" then age else nil,
		tone = card_tone,
		role = role_override,
		["end"] = end_id,
	}, card_children)
end

function M.render_system_note(ui: any, first: any, ckey: string, host: string?, now_unix: number): any
	local na = if type(first) == "table" and type(first.author) == "table"
		then ("@" .. tostring(first.author.username or "system"))
		else "system"
	local body_txt = if type(first) == "table" then tostring(first.body or "") else ""
	local age_txt = if type(first) == "table" then url.format_age(first.created_at, now_unix) else ""
	local age_suffix = if age_txt ~= "" then (" · " .. age_txt) else ""
	local formatted, is_rich = url.format_system_note(body_txt, host)

	if not is_rich then
		return ui.node("row", { key = ckey, role = "glab.system-note", gap = "xs" }, {
			ui.text({
				ui.span(na .. " ", "muted"),
				ui.span(formatted, "muted"),
				ui.span(age_suffix, "muted"),
			}),
		})
	end

	local nl = string.find(formatted, "\n", 1, true)
	if nl ~= nil then
		local first_line = string.sub(formatted, 1, nl - 1)
		local rest = string.match(string.sub(formatted, nl + 1), "^%s*(.-)%s*$") or ""
		local col_children: { any } = {
			ui.text({
				ui.span(na .. " ", "muted"),
				ui.span(first_line, "muted"),
				ui.span(age_suffix, "muted"),
			}),
		}
		if rest ~= "" then
			local md_node = ui.md(rest, { run = false })
			md_node.p = md_node.p or {}
			md_node.p.key = "md"
			table.insert(col_children, md_node)
		end
		return ui.node("col", { key = ckey, role = "glab.system-note", gap = "xs" }, col_children)
	end

	local md_node = ui.md(na .. " " .. formatted .. age_suffix, { run = false })
	md_node.p = md_node.p or {}
	md_node.p.key = "md"
	return ui.node("col", { key = ckey, role = "glab.system-note", gap = "xs" }, { md_node })
end
local render_discussion_card = M.render_discussion_card

local function render_overview_tab(ui: any, state: any, d: any, mr: any, now_unix: number): any
	local children: { any } = {}

	-- Summary card (with View Pipeline in card head end, never inside kv!)
	local approvals_text = "—"
	if d.approvals.status == "loading" then
		approvals_text = "Loading…"
	elseif d.approvals.status == "error" then
		approvals_text = "Unavailable"
	elseif d.approvals.status == "ok" and type(d.approvals.data) == "table" then
		local ap = d.approvals.data
		local approved_by = {}
		if type(ap.approved_by) == "table" then
			for _, e in ap.approved_by do
				if type(e) == "table" and type(e.user) == "table" and type(e.user.username) == "string" then
					table.insert(approved_by, "@" .. e.user.username)
				end
			end
		end
		local req = tonumber(ap.approvals_required)
		if req ~= nil and req > 0 then
			approvals_text = tostring(#approved_by) .. " / " .. tostring(req)
			if #approved_by > 0 then
				approvals_text = approvals_text .. " (" .. table.concat(approved_by, ", ") .. ")"
			end
		elseif #approved_by > 0 then
			approvals_text = tostring(#approved_by) .. " (" .. table.concat(approved_by, ", ") .. ")"
		else
			approvals_text = "None"
		end
	end

	local hp = mr.head_pipeline
	local pipe_val: any = "None"
	if type(hp) == "table" and hp.id ~= nil then
		pipe_val = {
			ui.span("#" .. tostring(hp.id) .. " ", "mono"),
			ui.span(tostring(hp.status or ""), pipeline_status_tone(hp.status)),
		}
	end

	local merge_status_str = tostring(mr.detailed_merge_status or mr.merge_status or "unknown")
	local kv_items = {
		{ "Approvals", approvals_text },
		{ "Reviewers", safe_user_list(mr.reviewers) },
		{ "Assignees", safe_user_list(mr.assignees) },
		{ "Merge status", merge_status_str },
		{ "Head pipeline", pipe_val },
		{
			"Branches",
			{
				ui.span(tostring(mr.source_branch or ""), "mono"),
				ui.span(" → ", "muted"),
				ui.span(tostring(mr.target_branch or ""), "mono"),
			},
		},
	}

	local summary_kv = ui.kv(kv_items)
	summary_kv.p = summary_kv.p or {}
	summary_kv.p.key = "kv"

	table.insert(
		children,
		ui.node("card", {
			key = "summary_card",
			head = "Summary",
			icon = "info",
			["end"] = "main.tab_overview.summary_card.view_pipe_btn",
		}, {
			ui.button("View Pipeline", {
				key = "view_pipe_btn",
				size = "sm",
				variant = "quiet",
				icon = "activity",
				actions = { click = "view_pipelines" },
			}),
			summary_kv,
		})
	)

	-- Description card
	local desc_raw = tostring(mr.description or "")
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
	table.insert(
		children,
		ui.node("card", {
			key = "desc_card",
			head = "Description",
			icon = "doc",
			collapsible = true,
		}, { desc_body })
	)

	-- Discussions toolbar
	local discs = if d.discussions.status == "ok" and d.discussions.data ~= nil then d.discussions.data.items else {}
	local unresolved = state_mod.count_unresolved(discs)
	table.insert(children, ui.node("row", { key = "disc_bar", gap = "sm", align = "center", wrap = true }, {
		ui.text({ ui.span("Discussions", "strong") }),
		if unresolved > 0
			then ui.node("badge", {
				key = "unres_badge",
				text = tostring(unresolved) .. " unresolved",
				tone = "warning",
			})
			else ui.text({ ui.span("", "muted") }),
		ui.node("switch", {
			key = "sys_switch",
			variant = "compact",
			label = "System notes",
			on = d.show_system_notes,
		}),
		ui.node("switch", {
			key = "unresolved_switch",
			variant = "compact",
			label = "Unresolved only",
			on = d.unresolved_only,
		}),
		ui.button("Comment", {
			key = "new_comment_btn",
			size = "sm",
			icon = "message",
			keys = { "c" },
			actions = { click = "open_comment" },
		}),
	}))

	if d.discussions.status == "loading" then
		table.insert(children, ui.node("spinner", { key = "disc_spin", style = "dots", label = "Loading discussions…" }))
	elseif d.discussions.status == "error" then
		table.insert(
			children,
			ui.node("empty", {
				key = "disc_err",
				variant = "inline",
				frame = true,
				tone = "error",
				title = "Could not load discussions",
				text = tostring(d.discussions.error or ""),
			}, {
				ui.button("Retry", { key = "retry", variant = "quiet", size = "sm", actions = { click = "refresh" } }),
			})
		)
	else
		local shown_count = 0
		local used_keys: { [string]: boolean } = {}
		for idx, disc in discs do
			local meta = state_mod.discussion_meta(disc)
			local include = true
			if meta.is_system and not d.show_system_notes then
				include = false
			end
			if d.unresolved_only and not (meta.is_resolvable and not meta.is_resolved) then
				include = false
			end
			if include then
				shown_count += 1
				local base_key = "disc_" .. sanitize_key(disc.id or idx)
				local ckey = if used_keys[base_key] then (base_key .. "_" .. tostring(idx)) else base_key
				used_keys[ckey] = true
				if meta.is_system then
					table.insert(children, M.render_system_note(ui, meta.first_note, ckey, d.host, now_unix))
				else
					table.insert(
						children,
						render_discussion_card(
							ui,
							disc,
							"main.tab_overview",
							ckey,
							now_unix,
							state.mutating,
							true,
							nil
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
					text = if d.unresolved_only
						then "No unresolved discussions."
						else "No discussions yet.",
				})
			)
		end

		if d.discussions.data ~= nil and d.discussions.data.has_more == true then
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

	return ui.node("col", { key = "tab_overview", gap = "sm" }, children)
end

local function matching_inline_discussions(d: any, file: any): { any }
	local out = {}
	if d.discussions.status ~= "ok" or d.discussions.data == nil then
		return out
	end
	local new_p = file.new_path
	local old_p = file.old_path
	for _, disc in d.discussions.data.items or {} do
		local meta = state_mod.discussion_meta(disc)
		if meta.is_inline and meta.position ~= nil then
			local pos = meta.position
			if
				(new_p ~= nil and pos.new_path == new_p)
				or (old_p ~= nil and pos.old_path == old_p)
				or (new_p ~= nil and pos.old_path == new_p)
			then
				table.insert(out, {
					disc = disc,
					line = tonumber(pos.new_line or pos.old_line) or 0,
				})
			end
		end
	end
	table.sort(out, function(a, b)
		return a.line < b.line
	end)
	local sorted = table.create(#out)
	for i, item in out do
		sorted[i] = item.disc
	end
	return sorted
end

local function render_file_diff_body(ui: any, file: any, state: any, diff_key: string): any
	local dtext = file.diff
	if is_binary_diff(file) then
		return ui.node("empty", {
			key = diff_key,
			variant = "inline",
			frame = true,
			icon = "binary",
			title = "Binary file",
			text = "Diff preview is not available for binary files.",
		})
	end
	if type(dtext) ~= "string" or dtext == "" then
		return ui.node("empty", {
			key = diff_key,
			variant = "inline",
			frame = true,
			icon = "file",
			title = "No textual diff",
			text = if file.renamed_file then "File renamed without content changes." else "Empty file change.",
		})
	end
	if #dtext > diff.MAX_DIFF_BYTES then
		return ui.node("empty", {
			key = diff_key,
			variant = "inline",
			frame = true,
			icon = "warn",
			title = "Diff too large to render inline",
			text = string.format("File diff is %.1f KiB (limit 256 KiB).", #dtext / 1024),
		})
	end
	return ui.node("diff", {
		key = diff_key,
		text = dtext,
		path = file.new_path or file.old_path,
		mode = state.diff_mode,
		wrap = state.diff_wrap,
	})
end

local function file_status_icon(file: any): (string, string?)
	if file.new_file == true then
		return "file-plus", "success"
	elseif file.deleted_file == true then
		return "trash", "error"
	elseif file.renamed_file == true then
		return "forward", "info"
	end
	return "diff", nil
end

local function render_changes_tab(ui: any, state: any, d: any, cx: any, now_unix: number): any
	if d.diff_version.status == "loading" or d.diff_version.status == "idle" then
		return ui.node("col", { key = "tab_changes", align = "center", justify = "center", grow = 1 }, {
			ui.node("spinner", { key = "spin", style = "dots", label = "Loading diff snapshot…" }),
		})
	elseif d.diff_version.status == "error" then
		return ui.node("col", { key = "tab_changes", gap = "sm" }, {
			ui.node("empty", {
				key = "diff_err",
				tone = "error",
				icon = "warn",
				title = "Could not load changes",
				text = tostring(d.diff_version.error or ""),
			}, {
				ui.button("Retry", { key = "retry", variant = "primary", actions = { click = "refresh" } }),
			}),
		})
	end

	local dv = d.diff_version.data or { files = {}, can_inline_comment = false }
	local files = dv.files or {}

	local total_add = 0
	local total_del = 0
	local file_stats = table.create(#files)
	for i, f in files do
		local dtext = f.diff
		local n = if type(dtext) == "string" then #dtext else 0
		local a: number
		local del_c: number
		if f.stat_n ~= n or type(f.stat_add) ~= "number" or type(f.stat_del) ~= "number" then
			a, del_c = diff.parse_stats(dtext)
			f.stat_add = a
			f.stat_del = del_c
			f.stat_n = n
		else
			a = f.stat_add
			del_c = f.stat_del
		end
		total_add += a
		total_del += del_c
		file_stats[i] = { add = a, del = del_c }
	end

	local sel_file, sel_idx = state_mod.get_selected_file(d)
	local can_comment = (dv.can_inline_comment == true) and (sel_file ~= nil) and not is_binary_diff(sel_file)

	local toolbar = ui.node("row", { key = "toolbar", gap = "sm", align = "center", wrap = true }, {
		ui.text({
			ui.span(tostring(#files) .. " files ", "strong"),
			ui.span("+" .. tostring(total_add), "success mono"),
			ui.span(" ", "muted"),
			ui.span("-" .. tostring(total_del), "error mono"),
		}),
		ui.node("tabs", {
			key = "diff_mode",
			variant = "segmented",
			active = state.diff_mode,
			items = {
				{ id = "auto", label = "Auto" },
				{ id = "unified", label = "Unified" },
				{ id = "split", label = "Split" },
			},
		}),
		ui.node("switch", {
			key = "diff_wrap",
			variant = "compact",
			label = "Wrap",
			on = state.diff_wrap,
		}),
		ui.node("switch", {
			key = "all_files",
			variant = "compact",
			label = "All files",
			on = d.changes_all_files,
		}),
		ui.button("Comment on line", {
			key = "inline_comment_btn",
			size = "sm",
			icon = "message",
			keys = { "c" },
			disabled = if not can_comment then (dv.fallback_notice or "No commentable hunks in selected file") else false,
			actions = { click = "open_inline_comment" },
		}),
	})

	local tab_children: { any } = { toolbar }

	if type(dv.fallback_notice) == "string" and dv.fallback_notice ~= "" then
		table.insert(
			tab_children,
			ui.node("row", { key = "fallback_notice", role = "glab.section-notice" }, {
				ui.text({ ui.span(dv.fallback_notice, "warning") }),
			})
		)
	end

	if #files == 0 then
		table.insert(
			tab_children,
			ui.node("empty", {
				key = "no_files",
				icon = "diff",
				title = "No file changes",
				text = "This merge request has no diff entries.",
			})
		)
		return ui.node("col", { key = "tab_changes", gap = "sm" }, tab_children)
	end

	if d.changes_all_files then
		local rendered_bytes = 0
		local rendered_files = 0
		for i, f in files do
			if rendered_files >= MAX_ALL_FILES_COUNT then
				break
			end
			local fbytes = if type(f.diff) == "string" then #f.diff else 0
			if rendered_files > 0 and rendered_bytes + fbytes > MAX_ALL_FILES_BYTES then
				break
			end
			rendered_files += 1
			rendered_bytes += fbytes

			local st = file_stats[i]
			local icon, tone = file_status_icon(f)
			local title = if f.renamed_file and f.old_path ~= f.new_path
				then (tostring(f.old_path) .. " → " .. tostring(f.new_path))
				else tostring(f.new_path or f.old_path or ("file #" .. tostring(i)))
			local card_key = "all_f" .. tostring(i)
			local card_id = "main.tab_changes." .. card_key
			local card_children = { render_file_diff_body(ui, f, state, "diff_view") }
			local threads = matching_inline_discussions(d, f)
			for tidx, disc in threads do
				table.insert(
					card_children,
					render_discussion_card(
						ui,
						disc,
						card_id,
						"th_" .. sanitize_key(disc.id or tidx),
						now_unix,
						state.mutating,
						false,
						"glab.inline-thread"
					)
				)
			end
			table.insert(
				tab_children,
				ui.node("card", {
					key = card_key,
					head = {
						ui.span(title, "mono"),
						ui.span("  +" .. tostring(st.add), "success mono"),
						ui.span(" -" .. tostring(st.del), "error mono"),
					},
					icon = icon,
					tone = tone,
					collapsible = true,
				}, card_children)
			)
		end

		if rendered_files < #files then
			table.insert(
				tab_children,
				ui.node("row", { key = "all_files_cap", role = "glab.section-notice" }, {
					ui.text({
						ui.span(
							"Showing "
								.. tostring(rendered_files)
								.. " of "
								.. tostring(#files)
								.. " files (512 KiB / 100-file render budget). Switch off All files to inspect any file.",
							"muted"
						),
					}),
				})
			)
		end
		return ui.node("col", { key = "tab_changes", gap = "sm" }, tab_children)
	end

	-- Single-file split (when cx.cols >= 65) or stacked fallback (narrow pane).
	local use_split = (cx ~= nil and type(cx.cols) == "number" and cx.cols >= 65)
	local list_full_id = if use_split then state_mod.IDS.DIFF_FILES_SPLIT else state_mod.IDS.DIFF_FILES_STACK
	local pane_full_id = if use_split then "main.tab_changes.changes_split.diff_pane" else "main.tab_changes.diff_pane"

	local item_nodes = table.create(#files)
	for i, f in files do
		local st = file_stats[i]
		local icon, tone = file_status_icon(f)
		local p = tostring(f.new_path or f.old_path or "")
		local threads = matching_inline_discussions(d, f)
		local unres_f = state_mod.count_unresolved(threads)
		local val = "+" .. tostring(st.add) .. " -" .. tostring(st.del)
		if unres_f > 0 then
			val = val .. " · " .. tostring(unres_f) .. "!"
		end
		item_nodes[i] = ui.node("item", {
			key = "f" .. tostring(i),
			label = p,
			detail = if f.renamed_file and f.old_path ~= f.new_path then ("from " .. tostring(f.old_path)) else nil,
			value = val,
			icon = icon,
			tone = tone,
		})
	end

	local selected_item_id = if sel_idx ~= nil then (list_full_id .. ".f" .. tostring(sel_idx)) else nil
	local files_list = ui.node("list", {
		key = "diff_files",
		selected = selected_item_id,
		max = { lines = if use_split then 28 else 10 },
		empty = "No changed files",
	}, item_nodes)

	local right_children: { any } = {}
	if sel_file ~= nil and sel_idx ~= nil then
		local st = file_stats[sel_idx] or { add = 0, del = 0 }
		local icon, tone = file_status_icon(sel_file)
		local head_title = if sel_file.renamed_file and sel_file.old_path ~= sel_file.new_path
			then (tostring(sel_file.old_path) .. " → " .. tostring(sel_file.new_path))
			else tostring(sel_file.new_path or sel_file.old_path or "")
		local fcard_id = pane_full_id .. ".file_card"

		table.insert(
			right_children,
			ui.node("card", {
				key = "file_card",
				head = {
					ui.span(head_title, "mono"),
					ui.span("  +" .. tostring(st.add), "success mono"),
					ui.span(" -" .. tostring(st.del), "error mono"),
				},
				icon = icon,
				tone = tone,
				["end"] = fcard_id .. ".inline_btn",
			}, {
				ui.button("+ Comment", {
					key = "inline_btn",
					size = "sm",
					variant = "quiet",
					icon = "message",
					disabled = if not can_comment then "Inline comments unavailable for this file" else false,
					actions = { click = "open_inline_comment" },
				}),
				render_file_diff_body(ui, sel_file, state, "diff_view"),
			})
		)

		local threads = matching_inline_discussions(d, sel_file)
		for tidx, disc in threads do
			table.insert(
				right_children,
				render_discussion_card(
					ui,
					disc,
					pane_full_id,
					"inline_" .. sanitize_key(disc.id or tidx),
					now_unix,
					state.mutating,
					false,
					"glab.inline-thread"
				)
			)
		end
	end

	local diff_pane = ui.node("col", { key = "diff_pane", gap = "sm" }, right_children)

	if use_split then
		table.insert(
			tab_children,
			ui.node("split", {
				key = "changes_split",
				role = "glab.changes-split",
				sizes = d.changes_split_sizes,
				min = { "20ch", "40ch" },
				grow = 1,
			}, { files_list, diff_pane })
		)
	else
		table.insert(tab_children, files_list)
		table.insert(tab_children, diff_pane)
	end

	return ui.node("col", { key = "tab_changes", gap = "sm", grow = 1 }, tab_children)
end

local function render_commits_tab(ui: any, d: any, now_unix: number): any
	if d.commits.status == "loading" or d.commits.status == "idle" then
		return ui.node("col", { key = "tab_commits", align = "center", justify = "center", grow = 1 }, {
			ui.node("spinner", { key = "spin", style = "dots", label = "Loading commits…" }),
		})
	elseif d.commits.status == "error" then
		return ui.node("col", { key = "tab_commits", gap = "sm" }, {
			ui.node("empty", {
				key = "err",
				tone = "error",
				icon = "warn",
				title = "Could not load commits",
				text = tostring(d.commits.error or ""),
			}, {
				ui.button("Retry", { key = "retry", variant = "primary", actions = { click = "refresh" } }),
			}),
		})
	end

	local commits = (d.commits.data and d.commits.data.items) or {}
	if #commits == 0 then
		return ui.node("col", { key = "tab_commits" }, {
			ui.node("empty", { key = "empty", icon = "commit", title = "No commits", text = "No commits found for this MR." }),
		})
	end

	local selected_commit = commits[1]
	if d.selected_commit_id ~= nil then
		for _, c in commits do
			if c.id == d.selected_commit_id then
				selected_commit = c
				break
			end
		end
	else
		d.selected_commit_id = commits[1].id
	end

	local rows = table.create(#commits)
	for i, c in commits do
		rows[i] = {
			id = tostring(c.id or i),
			menu = { "Copy SHA" },
			cells = {
				sha = tostring(c.short_id or string.sub(tostring(c.id or ""), 1, 8)),
				title = tostring(c.title or ""),
				author = tostring(c.author_name or ""),
				date = url.format_age(c.committed_date or c.created_at, now_unix),
			},
		}
	end

	local children: { any } = {
		ui.node("table", {
			key = "commits_table",
			selectable = true,
			selected = d.selected_commit_id,
			cols = {
				{ id = "sha", head = "SHA", mono = true, priority = 8 },
				{ id = "title", head = "Message", grow = 1, truncate = "end", priority = 10 },
				{ id = "author", head = "Author", priority = 6 },
				{ id = "date", head = "Date", align = "end", mono = true, priority = 7 },
			},
			rows = rows,
		}),
	}

	if selected_commit ~= nil then
		local msg = tostring(selected_commit.message or selected_commit.title or "")
		local msg_code = ui.code(msg, nil, nil)
		msg_code.p = msg_code.p or {}
		msg_code.p.key = "msg"
		table.insert(
			children,
			ui.node("card", {
				key = "commit_msg_card",
				head = { ui.span(tostring(selected_commit.short_id or ""), "mono strong"), ui.span(" · " .. tostring(selected_commit.author_name or ""), "muted") },
				icon = "commit",
			}, { msg_code })
		)
	end

	if d.commits.data ~= nil and d.commits.data.has_more == true then
		table.insert(
			children,
			ui.node("row", { key = "commits_more", role = "glab.section-notice" }, {
				ui.text({ ui.span("Showing first " .. tostring(#commits) .. " commits; more available in GitLab.", "muted") }),
			})
		)
	end

	return ui.node("col", { key = "tab_commits", gap = "sm" }, children)
end

local function render_pipelines_tab(ui: any, state: any, d: any, now_unix: number): any
	if d.pipelines.status == "loading" or d.pipelines.status == "idle" then
		return ui.node("col", { key = "tab_pipelines", align = "center", justify = "center", grow = 1 }, {
			ui.node("spinner", { key = "spin", style = "dots", label = "Loading pipelines…" }),
		})
	elseif d.pipelines.status == "error" then
		return ui.node("col", { key = "tab_pipelines", gap = "sm" }, {
			ui.node("empty", {
				key = "err",
				tone = "error",
				icon = "warn",
				title = "Could not load pipelines",
				text = tostring(d.pipelines.error or ""),
			}, {
				ui.button("Retry", { key = "retry", variant = "primary", actions = { click = "refresh" } }),
			}),
		})
	end

	local pipes = (d.pipelines.data and d.pipelines.data.items) or {}
	if #pipes == 0 then
		return ui.node("col", { key = "tab_pipelines" }, {
			ui.node("empty", { key = "empty", icon = "activity", title = "No pipelines", text = "No CI pipelines found for this MR." }),
		})
	end

	local options = table.create(#pipes)
	for i, p in pipes do
		local age = url.format_age(p.created_at or p.updated_at, now_unix)
		local ref = tostring(p.ref or "")
		options[i] = {
			value = tostring(p.id),
			label = "#" .. tostring(p.id) .. " · " .. tostring(p.status or ""),
			detail = if age ~= "" then (ref .. " · " .. age) else ref,
		}
	end

	local sel_pid = d.selected_pipeline_id or pipes[1].id
	local retry_busy = state.mutating ~= nil and state.mutating.kind == "retry_pipeline"

	local pipe_bar = ui.node("row", { key = "pipe_bar", justify = "between", align = "center", wrap = true }, {
		ui.node("select", {
			key = "pipeline_select",
			variant = "field",
			label = "Pipeline",
			value = tostring(sel_pid),
			options = options,
			open = d.pipeline_select.open,
			active = d.pipeline_select.active or tostring(sel_pid),
		}),
		ui.button("Retry #" .. tostring(sel_pid), {
			key = "retry_pipe_btn",
			icon = "repeat",
			busy = retry_busy,
			disabled = state.mutating ~= nil and not retry_busy,
			actions = { click = "retry_pipeline" },
		}),
	})

	local children: { any } = { pipe_bar }

	if d.jobs.status == "loading" or d.jobs.status == "idle" then
		table.insert(children, ui.node("spinner", { key = "jobs_spin", style = "dots", label = "Loading jobs…" }))
	elseif d.jobs.status == "error" then
		table.insert(
			children,
			ui.node("empty", {
				key = "jobs_err",
				variant = "inline",
				frame = true,
				tone = "error",
				title = "Could not load jobs",
				text = tostring(d.jobs.error or ""),
			})
		)
	else
		local jobs = (d.jobs.data and d.jobs.data.items) or {}
		local rows = table.create(#jobs)
		for i, j in jobs do
			local st = tostring(j.status or "")
			local action_cell: any = if st == "manual"
				then { button = { text = "Play", act = "play_job", icon = "play", variant = "primary" } }
				else { button = { text = "Log", act = "view_log", icon = "terminal" } }
			rows[i] = {
				id = tostring(j.id),
				menu = { "View log", "Play job", "Retry job", "Cancel job" },
				cells = {
					stage = tostring(j.stage or ""),
					name = tostring(j.name or ""),
					status = { text = st, dot = pipeline_status_tone(st) },
					duration = url.format_duration(j.duration),
					action = action_cell,
				},
			}
		end

		table.insert(
			children,
			ui.node("table", {
				key = "jobs_table",
				selectable = true,
				selected = if d.selected_job_id ~= nil then tostring(d.selected_job_id) else nil,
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

		if d.jobs.data ~= nil and d.jobs.data.has_more == true then
			table.insert(
				children,
				ui.node("row", { key = "jobs_more", role = "glab.section-notice" }, {
					ui.text({ ui.span("Showing first " .. tostring(#jobs) .. " jobs; more available in GitLab.", "muted") }),
				})
			)
		end
	end

	return ui.node("col", { key = "tab_pipelines", gap = "sm" }, children)
end

-- Tern 0.9.58 renders rich tab labels twice: once as plain text and once as spans.
local function tab_label(name: string, count: number?): string
	return if count == nil then name else name .. " " .. tostring(count)
end

function M.render(state: any, cx: any): { main: any, dock: any }
	local ui = tern.ui
	local d = state.detail
	local now_unix = os.time()

	if d == nil then
		return { main = ui.col({}), dock = ui.col({}) }
	end

	local mr = if d.mr.status == "ok" then d.mr.data else nil
	local has_url = type(mr) == "table" and type(mr.web_url) == "string" and mr.web_url ~= ""

	-- Navigation bar (crumb directly under main.nav for canonical ID `main.nav.crumb`)
	local nav = ui.node("row", { key = "nav", gap = "sm", align = "center", wrap = true }, {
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
				{ id = "host", label = d.host, icon = "globe" },
				{ id = "project", label = d.project_path, icon = "folder" },
				{ id = "mr", label = "!" .. tostring(d.iid) },
			},
		}),
		ui.button("Refresh", {
			key = "refresh_btn",
			icon = "repeat",
			size = "sm",
			keys = { "r" },
			busy = d.mr.status == "loading" or d.mr.refreshing == true,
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
			ui.span("1-4/Tab", "key"),
			ui.span(" tabs · ", "muted"),
			ui.span("a", "key"),
			ui.span(" approve · ", "muted"),
			ui.span("c", "key"),
			ui.span(" comment · ", "muted"),
			ui.span("m", "key"),
			ui.span(" merge · ", "muted"),
			ui.span("d", "key"),
			ui.span(" draft · ", "muted"),
			ui.span("⇧X", "key"),
			ui.span(" close/reopen · ", "muted"),
			ui.span("y", "key"),
			ui.span(" copy · ", "muted"),
			ui.span("r", "key"),
			ui.span(" refresh · ", "muted"),
			ui.span("t", "key"),
			ui.span(" review with agent", "muted"),
		}),
	})

	-- Loading state (safe: never dereferences mr)
	if d.mr.status == "loading" or d.mr.status == "idle" then
		return {
			main = ui.col({
				nav,
				ui.text({ ui.span("!" .. tostring(d.iid) .. " · Loading…", "title") }),
				ui.node("col", { key = "loading_box", align = "center", justify = "center", grow = 1 }, {
					ui.node("spinner", { key = "spin", style = "dots", label = "Loading merge request !" .. tostring(d.iid) .. "…" }),
				}),
			}),
			dock = dock,
		}
	end

	-- Error state
	if d.mr.status == "error" or mr == nil then
		return {
			main = ui.col({
				nav,
				ui.node("empty", {
					key = "mr_err",
					tone = "error",
					icon = "warn",
					title = "Could not load !" .. tostring(d.iid),
					text = tostring(d.mr.error or "Unknown error"),
					grow = 1,
				}, {
					ui.button("Retry", { key = "retry", variant = "primary", icon = "repeat", actions = { click = "refresh" } }),
					ui.button("Back", { key = "back", icon = "back", actions = { click = "back" } }),
				}),
			}),
			dock = dock,
		}
	end

	-- Loaded MR header & actions
	local state_badge_text, state_badge_tone
	if mr.state == "merged" then
		state_badge_text, state_badge_tone = "Merged", "accent"
	elseif mr.state == "closed" then
		state_badge_text, state_badge_tone = "Closed", "error"
	elseif mr.draft == true or mr.work_in_progress == true then
		state_badge_text, state_badge_tone = "Draft", "muted"
	else
		state_badge_text, state_badge_tone = "Open", "success"
	end

	local author_txt = if type(mr.author) == "table"
		then ("@" .. tostring(mr.author.username or mr.author.name or "user"))
		else "unknown"
	local meta_row_children: { any } = {
		ui.node("badge", { key = "st_badge", text = state_badge_text, tone = state_badge_tone }),
		ui.text({
			ui.span(author_txt, "strong"),
			ui.span(" · updated " .. url.format_age(mr.updated_at, now_unix), "muted"),
		}),
		ui.button(tostring(mr.source_branch or ""), {
			key = "branch_btn",
			size = "sm",
			variant = "quiet",
			icon = "branch",
			title = "Copy source branch name",
			actions = { click = "copy_branch" },
		}),
	}
	local labels = if type(mr.labels) == "table" then mr.labels else {}
	for i = 1, math.min(#labels, 6) do
		if type(labels[i]) == "string" then
			table.insert(meta_row_children, ui.node("badge", { key = "lbl_" .. tostring(i), text = labels[i], tone = "neutral" }))
		end
	end

	local merge_elig = state_mod.merge_eligibility(mr)
	local ap_state = state_mod.approve_state(mr, if d.approvals.status == "ok" then d.approvals.data else nil, state.user)
	local is_draft = mr.draft == true or mr.work_in_progress == true
	local mut = state.mutating

	local action_bar = ui.node("row", { key = "actions", gap = "xs", align = "center", wrap = true }, {
		ui.button("Open in agent", {
			key = "agent_open_btn",
			icon = "sparkle",
			keys = { "t" },
			actions = { click = "agent_open" },
		}),
		ui.button("Review with agent", {
			key = "agent_review_btn",
			icon = "sparkle",
			keys = { "shift", "t" },
			actions = { click = "agent_review" },
		}),
		ui.button("Merge", {
			key = "merge_btn",
			variant = "primary",
			icon = "merge",
			keys = { "m" },
			busy = mut ~= nil and mut.kind == "merge",
			disabled = if not merge_elig.can_merge then merge_elig.reason elseif mut ~= nil then true else false,
			actions = { click = "open_merge" },
		}),
		ui.button(if ap_state.approved_by_me then "Approved" else "Approve", {
			key = "approve_btn",
			icon = "check",
			on = ap_state.approved_by_me,
			keys = { "a" },
			busy = mut ~= nil and (mut.kind == "approve" or mut.kind == "unapprove"),
			disabled = if not ap_state.can_act then ap_state.disabled_reason elseif mut ~= nil then true else false,
			actions = { click = "approve_toggle" },
		}),
		ui.button("Comment", {
			key = "comment_btn",
			icon = "message",
			keys = { "c" },
			disabled = mut ~= nil,
			actions = { click = "open_comment" },
		}),
		ui.button(if is_draft then "Mark Ready" else "Mark Draft", {
			key = "draft_btn",
			icon = "pen",
			keys = { "d" },
			busy = mut ~= nil and mut.kind == "toggle_draft",
			disabled = if mr.state ~= "opened" then "Only open MRs can toggle Draft" elseif mut ~= nil then true else false,
			actions = { click = "toggle_draft" },
		}),
		ui.button(if mr.state == "closed" then "Reopen" else "Close", {
			key = "close_btn",
			variant = if mr.state == "closed" then "default" else "danger",
			icon = if mr.state == "closed" then "repeat" else "x",
			keys = { "shift", "x" },
			busy = mut ~= nil and (mut.kind == "close_mr" or mut.kind == "reopen_mr"),
			disabled = if mr.state == "merged" then "Merged MR cannot be closed" elseif mut ~= nil then true else false,
			actions = { click = "open_close_reopen" },
		}),
	})

	-- Detail tabs strip with counts
	local discs = if d.discussions.status == "ok" and d.discussions.data ~= nil then d.discussions.data.items else {}
	local unres = state_mod.count_unresolved(discs)
	local changes_count = if d.diff_version.status == "ok" and d.diff_version.data ~= nil
		then #(d.diff_version.data.files or {})
		else tonumber(mr.changes_count)
	local commits_count = if d.commits.status == "ok" and d.commits.data ~= nil
		then #(d.commits.data.items or {})
		else nil
	local pipes_count = if d.pipelines.status == "ok" and d.pipelines.data ~= nil
		then #(d.pipelines.data.items or {})
		else nil

	local detail_tabs = ui.node("tabs", {
		key = "detail_tabs",
		variant = "underline",
		active = d.tab,
		items = {
			{ id = "overview", label = tab_label("Overview", if unres > 0 then unres else nil) },
			{ id = "changes", label = tab_label("Changes", changes_count) },
			{ id = "commits", label = tab_label("Commits", commits_count) },
			{ id = "pipelines", label = tab_label("Pipelines", pipes_count) },
		},
	})

	local active_tab_node: any
	if d.tab == "changes" then
		active_tab_node = render_changes_tab(ui, state, d, cx, now_unix)
	elseif d.tab == "commits" then
		active_tab_node = render_commits_tab(ui, d, now_unix)
	elseif d.tab == "pipelines" then
		active_tab_node = render_pipelines_tab(ui, state, d, now_unix)
	else
		active_tab_node = render_overview_tab(ui, state, d, mr, now_unix)
	end

	local main: { any } = {
		nav,
		ui.text({ ui.span("!" .. tostring(d.iid) .. " ", "mono muted"), ui.span(tostring(mr.title or "(untitled)"), "title") }),
		ui.node("row", { key = "meta_row", gap = "xs", align = "center", wrap = true }, meta_row_children),
		action_bar,
	}
	view_list.checkout_controls(state, main, 2)
	if mr.rebase_in_progress == true then
		table.insert(main, ui.node("spinner", { key = "rebasing", style = "dots", label = "Rebase in progress…" }))
	elseif merge_elig.can_rebase then
		local reason = if type(mr.merge_error) == "string" and mr.merge_error ~= "" then mr.merge_error else merge_elig.reason
		local actions: { any } = {
			ui.node("badge", { key = "blocked", text = "Merge blocked", tone = "error" }),
			ui.text({ ui.span(reason) }),
			ui.button("Rebase", {
				key = "rebase_btn",
				size = "sm",
				disabled = mut ~= nil,
				actions = { click = "rebase" },
			}),
		}
		if d.can_skip_pipeline then
			table.insert(actions, ui.button("Rebase without pipeline", {
				key = "skip_ci_btn",
				size = "sm",
				variant = "quiet",
				disabled = mut ~= nil,
				actions = { click = "rebase_without_pipeline" },
			}))
		end
		table.insert(main, ui.node("row", {
			key = "rebase", role = "glab.section-notice", gap = "sm", align = "center", wrap = true,
		}, actions))
	end
	table.insert(main, detail_tabs)
	table.insert(main, active_tab_node)
	return {
		main = ui.col(main),
		dock = dock,
	}
end

return M
