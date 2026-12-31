--!strict
-- Loading block: agent launch in progress (checkout / worktree / notes /
-- agent). The host paints an ASCII constellation into state.sky on a
-- wall-clock timer. Issue launches always show a one-line branch; skills
-- list when a row fits, otherwise a count. Sky height is pane minus this
-- chrome so Cancel stays above the fold without a large empty band.

local M = {}

local function status_line(state: any): (string, string)
	if type(state.error) == "string" and state.error ~= "" then
		return state.error, "error"
	end
	if state.busy == false then
		return "ready", "success"
	end
	if type(state.steps) == "table" then
		for _, step in ipairs(state.steps) do
			if type(step) == "table" and step.active and not step.done then
				local raw = if type(step.label) == "string" then step.label else "…"
				local short = raw
				if raw == "Project notes" then
					short = "notes"
				elseif raw == "Checkout" then
					short = "checkout"
				elseif raw == "Worktree" then
					short = "worktree"
				elseif raw == "Agent" then
					short = "agent"
				else
					short = string.lower(raw)
				end
				return "Preparing · " .. short, "accent"
			end
		end
	end
	if type(state.detail) == "string" and state.detail ~= "" then
		return state.detail, "muted"
	end
	return "Preparing", "accent"
end

local function branch_text(state: any): string?
	if state.kind == "mr" then
		return nil
	end
	if type(state.worktree) == "table" and type(state.worktree.branch) == "string" and state.worktree.branch ~= "" then
		return state.worktree.branch
	end
	if type(state.branch_override) == "string" and state.branch_override ~= "" then
		return state.branch_override
	end
	return nil
end

local function skills_list(state: any): { string }
	local out: { string } = {}
	if type(state.skills) ~= "table" then
		return out
	end
	for _, id in ipairs(state.skills) do
		if type(id) == "string" and id ~= "" then
			table.insert(out, id)
		end
	end
	return out
end

local function branch_display(branch: string, cols: number?): string
	local budget = 40
	if type(cols) == "number" and cols > 8 then
		budget = math.max(10, math.floor(cols) - 4)
	end
	if #branch <= budget then
		return branch
	end
	return string.sub(branch, 1, budget - 1) .. "…"
end

local function short_target(target: string, cols: number?): string
	local budget = if type(cols) == "number" and cols > 8 then math.max(16, math.floor(cols) - 2) else 48
	if #target <= budget then
		return target
	end
	return string.sub(target, 1, budget - 1) .. "…"
end

-- Rows of chrome above the sky (target, status, optional branch/skills, action).
-- Host uses this so the constellation fills leftover pane rows.
function M.chrome_rows(state: any): number
	-- Each text row (target, status, branch, skills) renders about two mono
	-- rows tall (16.5px glyph + gap); Cancel/Close adds about three. Budget
	-- that so the sky fills leftover rows and the button stays on-fold.
	local text_rows = 2 -- target + status
	if branch_text(state) ~= nil then
		text_rows += 1
	end
	if #skills_list(state) > 0 then
		text_rows += 1
	end
	return text_rows * 2 + 3
end

-- List skill names on one row when they fit; otherwise a count line.
local function skills_as_list(skills: { string }, cols: number): boolean
	if #skills == 0 then
		return false
	end
	-- Prefix "✧ " on the first id + gap between names.
	local need = 2
	for i, id in ipairs(skills) do
		need += #id
		if i > 1 then
			need += 1
		end
	end
	return need <= math.max(12, cols - 2)
end

function M.render(state: any): { main: any }
	local ui = tern.ui
	local children: { any } = {}
	local rows = if type(state.rows) == "number" then state.rows else 24
	local cols = if type(state.cols) == "number" then state.cols else 48

	local target = if type(state.target) == "string" and state.target ~= "" then state.target
		elseif type(state.kind) == "string" and type(state.iid) == "number" then (if state.kind == "issue" then "Issue #" else "MR !") .. tostring(state.iid) .. " · " .. tostring(state.project_path or "") .. " · " .. tostring(state.host or "")
		else "Agent"

	table.insert(children, ui.node("text", {
		key = "target",
		spans = { ui.span(short_target(target, cols), "strong") },
		wrap = "none",
	}))

	local status, status_tone = status_line(state)
	table.insert(children, ui.node("text", {
		key = "status",
		role = "status-line",
		spans = { ui.span(status, status_tone) },
		wrap = "none",
	}))

	-- Issue launches always show branch (one truncated line). MR has none.
	local branch = branch_text(state)
	if branch ~= nil then
		table.insert(children, ui.node("text", {
			key = "branch",
			role = "branch-sky",
			spans = { ui.span("⎇ " .. branch_display(branch, cols), "accent") },
			wrap = "none",
		}))
	end

	local skills = skills_list(state)
	if #skills > 0 then
		if skills_as_list(skills, cols) then
			local skill_nodes: { any } = {}
			for i, id in ipairs(skills) do
				local label = if i == 1 then "✧ " .. id else id
				table.insert(
					skill_nodes,
					ui.node("text", {
						key = "skill-" .. tostring(i),
						spans = { ui.span(label, "success") },
						wrap = "none",
					})
				)
			end
			table.insert(children, ui.node("row", {
				key = "skills",
				role = "skills-sky",
				gap = "sm",
				align = "center",
				wrap = false,
			}, skill_nodes))
		else
			table.insert(children, ui.node("text", {
				key = "skills",
				role = "skills-sky",
				spans = { ui.span("✧ " .. tostring(#skills) .. " skills", "success") },
				wrap = "none",
			}))
		end
	end

	-- Sky before Cancel: constellation claims leftover rows; button stays on-fold.
	if type(state.sky) == "string" and state.sky ~= "" then
		table.insert(
			children,
			ui.node("ansi", {
				key = "sky",
				role = "sky",
				text = state.sky,
			})
		)
	end

	if state.error ~= nil and state.error ~= "" then
		table.insert(children, ui.button("Close", {
			key = "close_btn",
			actions = { click = "cancel" },
		}))
	elseif state.busy then
		table.insert(children, ui.button("Cancel", {
			key = "cancel_btn",
			actions = { click = "cancel" },
		}))
	end

	return { main = ui.node("col", { key = "root", gap = "none" }, children) }
end

return M
