--!strict
-- Window-only. No projection, URL, or local challenge is retained here.
local handoff = require("./goal_handoff")
local shell_argv = require("./shell_argv")
local standalone_viewer = require("./standalone_viewer")
local M = {}
type ViewerBinding = { url: string }
type Operation = "goal_viewer_open" | "goal_viewer_close" | "goal_viewer_status"
type ViewerRequest = {
	type: Operation, id: string, pane: number, agent_pane: number, request: number,
	reopen: boolean?, recover: boolean?, local_proof: string?, reload: string?,
}
type Cli = {
	id: string, agent: number, host: number, session: number, tab: number,
	cwd: string, pid: number, session_file: string?,
}
type Launch = {
	id: string, origin: number, agent: number, host: number, session: number, tab: number,
	request: number, authorized: boolean, connected: boolean,
	phase: "ack" | "binding" | "opening" | "watch" | "recover" | "idle" | "terminal",
	observer: number?, port: string?, foreground: boolean?, moved: boolean?, explicit: boolean?, timer: any?,
	unconfirmed: boolean?, repair_history: boolean?, repaired: boolean?, cli: Cli?,
	standalone: boolean?, standalone_pid: number?, standalone_start: string?, standalone_row_pid: number?,
	last_port: string?,
}
type StandaloneCandidate = {
	id: string, pane: number, pid: number, start: string, row_pid: number,
	tab: number, session: number, host: number,
}
local launches: { [number]: Launch } = {}
local resuming: { [number]: boolean } = {}
local standalone_pending: { [number]: string } = {}
local standalone_failed: { [number]: { id: string, at: number } } = {}
local standalone_timer: any? = nil
local booted = false

local plugin_data = tostring(tern.plugin.data)
local extension_path = tostring(tern.plugin.dir) .. "/omp/swarm/index.ts"
local state_prefix = plugin_data .. "/swarm/"

-- A dismissal outlives the short VM handoff. It can only suppress automatic
-- docking; it never grants the right to open a listener.
local function dismissal(id: string): string
	return state_prefix .. id .. ".viewer-closed"
end

local function safe_id(id: any): boolean
	return type(id) == "string" and #id >= 8 and #id <= 64 and string.match(id, "^[0-9a-f]+$") ~= nil
end

local function location(cx: any, pane: number): (number?, number?, number?, string?)
	local tab = cx.session:tab_of(pane)
	if tab == nil then return nil, nil, nil, nil end
	for _, item in ipairs(cx.session:tabs()) do
		if item.id ~= tab then continue end
		for _, host in ipairs(cx.hosts:list()) do
			if table.find(host.sessions, item.session) and table.find(host.panes, pane) then
				return tab, item.session, host.id, host.kind
			end
		end
		break
	end
	return nil, nil, nil, nil
end

local function cli_location(cx: any, agent: number): (number?, number?, number?, string?)
	local pane = cx.session:pane(agent)
	if not pane or pane.kind ~= "agent" or pane.exited ~= nil or pane.floating then return nil, nil, nil, nil end
	return location(cx, agent)
end

local function standalone_location(cx: any, pane: number): (number?, number?, number?, any?)
	if not standalone_viewer.native_pane(pane) then return nil, nil, nil, nil end
	local info = cx.session:pane(pane)
	if not info or info.exited ~= nil or info.floating then return nil, nil, nil, nil end
	local tab, session, host, kind = location(cx, pane)
	if not tab or not session or not host or kind ~= "local" then return nil, nil, nil, nil end
	return tab, session, host, info
end

local function current(cx: any, run: Launch): boolean
	if launches[run.agent] ~= run then return false end
	if run.standalone then
		local tab, session, host = standalone_location(cx, run.agent)
		return tab == run.tab and session == run.session and host == run.host
	end
	local tab, session, host = cli_location(cx, run.agent)
	return tab == run.tab and session == run.session and host == run.host
end

local function has_browser(cx: any, tab: number, except: number?): boolean
	for _, pane in ipairs(cx.session:panes()) do
		if pane.kind == "browser" and pane.tab == tab and pane.pane ~= except then return true end
	end
	return false
end

-- This only locates a plausible managed CLI. The lease suffix is not
-- authorization; only the local host can authorize a fresh challenge.
local function launch_id(command: any): string?
	if type(command) ~= "string" then return nil end
	local body, marker = string.match(command, "^(.*) # tern%-glab%-lease:([0-9a-f]+)$")
	if not body or not marker or #marker ~= 32 or string.find(body, "[%c$`]") then return nil end
	local argv = shell_argv.shell_tokenize(body)
	if not argv or #argv < 5 or shell_argv.basename(argv[1]) ~= "omp"
		or (argv[1] ~= "omp" and string.sub(argv[1], 1, 1) ~= "/")
		or shell_argv.join_command(argv) ~= body then return nil end
	local id: string? = nil
	for i = 2, #argv do
		local arg = argv[i]
		if arg == "--" or string.sub(arg, 1, 14) == "--swarm-state="
			or arg == "--extension=" .. extension_path or arg == "-e=" .. extension_path then return nil end
		if arg == "--extension" or arg == "-e" then
			local path = argv[i + 1]
			if not path or string.sub(path, 1, 1) == "-"
				or (path == extension_path and (arg ~= "--extension" or argv[i + 2] ~= "--swarm-state")) then return nil end
		end
		if arg == "--swarm-state" then
			local path = argv[i + 1]
			if id or argv[i - 2] ~= "--extension" or argv[i - 1] ~= extension_path or not path
				or string.sub(extension_path, 1, 1) ~= "/" or string.sub(path, 1, 1) ~= "/"
				or string.sub(path, 1, #state_prefix) ~= state_prefix then return nil end
			id = string.match(string.sub(path, #state_prefix + 1), "^([0-9a-f]+)%.json$")
			if not safe_id(id) then return nil end
		end
	end
	return id
end

local function candidate(cx: any, row: any): Cli?
	if type(row.pane) ~= "number" or type(row.pid) ~= "number" or row.pid <= 0 or row.pid % 1 ~= 0
		or row.state == "exited" or type(row.cwd) ~= "string" or string.sub(row.cwd, 1, 1) ~= "/"
		or string.find(row.cwd, "%c") then return nil end
	local id = launch_id(row.command)
	if not id then return nil end
	local tab, session, host, kind = cli_location(cx, row.pane)
	if not tab or not session or not host or kind ~= "local" then return nil end
	return { id = id, agent = row.pane, tab = tab, session = session, host = host, cwd = row.cwd, pid = row.pid,
		session_file = row.omp_session_file }
end

local function agent_row(cx: any, pane: number): any
	for _, row in ipairs(cx.agents:list()) do
		if row.pane == pane then return row end
	end
	return nil
end

local function standalone_window(cx: any): string?
	local ok, key = pcall(function() return cx:window_key() end)
	return if ok and type(key) == "string" and string.match(key, "^%d*$") then key else nil
end

local function standalone_row_pid(row: any): number?
	if type(row) ~= "table" or type(row.pane) ~= "number" or row.state == "exited"
		or type(row.pid) ~= "number" or row.pid <= 0 or row.pid % 1 ~= 0 then return nil end
	return row.pid
end

local function standalone_candidate(cx: any, pane: number): StandaloneCandidate?
	local tab, session, host, info = standalone_location(cx, pane)
	if not tab or not session or not host or not info then return nil end
	local row_pid = standalone_row_pid(agent_row(cx, pane))
	if not row_pid then return nil end
	local key = standalone_window(cx)
	if not key then return nil end
	local rec = standalone_viewer.read_record(pane)
	if rec == nil then return nil end
	if rec.pane ~= pane or rec.window ~= key then return nil end
	if not standalone_viewer.ancestry(rec.pid, row_pid, rec.start) then return nil end
	return { id = rec.id, pane = pane, pid = rec.pid, start = rec.start, row_pid = row_pid,
		tab = tab, session = session, host = host }
end

local function matches_standalone(cx: any, run: Launch): boolean
	if run.standalone ~= true then return false end
	local tab, session, host, info = standalone_location(cx, run.agent)
	if not tab or not session or not host or not info or tab ~= run.tab or session ~= run.session or host ~= run.host then
		return false
	end
	local row_pid = standalone_row_pid(agent_row(cx, run.agent))
	if not row_pid or row_pid ~= run.standalone_row_pid then return false end
	local key = standalone_window(cx)
	if not key then return false end
	local rec = standalone_viewer.read_record(run.agent)
	if rec == nil then return false end
	if rec.id ~= run.id or rec.pane ~= run.agent or rec.pid ~= run.standalone_pid
		or rec.start ~= run.standalone_start or rec.window ~= key then return false end
	return standalone_viewer.ancestry(rec.pid, row_pid, rec.start)
end

local function matches_cli(cx: any, cli: Cli): boolean
	local row = agent_row(cx, cli.agent)
	return row ~= nil and row.state ~= "exited" and row.pid == cli.pid and row.cwd == cli.cwd
		and (cli.session_file == nil or row.omp_session_file == cli.session_file) and launch_id(row.command) == cli.id
end

local function eligible(cx: any, run: Launch): boolean
	return current(cx, run) and (not run.foreground or (not run.moved and cx.session:focused() == run.agent))
		and run.observer == nil and (run.explicit == true or not has_browser(cx, run.tab, nil))
end

local function cancel_timer(run: Launch)
	if run.timer ~= nil then run.timer:cancel(); run.timer = nil end
end

local function send(cx: any, run: Launch, op: Operation, callback: ((any, any, any) -> ())?, reload: string?)
	local target: any = if run.standalone and run.host then run.host else "local"
	local request = run.request
	local data: ViewerRequest = { type = op, id = run.id, pane = run.origin, agent_pane = run.agent, request = request, reload = reload }
	if op == "goal_viewer_open" then
		run.unconfirmed = true
		if request > 1 then data.reopen = true end
		if run.phase == "recover" then data.recover = true end
		if request == 1 or data.recover then
			-- Only the local window can consume this one-use daemon challenge.
			local ok, proof = pcall(tern.fs.read, plugin_data .. "/viewer-local-" .. run.id, 64)
			if ok and type(proof) == "string" and #proof == 32 and string.match(proof, "^[0-9a-f]+$") then
				data.local_proof = proof
			end
		end
	end
	local ok, pending = pcall(function()
		return cx.hosts:send(target, data, { timeout_ms = if op == "goal_viewer_open" then 10000 else 4000 })
	end)
	if callback == nil then return end
	if not ok or pending == nil then callback(nil, true, cx); return end
	pending:next(function(reply, err, fresh)
		if launches[run.agent] ~= run or run.request ~= request then return end
		if op == "goal_viewer_open" and not err and type(reply) == "table" then run.unconfirmed = nil end
		callback(reply, err, fresh)
	end)
end

local reasons: { [string]: string } = {
	remote = "O fluxo requer o Tern no desktop local.",
	authorization = "Não foi possível confirmar a autorização local do fluxo.",
	runtime = "O serviço requer o Node local com suporte a permissões.",
	bundle = "Faltam arquivos do visualizador. Reinstale o pacote completo.",
	service = "O serviço do fluxo não iniciou. Confira as permissões do Node.",
	browser = "O navegador integrado não iniciou. Confira se o WebKit está instalado.",
	browser_api = "O Tern não aceitou o pedido de abertura do painel.",
	browser_unsupported = "Esta janela do Tern não permite um painel de navegador integrado.",
	browser_owner = "O Tern não encontrou a CLI nesta janela.",
	browser_timeout = "O navegador integrado demorou demais para responder.",
	browser_changed = "O painel foi fechado, movido ou usado para outra página.",
	browser_layout = "O Tern não conseguiu encaixar o painel ao lado da CLI.",
	subscription = "O navegador não conectou ao fluxo local.",
	stale = "O prazo de atualização do painel expirou.",
	disconnected = "A conexão com o painel foi interrompida.",
}

local function unavailable(cx: any, run: Launch, reason: string)
	if not reasons[reason] then reason = "service" end
	if reason == "authorization" or reason == "remote" then run.authorized = false end
	-- Only a fixed category leaves this boundary. Never log the request,
	-- service output, Browser reply, launch id or private binding.
	tern.log.warn("Swarm viewer: " .. reason)
	if not current(cx, run) then return end
	local next_step = if not run.authorized then "Acompanhe a execução na CLI."
		elseif run.observer then "Feche só o painel e use GitLab: Reabrir fluxo do Swarm na paleta."
		else "Na CLI do Swarm, use GitLab: Reabrir fluxo do Swarm na paleta."
	cx:toast("warning", "Fluxo do Swarm indisponível", reasons[reason] .. " " .. next_step)
end

local function binding_port(binding: any): string?
	if type(binding) ~= "table" or type(binding.url) ~= "string" then return nil end
	local port, key = string.match(binding.url, "^http://127%.0%.0%.1:([1-9]%d*)/#([0-9a-f]+)$")
	return if port and #port <= 5 and (tonumber(port) :: number) <= 65535 and key and #key == 64 then port else nil
end

local function right_sibling(node: any, agent: number, observer: number): boolean
	if not node or not node.split then return false end
	return (node.split == "right" and node[1].pane == agent and node[2].pane == observer)
		or right_sibling(node[1], agent, observer) or right_sibling(node[2], agent, observer)
end

local function docked(cx: any, run: Launch): boolean
	if not run.observer then return false end
	local pane = cx.session:pane(run.observer)
	if not pane or pane.kind ~= "browser" or pane.tab ~= run.tab or pane.floating then return false end
	local tree = cx.session:layout(run.tab)
	return tree ~= nil and right_sibling(tree.root, run.agent, run.observer)
end

-- Same driven document, not merely a Browser displaying a loopback URL.
local function same_panel(cx: any, run: Launch): boolean
	if not run.port or not run.observer or not run.authorized or not current(cx, run) or not docked(cx, run) then return false end
	local page = cx.session:read(run.observer)
	-- Our own recovery goto leaves a scrubbed Back entry. It does not
	-- disqualify F5 on the new port; following Back changes the URL and
	-- creates a Forward entry, neither of which we will authorize.
	return page ~= nil and page.driven and (not page.back or run.repair_history == true) and not page.forward
		and not page.loading and not page.error and page.url == "http://127.0.0.1:" .. run.port .. "/"
end

-- A CLI can leave its Browser behind. Without the sibling relationship
-- require the original tab, session, host, driven document and live port.
local function owned_observer(cx: any, run: Launch, observer: number, port: string?): boolean
	if not port then return false end
	local pane = cx.session:pane(observer)
	if not pane or pane.kind ~= "browser" or pane.tab ~= run.tab or pane.floating then return false end
	local tab, session, host = location(cx, observer)
	if tab ~= run.tab or session ~= run.session or host ~= run.host then return false end
	local tree = cx.session:layout(run.tab)
	local page = cx.session:read(observer)
	if not tree or not page or page.loading or page.error or page.forward then return false end
	if not right_sibling(tree.root, run.agent, observer) then
		if not run.standalone or cx.session:tab_of(run.agent) == tab or not page.driven or run.port ~= port then return false end
	end
	if page.url ~= "http://127.0.0.1:" .. port .. "/" then return false end
	if page.back and not run.repair_history then return false end
	return true
end

local function hand_back(cx: any, run: Launch)
	-- The driver belongs to the block, not its current URL. A Back or
	-- user navigation must not leave automated dialog policy on that tab.
	local block = run.observer
	if not block or not run.port or launches[run.agent] ~= run then return end
	run.last_port = run.port
	run.port = nil
	local pane = cx.session:pane(block)
	if not pane or pane.kind ~= "browser" or pane.tab ~= run.tab or pane.floating then return end
	local tab, session, host = location(cx, block)
	if tab ~= run.tab or session ~= run.session or host ~= run.host then return end
	local metadata = cx.session:read(block)
	if metadata and metadata.driven then
		pcall(function() cx.browser:call({ op = "release", block = block }) end)
	end
end

local function release(cx: any, run: Launch)
	cancel_timer(run)
	run.phase = "idle"
	if run.request > 0 then send(cx, run, "goal_viewer_close", nil) end
	hand_back(cx, run)
	if run.observer and not cx.session:pane(run.observer) then run.observer = nil end
end

-- Remove one standalone launch (record gone, replaced, pane exited). Close
-- the observer only while it is still our unchanged viewer; never a page
-- the user navigated or moved elsewhere.
local function standalone_revoke(cx: any, run: Launch)
	if run.standalone ~= true then release(cx, run); return end
	local observer, port = run.observer, run.port or run.last_port
	local owned = observer ~= nil and owned_observer(cx, run, observer, port)
	if standalone_pending[run.agent] == run.id then standalone_pending[run.agent] = nil end
	standalone_failed[run.agent] = nil
	release(cx, run)
	if launches[run.agent] == run then launches[run.agent] = nil end
	if owned and observer ~= nil and cx.session:pane(observer) ~= nil then
		pcall(function() cx.layout:close(observer) end)
	end
end

local watch: (Launch) -> ()

-- Called only on a host-confirmed, previously subscribed service loss.
-- There is no Browser open/focus operation here. Consume a fresh local
-- challenge and navigate only if the very same app still reports EOF.
local function recover(cx: any, run: Launch)
	if run.standalone and not matches_standalone(cx, run) then standalone_revoke(cx, run); return end
	if run.repaired or not same_panel(cx, run) then release(cx, run); return end
	run.phase = "recover"
	local function pending(): boolean
		return launches[run.agent] == run and run.phase == "recover"
	end
	local function fail(fresh: any, reason: string)
		if run.standalone and not matches_standalone(fresh, run) then standalone_revoke(fresh, run); return end
		release(fresh, run)
		unavailable(fresh, run, reason)
	end
	run.timer = tern.timer(12000, function(fresh)
		if pending() then fail(fresh, "browser_timeout") end
	end)
	local function disconnected(fresh: any, done: (any, any, any) -> ())
		local ok, lookup = pcall(function()
			return fresh.browser:call({ op = "snapshot", block = run.observer,
				root = '#viewer[data-subscribed="true"][data-feed="disconnected"]', depth = 1 })
		end)
		if not ok or not lookup then fail(fresh, "browser_api"); return end
		lookup:next(function(result, err, ready)
			if not pending() then return end
			if not same_panel(ready, run) then release(ready, run); return end
			done(result, err, ready)
		end)
	end
	local function bind(fresh: any)
		run.repaired = true
		run.request += 1
		send(fresh, run, "goal_viewer_open", function(reply, refused, ready)
			if not pending() then return end
			if not same_panel(ready, run) then release(ready, run); return end
			if not refused and reply and reply.error == "terminal" then
				cancel_timer(run)
				run.phase = "terminal"
				hand_back(ready, run)
				return
			end
			local binding = not refused and reply and reply.ok and reply.binding
			local port = binding_port(binding)
			if not port or port == run.port then fail(ready, if reply and reply.error then reply.error else "service"); return end
			disconnected(ready, function(result, err, before)
				if err or not result or not result.ok then release(before, run); return end
				local called, navigating = pcall(function()
					return before.browser:call({ op = "goto", block = run.observer, url = binding.url })
				end)
				if not called or not navigating then fail(before, "browser_api"); return end
				navigating:next(function(answer, failure, after)
					if not pending() then return end
					if failure or not answer or not answer.ok then fail(after, "browser_api"); return end
					cancel_timer(run)
					run.port = port
					run.last_port = port
					run.repair_history = true
					run.phase = "watch"
					watch(run)
				end)
			end)
		end)
	end
	-- Host exit and WebKit EOF are independent. Only the read-only check
	-- may repeat. Never repeat a navigation or replace a reloaded shell.
	local deadline = tern.now() + 3000
	local function check(fresh: any)
		if not pending() then return end
		if run.standalone and not matches_standalone(fresh, run) then standalone_revoke(fresh, run); return end
		if not same_panel(fresh, run) then release(fresh, run); return end
		disconnected(fresh, function(result, err, ready)
			if not err and result and result.ok then
				bind(ready)
			elseif tern.now() < deadline and result and result.error and result.error.kind == "not_found" then
				tern.timer(200, check)
			else
				release(ready, run)
			end
		end)
	end
	check(cx)
end

-- F5 keeps the same driven Browser, port and launch. Only authorize the
-- particular pending HTTP response visible in this exact pane. No navigation,
-- stored token, user focus change or hard-repair attempt is involved.
local function confirm_reload(cx: any, run: Launch, tag: string)
	if #tag ~= 32 or not string.match(tag, "^[0-9a-f]+$") or not same_panel(cx, run) then return end
	local request = run.request
	local ok, lookup = pcall(function()
		return cx.browser:call({ op = "snapshot", block = run.observer,
			root = '#viewer[data-reload="' .. tag .. '"][data-subscribed="false"]', depth = 1 })
	end)
	if not ok or not lookup then return end
	lookup:next(function(result, err, fresh)
		if not err and result and result.ok and run.phase == "watch" and run.request == request and same_panel(fresh, run) then
			send(fresh, run, "goal_viewer_status", nil, tag)
		end
	end)
end

-- A connected observer may disappear independently of the CLI. A terminal
-- reader keeps its last copy. Never close a page the user may have repurposed.
watch = function(run: Launch)
	run.timer = tern.timer(2000, function(cx)
		run.timer = nil
		if launches[run.agent] ~= run or run.phase ~= "watch" then return end
		if not current(cx, run) then
			if run.standalone then standalone_revoke(cx, run) else release(cx, run) end
			return
		end
		if run.standalone and not matches_standalone(cx, run) then standalone_revoke(cx, run); return end
		if not docked(cx, run) then release(cx, run); return end
		send(cx, run, "goal_viewer_status", function(reply, err, fresh)
			if run.phase ~= "watch" then return end
			if run.standalone and not matches_standalone(fresh, run) then standalone_revoke(fresh, run); return end
			-- Only the owner can confirm transport loss. Slow data and a
			-- missing status response cannot start or stop a listener.
			if err or type(reply) ~= "table" then watch(run); return end
			local status = if reply.ok == true then reply.status else nil
			if status == "lost" then
				recover(fresh, run)
			elseif status == "terminal" then
				run.phase = "terminal"
				hand_back(fresh, run)
			elseif status == "connected" or status == "waiting" then
				run.connected = run.connected or status == "connected"
				if reply.detached and run.observer and current(fresh, run) then
					local page = fresh.session:read(run.observer)
					if page and not page.loading and (not page.driven or page.forward or (page.back and not run.repair_history)
						or page.url ~= "http://127.0.0.1:" .. run.port .. "/") then
						release(fresh, run)
						return
					end
				end
				if type(reply.reload) == "string" then confirm_reload(fresh, run, reply.reload) end
				watch(run)
			else
				if run.standalone and not matches_standalone(fresh, run) then standalone_revoke(fresh, run); return end
				release(fresh, run)
				unavailable(fresh, run, if reply.error == "authorization" then "authorization"
					elseif status == "stale" then "stale" elseif run.connected then "disconnected" else "subscription")
			end
		end)
	end)
end

-- Only touch the new, still-owned widget. The app scrubs the one-use
-- fragment as soon as it loads, sometimes before the native reply arrives.
local function owned_panel(cx: any, run: Launch, answer: any, url: string, parked: boolean): number?
	if type(answer) ~= "table" or answer.url ~= url or type(answer.block) ~= "number" then return nil end
	local pane = answer.block
	local page = cx.session:pane(pane)
	if not page or page.kind ~= "browser" then return nil end
	local content = cx.session:read(pane)
	if not content or not content.driven or content.back or content.forward
		or (content.url ~= url and content.url ~= string.match(url, "^([^#]+)#")) then return nil end
	if parked then return if page.parked then pane else nil end
	if not page.floating or page.tab ~= run.tab then return nil end
	local layout = cx.session:layout(run.tab)
	if not layout then return nil end
	for _, float in layout.floats do
		if float.pane == pane and float.over == run.agent and float.corner == "br" then return pane end
	end
	return nil
end

local function browser_failure(result: any): string
	local err = if type(result) == "table" then result.error else nil
	local kind = if type(err) == "table" then err.kind else nil
	if kind == "unsupported" then return "browser_unsupported" end
	if kind == "not_found" then return "browser_owner" end
	if kind == "failed" then return "browser" end
	return "browser_api"
end

local function open_goal_viewer(cx: any, launch_id: string, agent_pane: number, binding: ViewerBinding)
	local run = launches[agent_pane]
	if run == nil or run.id ~= launch_id then return end
	if not eligible(cx, run) then release(cx, run); return end
	local request = run.request
	run.phase = "opening"
	-- For a background CLI, start the Browser parked so it can mount
	-- without revealing its owner. Neither placement takes focus.
	local parked = cx.session:focused() ~= agent_pane
	local ok, opening = pcall(function()
		return cx.browser:call({ op = "open", owner = agent_pane, url = binding.url, show = not parked })
	end)
	if not ok or opening == nil then release(cx, run); unavailable(cx, run, "browser_api"); return end
	local function awaiting(): boolean
		return launches[agent_pane] == run and run.request == request and run.phase == "opening"
	end
	-- Tern itself closes an unmounted page after ten seconds.
	run.timer = tern.timer(12000, function(fresh)
		if not awaiting() then return end
		run.timer = nil
		release(fresh, run)
		unavailable(fresh, run, "browser_timeout")
	end)
	opening:next(function(result, err, fresh)
		local answer = if err == nil and type(result) == "table" then result.ok else nil
		local pane = owned_panel(fresh, run, answer, binding.url, parked)
		local standalone_ok = run.standalone ~= true or matches_standalone(fresh, run)
		if not awaiting() or not current(fresh, run) or (run.cli and not matches_cli(fresh, run.cli))
			or (run.standalone and not standalone_ok)
			or (not run.explicit and has_browser(fresh, run.tab, pane)) then
			if pane then fresh.layout:close(pane) end
			if awaiting() then
				if run.standalone and not standalone_ok then standalone_revoke(fresh, run)
				else release(fresh, run) end
			end
			return
		end
		cancel_timer(run)
		if not pane then
			release(fresh, run)
			unavailable(fresh, run, if answer then "browser_changed" else browser_failure(result))
			return
		end
		local placed = if parked then fresh.layout:move(pane, agent_pane, "right", { focus = false })
			else fresh.layout:dock(pane, agent_pane, "right", { focus = false })
		if not placed then
			fresh.layout:close(pane)
			release(fresh, run)
			unavailable(fresh, run, "browser_layout")
			return
		end
		run.observer = pane
		run.port = binding_port(binding)
		run.last_port = run.port
		if run.explicit or run.cli then pcall(tern.fs.remove, dismissal(run.id)) end
		run.repair_history = nil
		run.cli = nil
		run.phase = "watch"
		watch(run)
	end)
end

local resume: (any, Cli, Launch?, boolean) -> ()
local standalone_authorize: (any, StandaloneCandidate, Launch?, boolean) -> ()

local function verified_cli(cx: any, pane: number): Cli?
	local row = agent_row(cx, pane)
	return if row then candidate(cx, row) else nil
end

local function open_failed(cx: any, run: Launch, reason: string, manual: boolean)
	if reason == "authorization" and manual and eligible(cx, run) then
		if run.standalone then
			local cand = standalone_candidate(cx, run.agent)
			if cand and cand.id == run.id then
				run.authorized = false
				standalone_authorize(cx, cand, run, true)
				return
			end
		else
			local cli = verified_cli(cx, run.agent)
			if cli and cli.id == run.id then
				run.authorized = false
				resume(cx, cli, run, true)
				return
			end
		end
	end
	unavailable(cx, run, reason)
end

-- Reconcile a lost binding reply or an idle reload without opening a
-- listener. A handoff at slot zero gets a fresh proof from status first.
local function sync_idle(cx: any, run: Launch, done: (any, any, any) -> ())
	run.phase = "binding"
	send(cx, run, if run.request == 0 then "goal_viewer_status" else "goal_viewer_close", function(reply, err, fresh)
		if run.phase ~= "binding" then return end
		if not err and type(reply) == "table" and reply.error == "not_admitted" and run.request > 0 then
			run.request -= 1
			sync_idle(fresh, run, done)
			return
		end
		run.phase = "idle"
		if not err and type(reply) == "table" and reply.ok == true then
			run.unconfirmed = nil
			if reply.status == "terminal" then run.phase = "terminal" end
		end
		done(reply, err, fresh)
	end)
end

local function request_view(cx: any, run: Launch, manual: boolean)
	if not run.authorized or not eligible(cx, run) or (run.cli and not matches_cli(cx, run.cli)) then return end
	if run.unconfirmed then
		sync_idle(cx, run, function(reply, err, fresh)
			if not err and type(reply) == "table" and reply.ok == true then
				if run.phase == "idle" then request_view(fresh, run, manual) end
			else
				open_failed(fresh, run, if not err and type(reply) == "table" and reply.error == "authorization"
					then "authorization" else "service", manual)
			end
		end)
		return
	end
	run.connected = false
	run.request += 1
	run.phase = "binding"
	send(cx, run, "goal_viewer_open", function(reply, err, fresh)
		if run.phase ~= "binding" then return end
		local standalone_ok = run.standalone ~= true or matches_standalone(fresh, run)
		if not eligible(fresh, run) or (run.cli and not matches_cli(fresh, run.cli)) or not standalone_ok then
			if run.standalone and not standalone_ok then standalone_revoke(fresh, run)
			else release(fresh, run) end
			return
		end
		if not err and type(reply) == "table" and reply.error == "terminal" then
			run.phase = "terminal"
			fresh:toast("info", "Swarm encerrado", "O relatório final fica na CLI.")
			return
		end
		local binding = if not err and type(reply) == "table" and reply.ok == true then reply.binding else nil
		if binding_port(binding) then
			open_goal_viewer(fresh, run.id, run.agent, binding)
			return
		end
		if run.standalone and not matches_standalone(fresh, run) then standalone_revoke(fresh, run); return end
		release(fresh, run)
		local reason = if not err and type(reply) == "table" and type(reply.error) == "string" then reply.error else "service"
		open_failed(fresh, run, reason, manual)
	end)
end

standalone_authorize = function(cx: any, cand: StandaloneCandidate, known: Launch?, manual: boolean)
	if standalone_pending[cand.pane] ~= nil then return end
	standalone_pending[cand.pane] = cand.id
	if manual then standalone_failed[cand.pane] = nil end
	local ok, pending = pcall(function()
		return cx.hosts:send(cand.host, {
			type = "standalone_viewer_authorize", id = cand.id, pane = cand.pane, pid = cand.pid, start = cand.start,
		}, { timeout_ms = 5000 })
	end)
	if not ok or pending == nil then
		standalone_pending[cand.pane] = nil
		if not manual then standalone_failed[cand.pane] = { id = cand.id, at = tern.now() } end
		return
	end
	pending:next(function(reply, err, fresh)
		if standalone_pending[cand.pane] ~= cand.id then return end
		standalone_pending[cand.pane] = nil
		if launches[cand.pane] ~= known then return end
		if err ~= nil or type(reply) ~= "table" or reply.ok ~= true
			or type(reply.request) ~= "number" or reply.request < 0 or reply.request % 1 ~= 0 then
			local authorization = type(reply) == "table" and reply.error == "authorization"
			if not manual then
				standalone_failed[cand.pane] = { id = cand.id, at = tern.now() }
			elseif authorization then
				fresh:toast("warning", "Fluxo do Swarm indisponível", reasons.authorization)
			end
			return
		end
		local now = standalone_candidate(fresh, cand.pane)
		if not now or now.id ~= cand.id or now.pid ~= cand.pid or now.start ~= cand.start
			or now.row_pid ~= cand.row_pid or now.tab ~= cand.tab or now.session ~= cand.session or now.host ~= cand.host then
			if not manual then standalone_failed[cand.pane] = { id = cand.id, at = tern.now() }
			else fresh:toast("warning", "Fluxo do Swarm indisponível", reasons.authorization) end
			return
		end
		local run = known
		if run == nil then
			run = { id = cand.id, origin = cand.pane, agent = cand.pane, tab = cand.tab, host = cand.host,
				session = cand.session, request = reply.request, authorized = true, connected = false, phase = "idle",
				standalone = true, standalone_pid = cand.pid, standalone_start = cand.start,
				standalone_row_pid = cand.row_pid }
			launches[cand.pane] = run
		else
			if launches[cand.pane] ~= run or run.phase ~= "idle" or run.observer ~= nil then return end
			run.tab, run.host, run.session = cand.tab, cand.host, cand.session
			run.request = reply.request
			run.authorized = true
			run.connected = false
			run.standalone_pid, run.standalone_start, run.standalone_row_pid = cand.pid, cand.start, cand.row_pid
			run.cli = nil
		end
		if run == nil then return end
		run.unconfirmed, run.foreground = nil, nil
		if manual then run.explicit = true end
		request_view(fresh, run, manual)
	end)
end

local function standalone_relevant(cx: any): boolean
	for _, run in pairs(launches) do
		if run.standalone then return true end
	end
	local pane = cx.session:focused()
	if not pane then return false end
	local focused_run = launches[pane]
	if focused_run and not focused_run.standalone then return false end
	local tab, session, host, info = standalone_location(cx, pane)
	if not tab or not session or not host or not info then return false end
	return info.kind == "agent" or info.kind == "terminal"
end

local function standalone_check(cx: any)
	local stale: { Launch } = {}
	for pane, run in pairs(launches) do
		if run.standalone and launches[pane] == run and not matches_standalone(cx, run) then
			table.insert(stale, run)
		end
	end
	for _, run in ipairs(stale) do standalone_revoke(cx, run) end
	local pane = cx.session:focused()
	if not pane or resuming[pane] or standalone_pending[pane] ~= nil then return end
	local run = launches[pane]
	if run then
		if run.standalone and not run.authorized and run.phase == "idle" and run.observer == nil then
			local cand = standalone_candidate(cx, pane)
			if cand and cand.id == run.id and not tern.fs.exists(dismissal(cand.id)) then
				local failed = standalone_failed[pane]
				if not failed or failed.id ~= cand.id or tern.now() - failed.at >= 5000 then
					standalone_authorize(cx, cand, run, false)
				end
			end
		end
		return
	end
	local cand = standalone_candidate(cx, pane)
	if not cand then standalone_failed[pane] = nil; return end
	local failed = standalone_failed[pane]
	if failed and failed.id == cand.id and tern.now() - failed.at < 5000 then return end
	if tern.fs.exists(dismissal(cand.id)) then return end
	if has_browser(cx, cand.tab, nil) then return end
	standalone_authorize(cx, cand, nil, false)
end

local function standalone_kick(cx: any, delay: number?)
	if not booted then return end
	if standalone_timer ~= nil then
		standalone_timer:cancel()
		standalone_timer = nil
	end
	if not standalone_relevant(cx) then return end
	standalone_timer = tern.timer(delay or 10, function(fresh)
		standalone_timer = nil
		if not booted then return end
		standalone_check(fresh)
		if standalone_relevant(fresh) then standalone_kick(fresh, 500) end
	end)
end

resume = function(cx: any, cli: Cli, known: Launch?, manual: boolean)
	if resuming[cli.agent] or launches[cli.agent] ~= known or (not known and has_browser(cx, cli.tab, nil)) then return end
	local function denied(fresh: any)
		if not manual then return end
		if known then
			unavailable(fresh, known, "authorization")
		else
			fresh:toast("warning", "Fluxo do Swarm indisponível", reasons.authorization)
		end
	end
	local ok, pending = pcall(function()
		return cx.hosts:send("local", { type = "goal_viewer_resume", id = cli.id, agent_pane = cli.agent, cwd = cli.cwd },
			{ timeout_ms = 5000 })
	end)
	if not ok or not pending then denied(cx); return end
	resuming[cli.agent] = true
	pending:next(function(reply, err, fresh)
		resuming[cli.agent] = nil
		if launches[cli.agent] ~= known then return end
		local tab, session, host, kind = cli_location(fresh, cli.agent)
		if tab ~= cli.tab or session ~= cli.session or host ~= cli.host or kind ~= "local" or not matches_cli(fresh, cli) then return end
		if err or type(reply) ~= "table" or reply.ok ~= true or type(reply.pane) ~= "number"
			or reply.pane <= 0 or reply.pane % 1 ~= 0 or reply.pane == cli.agent then denied(fresh); return end
		local run: Launch = known or { id = cli.id, origin = reply.pane, agent = cli.agent, tab = cli.tab, host = cli.host,
			session = cli.session, request = 0, authorized = true, connected = false, phase = "idle" }
		run.origin = reply.pane
		run.request = 0
		run.unconfirmed, run.foreground = nil, nil
		run.authorized, run.cli = true, cli
		launches[cli.agent] = run
		request_view(fresh, run, false)
	end)
end

-- Persist pane identity and counters across a VM replacement, not a URL,
-- CLI command/session path, or local challenge. Idle is knowledge too:
-- a known absent observer is not an orphan to auto-open.
local function window_record(cx: any): string?
	if not cx then return nil end
	local key = cx:window_key()
	return if type(key) == "string" and string.match(key, "^%d*$") then "viewer-window-" .. key else nil
end

tern.on("unload", function(cx)
	local name = window_record(cx)
	if not name then return end
	local rows = {}
	for _, run in pairs(launches) do
		if run.phase ~= "ack" then
			table.insert(rows, { id = run.id, agent = run.agent, origin = run.origin, observer = run.observer,
				host = run.host, session = run.session, tab = run.tab, request = run.request,
				authorized = run.authorized, connected = run.connected, unconfirmed = run.unconfirmed,
				port = if run.phase == "watch" or run.phase == "recover" then run.port else nil,
				last_port = run.last_port,
				recovering = run.phase == "recover", terminal = run.phase == "terminal",
				repair_history = run.repair_history, repaired = run.repaired,
				standalone = run.standalone == true, standalone_pid = run.standalone_pid,
				standalone_start = run.standalone_start, standalone_row_pid = run.standalone_row_pid })
		end
	end
	if #rows > 0 then handoff.put(name, rows) end
end)

tern.timer(100, function(cx)
	local name = window_record(cx)
	local rows = if name then handoff.take(name) else nil
	local known = {}
	for _, row in ipairs(rows or {}) do
		if type(row) ~= "table" or not safe_id(row.id) or type(row.agent) ~= "number" or launches[row.agent]
			or type(row.origin) ~= "number" or type(row.tab) ~= "number" or type(row.request) ~= "number"
			or row.request < 0 or row.request % 1 ~= 0 then continue end
		local is_standalone = row.standalone == true
		if is_standalone and (row.origin ~= row.agent or type(row.standalone_pid) ~= "number"
			or type(row.standalone_start) ~= "string" or type(row.standalone_row_pid) ~= "number") then continue end
		local tab: number?, session: number?, host: number?, kind: string?
		if is_standalone then
			tab, session, host = standalone_location(cx, row.agent)
			kind = if tab then "local" else nil
			if not tab and type(row.observer) == "number" then
				tab, session, host, kind = location(cx, row.observer)
			end
		else
			tab, session, host, kind = cli_location(cx, row.agent)
		end
		if not tab or session ~= row.session or host ~= row.host or kind ~= "local" then continue end
		known[row.agent] = row.id
		local panel = if type(row.observer) == "number" then cx.session:pane(row.observer) else nil
		local run: Launch = {
			id = row.id, host = row.host, session = row.session, agent = row.agent, origin = row.origin,
			observer = if panel and panel.kind == "browser" then row.observer else nil,
			tab = row.tab, request = row.request,
			authorized = if is_standalone then row.authorized == true
				else row.authorized == true or (row.authorized == nil and type(row.port) == "string"),
			connected = row.connected == true,
			phase = if row.terminal == true then "terminal" else "idle",
			unconfirmed = row.unconfirmed == true, repaired = row.repaired == true or row.repair_history == true,
			repair_history = row.repair_history == true,
			standalone = is_standalone,
			standalone_pid = if is_standalone then row.standalone_pid else nil,
			standalone_start = if is_standalone then row.standalone_start else nil,
			standalone_row_pid = if is_standalone then row.standalone_row_pid else nil,
			last_port = if type(row.last_port) == "string" and #row.last_port <= 5
				and string.match(row.last_port, "^[1-9]%d*$")
				and (tonumber(row.last_port) :: number) <= 65535 then row.last_port else nil,
		}
		if type(row.port) == "string" and #row.port <= 5 and string.match(row.port, "^[1-9]%d*$")
			and (tonumber(row.port) :: number) <= 65535 then
			run.port = row.port
			run.last_port = row.port
		end
		launches[run.agent] = run
		if is_standalone and not matches_standalone(cx, run) then
			run.authorized = false
			standalone_revoke(cx, run)
			continue
		end
		if run.phase == "terminal" then continue end
		if not row.recovering and run.authorized and run.request > 0 and run.port and tab == run.tab and docked(cx, run) then
			run.phase = "watch"
			watch(run)
		else
			hand_back(cx, run)
			run.tab = tab
			if run.authorized then
				run.unconfirmed = true
				sync_idle(cx, run, function(reply, err, fresh)
					if not err and type(reply) == "table" and reply.error == "authorization" then run.authorized = false end
					if run.standalone and run.authorized and run.phase == "idle" and run.observer == nil
						and launches[run.agent] == run and not tern.fs.exists(dismissal(run.id))
						and matches_standalone(fresh, run) then
						request_view(fresh, run, false)
					end
				end)
			end
		end
	end

	booted = true
	for _, row in ipairs(cx.agents:list()) do
		if launches[row.pane] then continue end
		local cli = candidate(cx, row)
		if cli and known[cli.agent] ~= cli.id and not tern.fs.exists(dismissal(cli.id)) then
			resume(cx, cli, nil, false)
		end
	end
	standalone_kick(cx, 10)
end)

tern.on("focus", function(ev, cx)
	for _, run in pairs(launches) do
		if run.foreground and (run.phase == "ack" or run.phase == "binding") and ev.pane ~= run.agent then
			run.moved = true
		end
	end
	standalone_kick(cx, 10)
end)

tern.on("agent_state", function(ev, cx)
	if not booted or type(ev) ~= "table" or type(ev.pane) ~= "number" then return end
	if ev.pane == cx.session:focused() then standalone_kick(cx, 10); return end
	for _, run in pairs(launches) do
		if run.standalone and run.agent == ev.pane then standalone_kick(cx, 10); return end
	end
end)

tern.on("pane_closed", function(ev, cx)
	for _, run in pairs(launches) do
		if ev.pane == run.agent then
			if run.standalone then standalone_revoke(cx, run)
			else release(cx, run); launches[run.agent] = nil end
			if safe_id(run.id) then pcall(tern.fs.remove, dismissal(run.id)) end
		elseif ev.pane == run.observer then
			pcall(tern.fs.write, dismissal(run.id), "")
			run.observer = nil
			run.port = nil
			if run.phase == "watch" or run.phase == "recover" then release(cx, run) end
		end
	end
end)

type Selection = { run: Launch?, cli: Cli?, tab: number, chat: StandaloneCandidate? }

local function selected(cx: any): Selection?
	local pane = cx.session:focused()
	if not booted or not pane or resuming[pane] or standalone_pending[pane] then return nil end
	local run = launches[pane]
	if run and (run.phase ~= "idle" or run.observer ~= nil) then return nil end
	if not run or run.standalone then
		-- Dismissal inhibits discovery, not a user request on a live matching CLI.
		local chat = standalone_candidate(cx, pane)
		if chat and (not run or (chat.id == run.id and chat.session == run.session and chat.host == run.host)) then
			return { run = run, chat = chat, tab = chat.tab }
		end
		if run then return nil end
	end
	local tab, session, host, kind = cli_location(cx, pane)
	if not tab or kind ~= "local" then return nil end
	if run then
		if host ~= run.host or session ~= run.session then return nil end
		if run.authorized then return { run = run, tab = tab } end
	elseif has_browser(cx, tab, nil) then
		return nil
	end
	local cli = verified_cli(cx, pane)
	if cli and (not run or cli.id == run.id) then return { run = run, cli = cli, tab = tab } end
	return nil
end

tern.command({
	id = "swarm_flow", title = "GitLab: Reabrir fluxo do Swarm", group = "GitLab",
	available = function(cx)
		return selected(cx) ~= nil
	end,
	run = function(cx)
		local target = selected(cx)
		if not target then return end
		local run, cli = target.run, target.cli
		if target.chat then
			standalone_authorize(cx, target.chat, run, true)
			return
		end
		if run then
			run.tab = target.tab
			run.foreground = nil
			run.explicit = true
		end
		if cli then resume(cx, cli, run, true)
		elseif run then request_view(cx, run, true) end
	end,
})

function M.started(cx: any, id: string, origin: number, agent: number, host: number, session: number)
	local local_launch = false
	for _, owner in ipairs(cx.hosts:list()) do
		if owner.id == host then local_launch = owner.kind == "local"; break end
	end
	local run: Launch = { id = id, origin = origin, agent = agent, tab = cx.session:tab_of(agent),
		host = host, session = session, authorized = false, connected = false, request = 0, phase = "ack", foreground = true }
	launches[agent] = run
	local ok, pending = pcall(function()
		return cx.hosts:send(host, { type = "agent_started", id = id, pane = origin, agent_pane = agent }, { timeout_ms = 5000 })
	end)
	if not ok or pending == nil then run.phase = "idle"; unavailable(cx, run, "authorization"); return end
	pending:next(function(reply, err, fresh)
		if launches[agent] ~= run then return end
		run.phase = "idle"
		run.authorized = local_launch and not err and type(reply) == "table" and reply.ok == true and reply.viewer == true and safe_id(id)
		if not run.authorized then
			unavailable(fresh, run, if local_launch then "authorization" else "remote")
		else
			request_view(fresh, run, false)
		end
	end)
end

return M
