--!strict
-- Window half entry for tern-glab-tui: lightweight command and GitLab link router.

local BLOCK_KIND = "tern-glab-tui.gitlab"
local goal_dock = require("./lib/goal_dock")
local LOADING_BLOCK_KIND = "tern-glab-tui.loading"
local BYPASS_SUFFIX = "#tern-glab-browser"

tern.command({
	id = "open",
	title = "GitLab: Open",
	icon = "merge",
	group = "GitLab",
	keys = { "alt+shift+cmd+g" },
	run = function(cx)
		local focused = cx.session:focused()
		local active_tab = if focused ~= nil then cx.session:tab_of(focused) else nil
		if active_tab ~= nil then
			for _, p in cx.session:panes() do
				if p.tab == active_tab and p.block == BLOCK_KIND then
					cx.layout:focus(p.pane)
					return
				end
			end
		end
		local pane = cx:new_block(BLOCK_KIND, {}, "beside")
		if pane == nil then
			cx:toast("error", "Could not open GitLab", "Block " .. BLOCK_KIND .. " is not ready on this host.")
		end
	end,
})

local AGENT_LAUNCH_SUFFIX = "#tern-glab-agent="
local DRAFT_POLL_MS = 100
local DRAFT_TIMEOUT_MS = 15000
local DRAFT_SETTLE_MS = 2000

local shell_argv = require("./lib/shell_argv")

-- Find a sendable editor/input in a pane's surface, or nil.
local function find_sendable_field(surface: any): any?
	if type(surface) ~= "table" then
		return nil
	end
	local found: any? = nil
	local function walk(node: any)
		if found ~= nil or type(node) ~= "table" then
			return
		end
		if (node.k == "editor" or node.k == "input") and type(node.p) == "table" and node.p.sendable == true then
			found = node
			return
		end
		if type(node.c) == "table" then
			for _, child in ipairs(node.c) do
				walk(child)
				if found ~= nil then
					return
				end
			end
		end
	end
	for _, region in pairs(surface) do
		walk(region)
		if found ~= nil then
			return found
		end
	end
	return found
end

-- A pane still in terminal mode: a full-screen surface, not yet the
-- agent's own surface.
local function is_terminal_mode(surface: any): boolean
	return type(surface) == "table" and type(surface.surface) == "table" and surface.surface.mode == "screen"
end

-- A draft is single-line, control-free text. Reject anything else before
-- it can reach a terminal or clipboard.
local function is_safe_draft(draft: any): boolean
	if type(draft) ~= "string" or draft == "" then
		return false
	end
	return string.find(draft, "[%z\1-\31\127]") == nil
end

-- Strict host/project validation, mirroring state.is_valid_host and
-- state.is_valid_project_path (the window half cannot require the
-- host-only state module). Keep the two in sync.
local function is_valid_host(host: any): boolean
	if type(host) ~= "string" or host == "" then
		return false
	end
	local name, sep, port = string.match(host, "^([A-Za-z0-9][A-Za-z0-9.%-]*)(:?)(%d*)$")
	if name == nil then
		return false
	end
	if sep == ":" then
		local port_num = tonumber(port)
		if port_num == nil or port_num < 1 or port_num > 65535 then
			return false
		end
	end
	if string.find(name, "..", 1, true) ~= nil or string.sub(name, -1) == "." then
		return false
	end
	for label in string.gmatch(name, "[^%.]+") do
		if string.sub(label, 1, 1) == "-" or string.sub(label, -1) == "-" then
			return false
		end
	end
	return true
end

local function is_valid_project_path(project_path: any): boolean
	if type(project_path) ~= "string" or project_path == "" then
		return false
	end
	if string.sub(project_path, 1, 1) == "/" or string.sub(project_path, -1) == "/" or string.find(project_path, "//", 1, true) ~= nil then
		return false
	end
	local segments = 0
	for seg in string.gmatch(project_path, "[^/]+") do
		segments += 1
		if seg == "." or seg == ".." or string.match(seg, "^[A-Za-z0-9_.-]+$") == nil then
			return false
		end
	end
	return segments >= 2
end

-- Open the configured default agent in `cwd` without a prompt, then type
-- `draft` into its input field once it reports sendable. Nothing is sent:
-- cx:run only runs text ending in "\r", and the draft has none.
-- The single normalization boundary for the configured agent
-- command: nil, empty, and whitespace-only values all mean Tern's
-- default agent, which is `omp` (Settings › Agents › Default), so
-- they normalize to the bare `omp`. Any other string is preserved
-- verbatim, so an explicit command (including a non-omp program)
-- reaches execution exactly as configured. A non-string, non-nil
-- value is invalid: it returns nil so callers fail instead of
-- starting another program. Never taken from a link or host reply.
local function normalize_agent_command(command: any): string?
	if command == nil then
		return "omp"
	end
	if type(command) ~= "string" then
		return nil
	end
	if string.match(command, "^%s*$") ~= nil then
		return "omp"
	end
	return command
end

-- The omp executable for a configured agent command, or nil when the
-- command does not start omp. Quote-aware first token (POSIX split),
-- matching Tern agents:start. Bare `omp` or an absolute path whose
-- basename is `omp` resolves; wrappers / relative paths resolve to nil.
local function omp_executable_of(command: any): string?
	local normalized = normalize_agent_command(command)
	if normalized == nil then
		return nil
	end
	local tokens = shell_argv.shell_tokenize(normalized)
	if tokens == nil then
		return nil
	end
	if #tokens == 0 then
		return "omp"
	end
	local first = tokens[1]
	local base = shell_argv.basename(first)
	if base ~= "omp" then
		return nil
	end
	if first == "omp" or string.sub(first, 1, 1) == "/" then
		return first
	end
	return nil
end

-- Whether a configured agent command line starts the `omp` program.
local function is_omp_command(command: any): boolean
	return omp_executable_of(command) ~= nil
end

-- Open the loading block beside the GitLab pane (or in a new tab when
-- agent_placement is new_tab, or always for Swarm). Returns the pane,
-- or nil when the block could not be opened.
local function open_loading_block(wcx: any, id: string, origin_pane: number?, force_tab: boolean?): number?
	local placement = wcx.settings:get("agent_placement")
	if type(placement) ~= "string" then
		placement = "split"
	end
	local pane: number? = nil
	if force_tab == true or placement == "new_tab" then
		pane = wcx:new_block(LOADING_BLOCK_KIND, { id }, "tab")
	else
		local target = if origin_pane ~= nil and wcx.session:pane(origin_pane) ~= nil then origin_pane else wcx.session:focused()
		if target ~= nil then
			pane = wcx:new_block(LOADING_BLOCK_KIND, { id }, "beside", { target = target, dir = "right" })
		end
		if pane == nil then
			pane = wcx:new_block(LOADING_BLOCK_KIND, { id }, "beside")
		end
	end
	return pane
end

local function managed_agent_command(command: string, token: any): string
	if type(token) ~= "string" or #token ~= 32 or not string.match(token, "^[a-f0-9]+$")
		or not shell_argv.shell_tokenize(command) then return command end
	-- Tern opens the command via its login shell. The trailing comment
	-- preserves the executable and arguments and lets the host's spawn
	-- hook associate the daemon-issued pane rather than guessing from cwd.
	return command .. " # tern-glab-lease:" .. token
end

local function open_agent_draft(wcx: any, cwd: string, draft: string, origin_pane: number?, spawn_token: any): (number?, boolean?)
	if not is_safe_draft(draft) then
		wcx:toast("error", "Draft not typed", "The draft was invalid, so nothing was typed.")
		return nil, true
	end
	-- Open the configured default agent with its command line: a
	-- Launch without `command` runs a plain shell, not the agent.
	-- `cx.agents:start` is not used: it takes a prompt to submit,
	-- and a draft must open the agent empty and be typed in
	-- afterwards, never sent.
	local command = normalize_agent_command(wcx.settings:get("agent_command"))
	if command == nil then
		wcx:toast("error", "Could not start agent", "The configured agent command is invalid, so no agent was opened.")
		return nil, true
	end
	local placement = wcx.settings:get("agent_placement")
	if type(placement) ~= "string" then
		placement = "split"
	end
	local launch = { cwd = cwd, command = managed_agent_command(command, spawn_token) }
	local pane: number? = nil
	local launch_err: any = nil
	local function attempt(fn: () -> number?)
		local ok, res = pcall(fn)
		if ok then
			pane = res
		else
			launch_err = res
		end
	end
	if placement == "new_tab" then
		attempt(function()
			return wcx.layout:new_tab(launch)
		end)
	else
		local target = if origin_pane ~= nil and wcx.session:pane(origin_pane) ~= nil then origin_pane else wcx.session:focused()
		if target ~= nil then
			attempt(function()
				return wcx.layout:split(target, "right", launch)
			end)
		end
		if pane == nil then
			attempt(function()
				return wcx.layout:new_tab(launch)
			end)
		end
	end
	if pane == nil then
		local msg = if launch_err ~= nil then tostring(launch_err) else "The configured agent could not be started."
		wcx:toast("error", "Could not start agent", msg)
		return nil, false
	end
	local elapsed = 0
	local done = false
	-- The agent program ended (or the pane was closed) before the draft
	-- could be typed: never surface a runtime error for it. Copy the
	-- draft and point at the configured command instead.
	local function dead_pane(cx: any)
		if done then
			return
		end
		done = true
		cx:copy(draft)
		cx:toast("error", "Agent ended before the draft was typed", "The configured default agent ended before the draft was typed. The draft was copied; check Settings › Agents.")
	end
	local function type_draft(cx: any)
		if done then
			return
		end
		local ok = pcall(function()
			cx:run(pane, draft)
		end)
		if ok then
			done = true
		else
			dead_pane(cx)
		end
	end
	-- Type into a ready field, or mark done when it already holds text.
	-- Returns true when a field was found.
	local function try_field(cx: any, surface: any): boolean
		local field = find_sendable_field(surface)
		if field == nil then
			return false
		end
		if field.p.text == nil or field.p.text == "" then
			type_draft(cx)
		else
			done = true
		end
		return true
	end
	-- Poll until a sendable field appears. A terminal-mode sighting may be
	-- the agent still opening, so settle once and re-query: a field types
	-- normally, a surface without one keeps polling, and only a pane still
	-- in terminal mode after settling is typed into as a plain terminal.
	-- `settled` marks that one settle already happened for this sighting.
	local poll: (any, boolean?) -> ()
	poll = function(cx: any, settled: boolean?)
		if done then
			return
		end
		elapsed += DRAFT_POLL_MS
		-- A dead or closed pane must be detected before any surface
		-- read: `surface` may still return a stale tree for an exited
		-- pane, and `settle` may not fail for one already gone.
		local info_ok, info = pcall(function()
			return cx.session:pane(pane)
		end)
		if not info_ok or info == nil or info.exited ~= nil then
			dead_pane(cx)
			return
		end
		local ok, surface = pcall(function()
			return cx.session:surface(pane)
		end)
		if not ok then
			if elapsed >= DRAFT_TIMEOUT_MS then
				-- Pane alive but its surface never became readable:
				-- typing blindly could land in the wrong place.
				done = true
				cx:copy(draft)
				cx:toast("info", "Draft copied", "The agent opened, but its input field was not ready, so the draft was copied instead of typed. Paste it when ready.")
			else
				tern.timer(DRAFT_POLL_MS, function(cx: any)
					poll(cx)
				end)
			end
			return
		end
		if try_field(cx, surface) then
			return
		end
		if is_terminal_mode(surface) then
			if settled then
				type_draft(cx)
				return
			end
			cx.session:settle(pane, DRAFT_SETTLE_MS):next(function(_, err, settle_cx)
				local scx = if settle_cx ~= nil then settle_cx else cx
				if done then
					return
				end
				if err ~= nil then
					dead_pane(scx)
				else
					poll(scx, true)
				end
			end)
			return
		end
		if elapsed >= DRAFT_TIMEOUT_MS then
			if type(surface) == "table" and not is_terminal_mode(surface) then
				-- The agent has its own surface but no ready field: typing
				-- blindly could land in the wrong place, so do not type.
				-- Offer the draft on the clipboard instead, unsent.
				done = true
				cx:copy(draft)
				cx:toast("info", "Draft copied", "The agent opened, but its input field was not ready, so the draft was copied instead of typed. Paste it when ready.")
			elseif settled then
				type_draft(cx)
			else
				cx.session:settle(pane, DRAFT_SETTLE_MS):next(function(_, err, settle_cx)
					local scx = if settle_cx ~= nil then settle_cx else cx
					if done then
						return
					end
					if err ~= nil then
						dead_pane(scx)
					else
						poll(scx, true)
					end
				end)
			end
			return
		end
		tern.timer(DRAFT_POLL_MS, function(cx: any)
			poll(cx)
		end)
	end
	tern.timer(DRAFT_POLL_MS, function(cx: any)
		poll(cx)
	end)
	return pane, nil
end

type ModelChoice = shell_argv.ModelChoice
type ModelProvider = { name: string, models: { ModelChoice } }
type ModelPickerItem = { [string]: any }

-- Tern filters the full list before limiting visible results. Provider pages
-- reserve four of those rows for default, back, previous and next.
local MODEL_PICKER_LIMIT = 200
local MODEL_PAGE_SIZE = MODEL_PICKER_LIMIT - 4

local function read_model_choices(rows: any): { ModelChoice }
	local models: { ModelChoice } = {}
	if type(rows) ~= "table" then
		return models
	end
	local seen: { [string]: boolean } = {}
	for _, row in ipairs(rows) do
		if type(row) == "table" and type(row.selector) == "string" and not seen[row.selector]
			and shell_argv.model_provider(row.selector) ~= nil
			and (row.effort == nil or shell_argv.effort_rank(row.effort) ~= nil)
		then
			seen[row.selector] = true
			table.insert(models, row)
		end
	end
	return models
end

local function group_models(models: { ModelChoice }): { ModelProvider }
	local providers: { ModelProvider } = {}
	local by_name: { [string]: ModelProvider } = {}
	for _, model in ipairs(models) do
		local name = string.match(model.selector, "^([^/]+)/") :: string
		local provider = by_name[name]
		if provider == nil then
			provider = { name = name, models = {} }
			by_name[name] = provider
			table.insert(providers, provider)
		end
		table.insert(provider.models, model)
	end
	return providers
end

local function model_item(model: ModelChoice, group: string?): ModelPickerItem
	return {
		label = model.selector,
		detail = if model.effort ~= nil then "OMP model · reasoning: " .. model.effort else "OMP model",
		group = group,
		model = model.selector,
		effort = model.effort,
	}
end

local function model_page(items: { ModelPickerItem }, page: number, count: number): (number, number)
	local first = (page - 1) * MODEL_PAGE_SIZE + 1
	local last = math.min(first + MODEL_PAGE_SIZE - 1, count)
	if first > 1 then
		table.insert(items, { label = "Previous page", page = page - 1 })
	end
	if last < count then
		table.insert(items, { label = "Next page", page = page + 1 })
	end
	return first, last
end

-- Human wording for a host catalog failure code. The codes are
-- internal (`catalog_unavailable`, `catalog_invalid`, ...); never
-- show them to the user.
local function catalog_error_text(code: string?): string
	if code == "catalog_too_large" then
		return "The model list was too large to load, so only the default model is offered."
	end
	if code == "catalog_empty" then
		return "No models were available, so only the default model is offered."
	end
	if code == "catalog_invalid" then
		return "The model list could not be read, so only the default model is offered."
	end
	return "The model list could not be loaded, so only the default model is offered."
end

-- Execution-mode rows for Work launches. Labels stay English and match
-- the rest of the UI.
local function build_exec_mode_items(): { { [string]: any } }
	return {
		{
			label = "Default",
			detail = "Current behavior",
			current = true,
			exec_mode = "default",
		},
		{
			label = "Vibe",
			detail = "Director: does not edit, workers do",
			exec_mode = "vibe",
		},
		{
			label = "Orchestrate",
			detail = "Split the task, delegate, verify",
			exec_mode = "orchestrate",
		},
		{
			label = "Ultrathink",
			detail = "Highest reasoning",
			exec_mode = "ultrathink",
		},
		{
			label = "Swarm",
			detail = "Runs the multi-agent workflow",
			exec_mode = "swarm",
		},
	}
end

local function is_valid_exec_mode(mode: any): boolean
	return mode == "default"
		or mode == "vibe"
		or mode == "orchestrate"
		or mode == "ultrathink"
		or mode == "swarm"
end

-- Mode picker before the model picker. Esc cancels the launch.
local function pick_exec_mode_and_continue(
	wcx: any,
	origin_pane: number,
	continue_with: (string, any?) -> (),
	cancel: (any?) -> ()
)
	local items = build_exec_mode_items()
	pcall(function()
		wcx.layout:focus(origin_pane)
	end)
	local ok, awaitable = pcall(function()
		return wcx:pick({
			items = items,
			placeholder = "Choose execution mode",
			action = "select",
		})
	end)
	if not ok or awaitable == nil then
		cancel(wcx)
		return
	end
	awaitable:next(function(choice, _err, fresh_cx)
		local scx = if fresh_cx ~= nil then fresh_cx else wcx
		if type(choice) ~= "table" then
			cancel(scx)
			return
		end
		local mode = choice.exec_mode
		-- Only an offered enum value may continue.
		local offered = false
		if is_valid_exec_mode(mode) then
			for _, item in ipairs(items) do
				if item.exec_mode == mode then
					offered = true
					break
				end
			end
		end
		if not offered then
			cancel(scx)
			return
		end
		continue_with(mode, scx)
	end)
end

-- Root search always sees the whole catalog. Browsing is a separate way
-- to reach every provider and model without knowing its name.
local function pick_model_and_continue(
	wcx: any,
	origin_pane: number,
	models: { ModelChoice },
	catalog_error: string?,
	continue_with: (ModelChoice?, any?) -> (),
	cancel: (any?) -> (),
	placeholder: string
)
	if #models == 0 and catalog_error ~= nil and catalog_error ~= "" then
		wcx:toast("info", "Model list unavailable", catalog_error_text(catalog_error))
	end
	local providers: { ModelProvider }? = nil
	local function show(pcx: any, view: "all" | "providers" | ModelProvider, page: number)
		local items: { ModelPickerItem } = { { label = "Use default model", current = true, default = true } }
		local title = placeholder
		if view == "all" then
			if #models >= MODEL_PICKER_LIMIT then
				table.insert(items, { label = "Browse by provider", view = "providers" })
			end
			for _, model in ipairs(models) do
				table.insert(items, model_item(model, string.match(model.selector, "^([^/]+)/")))
			end
		elseif view == "providers" then
			title = "Browse by provider"
			local groups = providers
			if groups == nil then
				groups = group_models(models)
				providers = groups
			end
			table.insert(items, { label = "Back to all models", view = "all" })
			local first, last = model_page(items, page, #groups)
			for i = first, last do
				local group = groups[i]
				table.insert(items, {
					label = group.name,
					detail = tostring(#group.models) .. " models",
					group = "Providers",
					provider_index = i,
				})
			end
		else
			title = placeholder .. " · " .. view.name
			table.insert(items, { label = "Back to providers", view = "providers" })
			local first, last = model_page(items, page, #view.models)
			for i = first, last do
				table.insert(items, model_item(view.models[i], nil))
			end
		end
		for i, item in ipairs(items) do
			item.model_choice_index = i
		end
		pcall(function()
			pcx.layout:focus(origin_pane)
		end)
		local ok, awaitable = pcall(function()
			return pcx:pick({
				items = items,
				placeholder = title,
				action = "select",
			})
		end)
		if not ok or awaitable == nil then
			cancel(pcx)
			return
		end
		awaitable:next(function(choice, _err, fresh_cx)
			local scx = if fresh_cx ~= nil then fresh_cx else pcx
			local index = if type(choice) == "table" then choice.model_choice_index else nil
			local item = if type(index) == "number" then items[index] else nil
			-- Resolve everything against this view's offered rows, never
			-- against picker-supplied model, effort or navigation data.
			if item == nil or choice.model ~= item.model or choice.effort ~= item.effort then
				cancel(scx)
			elseif item.default == true then
				continue_with(nil, scx)
			elseif item.model ~= nil then
				continue_with({ selector = item.model, effort = item.effort }, scx)
			elseif item.page ~= nil then
				show(scx, view, item.page)
			elseif item.provider_index ~= nil and providers ~= nil then
				show(scx, providers[item.provider_index], 1)
			elseif item.view == "all" or item.view == "providers" then
				show(scx, item.view, 1)
			end
		end)
	end
	show(wcx, "all", 1)
end

-- Rewrite model and (only if advertised) thinking options in the original
-- omp argv. Never consume a flag as another flag's missing value.
local function build_omp_command(command: string, model: ModelChoice): string?
	if string.find(command, "[%z\1-\8\11-\31\127]") ~= nil then
		return nil
	end
	local tokens = shell_argv.shell_tokenize(command)
	if tokens == nil or #tokens == 0 then
		return nil
	end
	local out: { string } = { tokens[1] }
	local replaced_model = false
	local i = 2
	while i <= #tokens and tokens[i] ~= "--" do
		local tok = tokens[i]
		local flag, value = string.match(tok, "^([^=]+)=(.*)$")
		flag = flag or tok
		local is_model = flag == "--model" or flag == "-m"
		if is_model or (model.effort ~= nil and flag == "--thinking") then
			if value == nil then
				value = tokens[i + 1]
				if value == nil or value == "" or string.sub(value, 1, 1) == "-" then
					return nil
				end
				i += 1
			elseif value == "" then
				return nil
			end
			if is_model then
				if replaced_model then
					return nil
				end
				table.insert(out, "--model")
				table.insert(out, model.selector)
				replaced_model = true
			end
		else
			table.insert(out, tok)
		end
		i += 1
	end
	if not replaced_model then
		table.insert(out, "--model")
		table.insert(out, model.selector)
	end
	if model.effort ~= nil then
		table.insert(out, "--thinking")
		table.insert(out, model.effort)
	end
	for j = i, #tokens do
		table.insert(out, tokens[j])
	end
	return shell_argv.join_command(out)
end

-- Chain the options request: `on_reply` receives the validated reply
-- table (or nil when the host did not answer) and the fresh cx from
-- the awaitable callback, which is the only cx valid inside it. The
-- host validates origin, trust and TTL before answering; a nil reply
-- means no picker is shown and the launch is cancelled.
local function request_launch_options(
	cx: any,
	id: string,
	pane: number,
	omp_executable: string,
	agent_command: string,
	on_reply: (any?, any?) -> ()
): ()
	local ok, awaitable = pcall(function()
		return cx.hosts:send(nil, {
			type = "agent_launch_options",
			id = id,
			pane = pane,
			omp_executable = omp_executable,
			agent_command = agent_command,
		}, { timeout_ms = 60000 })
	end)
	if not ok or awaitable == nil then
		on_reply(nil, cx)
		return
	end
	awaitable:next(function(result, err, fresh_cx)
		if err == nil and type(result) == "table" then
			on_reply(result, fresh_cx)
		else
			on_reply(nil, fresh_cx)
		end
	end)
end

-- Release a pending launch that was never taken: the host clears its
-- pending entry and loading flag so the next click is not blocked.
-- Best effort: a failed cancel leaves the host's TTL to expire it.
local function cancel_launch(cx: any, id: string, pane: number): ()
	pcall(function()
		cx.hosts:send(nil, {
			type = "cancel_agent_launch",
			id = id,
			pane = pane,
		}, { timeout_ms = 10000 })
	end)
end


tern.route.link(function(link, cx)
	local raw_url = link.url
	if type(raw_url) ~= "string" then
		return nil
	end

	-- Agent launch handoff: take the one-shot pending request from the host
	-- that owns the originating panel, then start the configured default agent.
	local agent_pos = string.find(raw_url, AGENT_LAUNCH_SUFFIX, 1, true)
	if agent_pos ~= nil then
		local id = string.sub(raw_url, agent_pos + #AGENT_LAUNCH_SUFFIX)
		if string.match(id, "^[0-9a-f]+$") == nil then
			cx:toast("error", "Agent launch expired", "The launch request was unknown, already used, or expired.")
			return { handled = true }
		end
		local locale = tern.i18n.locale()
		-- Bind the take to the originating panel: only the pane that
		-- issued the launch may take it, and only while that pane is
		-- still present. The host re-checks the same binding.
		local origin = if type(link.pane) == "number" then cx.session:pane(link.pane) else nil
		if origin == nil then
			cx:toast("error", "Agent launch expired", "The launch request was unknown, already used, or expired.")
			return { handled = true }
		end
		local origin_block = origin.block
		local command = normalize_agent_command(cx.settings:get("agent_command"))
		if command == nil then
			cx:toast("error", "Could not start agent", "The configured agent command is invalid, so no agent was opened.")
			return { handled = true }
		end
		local omp_agent = is_omp_command(command)
		-- Only Work mode asks the host for @smol notes, and only when
		-- the configured agent is omp. The host re-validates this
		-- value; it is never taken from a GitLab link.
		local omp_executable = omp_executable_of(command)
		-- Take the pending launch from the host that owns the
		-- originating panel, then start the configured default agent.
		-- Nil model picks leave the configured defaults untouched. The
		-- Swarm-only second pick is independent of the lead's model and effort.
		local function do_take(wcx: any, model: ModelChoice?, exec_mode: string?, worker_model: ModelChoice?): ()
			local launch_command: any = command
			local ok_cmd, read_cmd = pcall(function()
				return wcx.settings:get("agent_command")
			end)
			if ok_cmd then
				launch_command = normalize_agent_command(read_cmd)
			end
			if launch_command == nil then
				wcx:toast("error", "Could not start agent", "The configured agent command is invalid, so no agent was opened.")
				cancel_launch(wcx, id, link.pane)
				return
			end
			-- Notes / omp flags follow the command at confirmation time,
			-- not the values captured when the picker opened.
			local take_omp_agent = is_omp_command(launch_command)
			local take_omp_executable = omp_executable_of(launch_command)
			-- A picked orchestrator or worker model must be applicable
			-- to the command as it stands now, before anything is
			-- reserved or taken: if the command changed while a
			-- picker was open, is complex, or cannot take a model
			-- safely, refuse once with a specific reason and release
			-- the pending launch. Never start silently with default.
			local built_command: string? = nil
			local picked_any_model = model ~= nil or worker_model ~= nil
			if picked_any_model then
				-- Refuse any change of the command while a model is
				-- selected (orchestrator and/or worker), even to
				-- another valid omp command: build_omp_command alone
				-- only checks the new line, never that it is the line
				-- the picker was opened for. launch_command is already
				-- normalized, so nil/empty/whitespace-only still
				-- compare equal to the bare `omp` default at entry.
				if launch_command ~= command then
					wcx:toast("error", "Could not use the chosen model", "The configured agent command changed or cannot be used with a chosen model, so no agent was opened. Reopen the launch to pick a model again.")
					cancel_launch(wcx, id, link.pane)
					return
				end
			end
			if model ~= nil then
				built_command = build_omp_command(launch_command, model)
				if built_command == nil then
					wcx:toast("error", "Could not use the chosen model", "The configured agent command changed or cannot be used with a chosen model, so no agent was opened. Reopen the launch to pick a model again.")
					cancel_launch(wcx, id, link.pane)
					return
				end
			end
			local mode = if is_valid_exec_mode(exec_mode) then exec_mode else "default"
			local owner = wcx.hosts:current().id
			local owner_session = wcx.sessions:current().id
			local loading_pane: number? = nil
			-- Reserve the agent's place with the loading block before the
			-- take: the host fills it in and the agent replaces it.
			-- Swarm always opens loading in a new tab (ignore agent_placement).
			local ok_loading, loading_pane_res = pcall(function()
				return open_loading_block(wcx, id, link.pane, mode == "swarm")
			end)
			if ok_loading and type(loading_pane_res) == "number" then
				loading_pane = loading_pane_res
			end
			-- The take waits for worktree + notes preparation on the host,
			-- so allow well above the 30 s default (max 600 s).
			local awaitable = wcx.hosts:send(owner, {
				type = "take_agent_launch",
				id = id,
				pane = link.pane,
				locale = if type(locale) == "string" then locale else nil,
				omp_agent = take_omp_agent,
				omp_executable = take_omp_executable,
				-- Full command so the host can honor --profile for skill roots.
				agent_command = if type(launch_command) == "string" then launch_command else nil,
				exec_mode = mode,
			}, { timeout_ms = 300000 })
			awaitable:next(function(result, err, fresh_cx)
				local wcx = fresh_cx or wcx
				local function owns_block(pane: number?, block: string?): boolean
					local info = if pane ~= nil then wcx.session:pane(pane) else nil
					return info ~= nil and info.kind == "plugin" and block ~= nil and info.block == block
				end
				local function close_loading()
					if loading_pane ~= nil and (mode ~= "swarm" or owns_block(loading_pane, LOADING_BLOCK_KIND)) then
						pcall(function()
							wcx.layout:close(loading_pane)
						end)
					end
				end
				if err ~= nil or result == nil or result.ok ~= true then
					close_loading()
					-- Surface the host's reason when it has one (worktree
					-- failure, cancellation, untrusted target) instead of
					-- always reporting an expiry.
					local detail = if type(result) == "table" and type(result.error) == "string" and result.error ~= "" then result.error else nil
					if detail == "cancelled" then
						wcx:toast("info", "Agent launch cancelled", "Preparation was cancelled, so no agent was opened.")
					elseif detail == "worktree_failed" then
						local reason = if type(result.detail) == "string" and result.detail ~= "" then result.detail
							else "The issue worktree could not be created, so no agent was opened."
						wcx:toast("error", "Could not prepare the worktree", reason)
					elseif detail == "managed_checkout_unavailable" then
						wcx:toast("error", "Managed checkout unavailable", "The home checkout could not be reserved. Retry or choose an existing local checkout.")
					elseif detail == "untrusted_or_pinned" then
						wcx:toast("error", "Agent launch blocked", "The GitLab target is not trusted or is blocked by the project pin.")
					elseif detail == "invalid_target" then
						wcx:toast("error", "Agent launch blocked", "The GitLab target is invalid, so no agent was opened.")
					elseif detail == "already_taken" then
						wcx:toast("error", "Agent launch already used", "This launch was already taken, so no second agent was opened.")
					elseif detail == "swarm_version" then
						local msg = if type(result) == "table" and type(result.detail) == "string" and result.detail ~= ""
							then result.detail
							else "Swarm needs omp ≥ 19.8.14 and Tern ≥ 1.0.4."
						wcx:toast("error", "Swarm unavailable", msg)
					elseif detail == "swarm_needs_omp" then
						wcx:toast("error", "Swarm needs omp", "The configured agent is not omp, so nothing was started.")
					elseif detail == "swarm_review_context" then
						wcx:toast("error", "Swarm review target unavailable", "Refresh the GitLab target and verify its DEV ref or published MR commits before retrying.")
					elseif detail == "swarm_preflight_failed" then
						wcx:toast("error", "Swarm preflight failed", "The issues could not be verified on this host, so no agent was opened.")
					elseif detail == "swarm_no_eligible" then
						local summary = if type(result.detail) == "string" and result.detail ~= "" then result.detail
							else "Every marked issue was held or already has existing work, so no Swarm was started."
						wcx:toast("error", "No issues admitted", summary)
					elseif detail == "swarm_flags_incomplete"
						or detail == "swarm_extension_missing"
						or detail == "swarm_data_dir"
						or detail == "swarm_requires_omp"
						or detail == "invalid_launch_id"
						or detail == "swarm_requires_loading" then
						wcx:toast("error", "Could not start swarm", "Swarm could not be prepared on this host, so no agent was opened.")
					else
						wcx:toast("error", "Agent launch expired", "The launch request was unknown, already used, or expired.")
					end
					return
				end
				local function start_failed(no_start: boolean)
					pcall(function()
						wcx.hosts:send(owner, { type = "agent_start_failed", id = id, pane = link.pane, no_start = no_start }, { timeout_ms = 5000 })
					end)
					close_loading()
				end
				local function started(agent_pane: number)
					if mode == "swarm" then
						goal_dock.started(wcx, id, link.pane, agent_pane, owner, owner_session)
					else
						pcall(function()
							wcx.hosts:send(owner, { type = "agent_started", id = id, pane = link.pane, agent_pane = agent_pane }, { timeout_ms = 5000 })
						end)
					end
				end
				-- Neither a foreign session nor a loading block closed after
				-- the take reply may start a managed agent on a different host.
				if (mode == "swarm" or result.managed_checkout == true)
					and (wcx.hosts:current().id ~= owner or wcx.sessions:current().id ~= owner_session
						or not owns_block(link.pane, origin_block)
						or ((mode == "swarm" or loading_pane ~= nil) and not owns_block(loading_pane, LOADING_BLOCK_KIND))) then
					start_failed(true)
					if mode == "swarm" then
						wcx:toast("warning", "Swarm não iniciado", "A sessão ou o painel mudou durante a preparação. Volte ao painel e tente novamente.")
					else
						wcx:toast("warning", "Agent not started", "The session or pane changed during preparation. Return to the panel and try again.")
					end
					return
				end
				if type(result.cwd) ~= "string" or result.cwd == "" then
					start_failed(true)
					wcx:toast("error", "Agent launch expired", "The launch request was unknown, already used, or expired.")
					return
				end
				if result.mode == "draft" then
					local pane, no_start = open_agent_draft(wcx, result.cwd, result.draft, link.pane, result.managed_spawn)
					if pane then
						started(pane)
						close_loading()
					else
						start_failed(no_start == true)
					end
					return
				end
				if result.mode ~= "work" or type(result.prompt) ~= "string" or result.prompt == "" then
					start_failed(true)
					wcx:toast("error", "Agent launch expired", "The launch request was unknown, already used, or expired.")
					return
				end
				local placement = wcx.settings:get("agent_placement")
				-- Swarm always uses a new tab (loading + agent), ignore agent_placement.
				local how = if mode == "swarm" or placement == "new_tab" then "tab" else "split"
				-- A picked model reaches only this final agent, as
				-- `--model` and any advertised `--thinking` on the omp
				-- command line built before the take. The default (and every
				-- non-omp launch) passes no command, so the configured
				-- agent runs exactly as before — except Swarm, which must
				-- pass --extension and --swarm-state on the omp line.
				local start_opts: { [string]: any } = { prompt = result.prompt, cwd = result.cwd, how = how }
				if mode == "swarm" then
					local ext_path = result.swarm_extension_path
					local state_path = result.swarm_state_path
					if type(ext_path) ~= "string" or type(state_path) ~= "string" then
						start_failed(true)
						wcx:toast("error", "Could not start swarm", "The host did not provide swarm paths, so no agent was opened.")
						return
					end
					local base_cmd: string? = built_command
					if base_cmd == nil then
						if type(launch_command) == "string" then
							base_cmd = launch_command
						else
							base_cmd = "omp"
						end
					end
					local multi_flags: shell_argv.SwarmMultiFlags? = nil
					if type(result.swarm_issues) == "string" and type(result.swarm_base) == "string" then
						multi_flags = {
							issues = result.swarm_issues,
							base = result.swarm_base,
							lead_branch = if type(result.swarm_lead_branch) == "string" then result.swarm_lead_branch else nil,
							triaged = result.swarm_triaged == true,
							verify_only = if type(result.swarm_verify_only) == "string" and result.swarm_verify_only ~= "" then result.swarm_verify_only else nil,
							default_branch = result.swarm_default,
						}
					end
					local binding = result.swarm_launch
					if multi_flags == nil and type(binding) ~= "table" then
						start_failed(true)
						wcx:toast("error", "Could not start swarm", "The host did not provide a bound review target, so no agent was opened.")
						return
					end
					local worker_for_cmd: string? = nil
					if worker_model ~= nil then
						worker_for_cmd = worker_model.selector
						if worker_model.effort ~= nil then
							worker_for_cmd ..= ":" .. worker_model.effort
						end
					end
					local swarm_cmd = shell_argv.append_swarm_command(base_cmd, ext_path, state_path, multi_flags, worker_for_cmd, binding)
					if swarm_cmd == nil then
						start_failed(true)
						wcx:toast("error", "Could not start swarm", "The swarm command could not be quoted safely, so no agent was opened.")
						return
					end
					start_opts.command = swarm_cmd
				elseif built_command ~= nil then
					start_opts.command = built_command
				end
				if result.managed_spawn ~= nil then
					local command = start_opts.command or normalize_agent_command(wcx.settings:get("agent_command"))
					if not command then
						start_failed(true)
						wcx:toast("error", "Could not start agent", "The configured agent command is invalid, so no agent was opened.")
						return
					end
					start_opts.command = managed_agent_command(command, result.managed_spawn)
				end
				local agent_pane: number? = nil
				local ok, start_res = pcall(function()
					return wcx.agents:start(start_opts)
				end)
				if not ok then
					start_failed(false)
					wcx:toast("error", "Could not start agent", tostring(start_res))
					return
				end
				if type(start_res) == "number" then
					agent_pane = start_res
				end
				if agent_pane == nil then
					start_failed(false)
					wcx:toast("error", "Could not start agent", "The agent did not open a pane, so nothing was started.")
					return
				end
				started(agent_pane)
				close_loading()
			end)
		end
		-- OMP work launches ask the host for the model catalog before
		-- reserving the loading block or taking the launch. Drafts and
		-- non-omp agents never ask: they take immediately, exactly as
		-- before. An unset/empty agent_command is the implicit omp
		-- default, so it asks too (omp_executable_of resolves it to
		-- the bare `omp`).
		if omp_agent and omp_executable ~= nil then
			local function on_options(reply: any?, fresh_cx: any?)
				local ocx = if fresh_cx ~= nil then fresh_cx else cx
				if reply == nil or reply.ok ~= true then
					-- A second query for the same id while the first
					-- catalog fetch is still in flight: this repeat
					-- must do nothing. The first query's reply still
					-- opens the picker, so opening nothing here and
					-- cancelling nothing keeps that request valid.
					if type(reply) == "table" and reply.error == "catalog_in_flight" then
						return
					end
					cancel_launch(ocx, id, link.pane)
					return
				end
				if reply.mode == "draft" then
					do_take(ocx, nil, "default")
					return
				end
				if reply.mode ~= "work" then
					cancel_launch(ocx, id, link.pane)
					return
				end
				local models = read_model_choices(reply.models)
				local catalog_error = if type(reply.catalog_error) == "string" then reply.catalog_error else nil
				local function after_mode(exec_mode: string, mode_cx: any?)
					local mcx = if mode_cx ~= nil then mode_cx else ocx
					local cancel_pick = function(pick_cx: any?)
						cancel_launch(if pick_cx ~= nil then pick_cx else mcx, id, link.pane)
					end
					if exec_mode == "swarm" then
						-- Orchestrator model, then worker model (fresh cx each time).
						pick_model_and_continue(
							mcx,
							link.pane,
							models,
							catalog_error,
							function(orch_model: ModelChoice?, orch_cx: any?)
								local ocx2 = if orch_cx ~= nil then orch_cx else mcx
								pick_model_and_continue(
									ocx2,
									link.pane,
									models,
									nil,
									function(worker_model: ModelChoice?, worker_cx: any?)
										do_take(
											if worker_cx ~= nil then worker_cx else ocx2,
											orch_model,
											exec_mode,
											worker_model
										)
									end,
									function(worker_cx: any?)
										cancel_launch(if worker_cx ~= nil then worker_cx else ocx2, id, link.pane)
									end,
									"Worker model"
								)
							end,
							cancel_pick,
							"Orchestrator model"
						)
					else
						pick_model_and_continue(
							mcx,
							link.pane,
							models,
							catalog_error,
							function(model: ModelChoice?, pick_cx: any?)
								do_take(if pick_cx ~= nil then pick_cx else mcx, model, exec_mode, nil)
							end,
							cancel_pick,
							"Choose a model"
						)
					end
				end
				if reply.swarm_only == true then
					-- Multi-issue: always Swarm; keep model picker only.
					after_mode("swarm", ocx)
				else
					pick_exec_mode_and_continue(
						ocx,
						link.pane,
						after_mode,
						function(mode_cx: any?)
							cancel_launch(if mode_cx ~= nil then mode_cx else ocx, id, link.pane)
						end
					)
				end
			end
			request_launch_options(cx, id, link.pane, omp_executable, command, on_options)
		else
			do_take(cx, nil, "default")
		end
		return { handled = true }
	end

	-- Explicit browser open from inside the plugin bypasses GitLab link interception.
	if #raw_url > #BYPASS_SUFFIX and string.sub(raw_url, -#BYPASS_SUFFIX) == BYPASS_SUFFIX then
		return { url = string.sub(raw_url, 1, -#BYPASS_SUFFIX - 1) }
	end

	if link.mods ~= nil and link.mods.shift then
		return nil
	end

	local base = raw_url
	local hash = string.find(base, "#", 1, true)
	if hash ~= nil then
		base = string.sub(base, 1, hash - 1)
	end
	local q = string.find(base, "?", 1, true)
	if q ~= nil then
		base = string.sub(base, 1, q - 1)
	end

	local patterns = {
		{ "mr", "^https?://([^/%?#@]+)/(.+)/%-/merge_requests/(%d+)(.*)$" },
		{ "issue", "^https?://([^/%?#@]+)/(.+)/%-/issues/(%d+)(.*)$" },
		{ "pipeline", "^https?://([^/%?#@]+)/(.+)/%-/pipelines/(%d+)(.*)$" },
		{ "job", "^https?://([^/%?#@]+)/(.+)/%-/jobs/(%d+)(.*)$" },
		{ "mr", "^https?://([^/%?#@]+)/(.+)/merge_requests/(%d+)(.*)$" },
		{ "issue", "^https?://([^/%?#@]+)/(.+)/issues/(%d+)(.*)$" },
		{ "pipeline", "^https?://([^/%?#@]+)/(.+)/pipelines/(%d+)(.*)$" },
		{ "job", "^https?://([^/%?#@]+)/(.+)/jobs/(%d+)(.*)$" },
	}
	local kind, authority, project_path, iid, tail
	for _, spec in patterns do
		local au, pr, id, tl = string.match(base, spec[2])
		if au ~= nil then
			kind, authority, project_path, iid, tail = spec[1], au, pr, id, tl
			break
		end
	end
	if kind == nil or authority == nil or project_path == nil or iid == nil or tail == nil then
		return nil
	end
	if tail ~= "" and string.sub(tail, 1, 1) ~= "/" then
		return nil
	end
	-- Same strict host/project rules as the host's agent builders
	-- (state.is_valid_host / is_valid_project_path): a link the router
	-- opens must be one the host would accept, and vice versa.
	if string.find(project_path, "..", 1, true) ~= nil or string.find(project_path, "/", 1, true) == nil then
		return nil
	end
	local host = string.lower((string.gsub(string.gsub(authority, ":443$", ""), ":80$", "")))
	if not is_valid_host(host) or not is_valid_project_path(project_path) then
		return nil
	end

	if link.pane ~= nil and cx.session:pane(link.pane) == nil then
		return nil
	end

	local has_block = false
	for _, bt in cx.session:block_types() do
		if bt.kind == BLOCK_KIND then
			has_block = true
			break
		end
	end
	if not has_block then
		return nil
	end

	local tab = ""
	if kind == "mr" then
		tab = "overview"
		if tail == "/diffs" or string.sub(tail, 1, 7) == "/diffs/" then
			tab = "changes"
		elseif tail == "/commits" or string.sub(tail, 1, 9) == "/commits/" then
			tab = "commits"
		elseif tail == "/pipelines" or string.sub(tail, 1, 11) == "/pipelines/" then
			tab = "pipelines"
		end
	end

	return {
		block = BLOCK_KIND,
		args = { host, project_path, iid, tab, kind },
	}
end)
