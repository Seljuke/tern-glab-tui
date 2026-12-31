--!strict
-- One optional, read-only observer per confirmed Swarm. No Board or workflow authority.
local handoff = require("./goal_handoff")
local managed_checkout = require("./managed_checkout")
local standalone_viewer = require("./standalone_viewer")
local M = {}

export type ViewerBinding = { url: string }
export type ViewerRequest = {
	type: "goal_viewer_open" | "goal_viewer_close" | "goal_viewer_status",
	id: string, pane: number, agent_pane: number, request: number, reopen: boolean?, recover: boolean?, local_proof: string?, reload: string?,
}
export type ViewerStatus = "starting" | "waiting" | "connected" | "terminal" | "stale" | "lost" | "unavailable"
export type ViewerReply = { ok: boolean, binding: ViewerBinding?, status: ViewerStatus?, error: string?, reload: string?, detached: boolean? }
type Ready = (ViewerBinding?, string?) -> ()
export type ViewerHandle = {
	child: any?, timer: any?, status: ViewerStatus, deadline: number, ready: Ready?, live: (() -> boolean)?,
	reload: string?, detached: boolean?, port: string?, control: string?,
}

local function resolve(handle: ViewerHandle, binding: ViewerBinding?)
	local ready = handle.ready
	handle.ready = nil
	if ready ~= nil then
		ready(binding, if binding == nil then handle.status else nil)
	end
end

-- After a VM replacement the old pipe is gone. This key is only for
-- supervision; it cannot open the browser stream or obtain any CLI data.
local function control(handle: ViewerHandle, command: string, cb: (any) -> ())
	local ok = pcall(tern.fetch, "http://127.0.0.1:" .. (handle.port :: string) .. "/owner", {
		-- Without an explicit length Tern sends a chunked POST, which the
		-- viewer deliberately rejects on its bodyless control endpoint.
		method = "POST", body = "", timeout_ms = 1500,
		headers = { ["Content-Length"] = "0", Authorization = "Owner " .. (handle.control :: string), ["X-Swarm-Control"] = command },
	}, cb)
	if not ok then cb(nil) end
end

function M.stop(handle: ViewerHandle)
	handle.reload, handle.detached = nil, nil
	if handle.control then
		control(handle, "close", function() end)
		handle.control = nil
	end
	if handle.timer ~= nil then
		handle.timer:cancel()
		handle.timer = nil
	end
	local child = handle.child
	handle.child = nil
	if child ~= nil then
		-- EOF also covers a daemon handover without unload. Explicit revocation
		-- must work even if the child has stopped servicing its event loop.
		pcall(function() child:close_stdin() end)
		pcall(function() child:kill("kill") end)
	end
	if handle.status ~= "terminal" and handle.status ~= "stale" then
		handle.status = "unavailable"
	end
	resolve(handle, nil)
end

-- Only an *authenticated* observer can lose transport. An explicit stop,
-- expired source, terminal frame or rejected owner never enters this state.
local function lost(handle: ViewerHandle, reason: string)
	local connected = handle.status == "connected"
	M.stop(handle)
	if connected then
		handle.status = "lost"
		tern.log.warn("Swarm viewer: " .. reason)
	end
end

local HEARTBEAT_LEASE = 30000

local function safe_id(id: any): boolean
	return type(id) == "string" and #id >= 8 and #id <= 64 and string.match(id, "^[0-9a-f]+$") ~= nil
end

function M.start(launch_id: string, state_path: string, cb: Ready, standalone: boolean?): ViewerHandle?
	local dir = tostring(tern.plugin.dir) .. "/omp/swarm/viewer/dist"
	local base = if standalone then tostring(tern.plugin.data) .. "/standalone/swarm/"
		else tostring(tern.plugin.data) .. "/swarm/"
	local stem = base .. launch_id
	local entry = dir .. "/a73bd4e1.mjs"
	local projection = stem .. ".goal-v1.json"
	if not safe_id(launch_id) or state_path ~= stem .. ".json"
		or string.sub(stem, 1, 1) ~= "/" or string.sub(dir, 1, 1) ~= "/"
		or string.find(stem, "[*,]") or string.find(dir, "[*,]") then
		cb(nil, "authorization")
		return nil
	end
	if not tern.fs.exists("/usr/bin/node") then
		cb(nil, "runtime")
		return nil
	end
	local handle: ViewerHandle = { status = "starting", deadline = tern.now() + 8000, ready = cb }
	local function stdout(line: string)
		if handle.child == nil then return end
		local now = tern.now()
		if handle.live ~= nil and not handle.live() then
			M.stop(handle)
		elseif line == "terminal" or line == "stale" then
			-- Give the subscribed stream time for its bounded final drain.
			handle.status = line
			handle.deadline = now + 1500
			resolve(handle, nil)
		elseif now >= handle.deadline then
			lost(handle, "heartbeat")
		elseif line == "connected" and (handle.status == "waiting" or handle.status == "connected") then
			handle.status = "connected"
			handle.detached = nil
			handle.deadline = now + HEARTBEAT_LEASE
		elseif line == "detached" and handle.status == "connected" then
			handle.detached = true
		elseif line == "withdrawn" then
			handle.reload = nil
		elseif #line == 39 and string.match(line, "^reload [0-9a-f]+$")
			and (handle.status == "waiting" or handle.status == "connected") then
			handle.reload = string.sub(line, 8)
		elseif line == "alive" then
			if handle.status == "connected" then handle.deadline = now + HEARTBEAT_LEASE end
		elseif line == "delayed" then
			if handle.status == "connected" then tern.log.warn("Swarm viewer: delayed") end
		elseif handle.status == "starting" then
			local port, key = string.match(line, "^http://127%.0%.0%.1:([1-9]%d*)/#([0-9a-f]+)$")
			if not port or #port > 5 or (tonumber(port) :: number) > 65535 or not key or #key ~= 64 then
				M.stop(handle)
				return
			end
			handle.port = port
			handle.status = "waiting"
			handle.deadline = now + 12000
			resolve(handle, { url = line }) -- never save, log or return it again
		else
			M.stop(handle)
		end
	end
	-- Node interprets a directory grant as a wildcard. Never grant either
	-- parent, or fall back to an unrestricted process on an older runtime.
	local argv = { "/usr/bin/env", "-i", "PATH=/usr/bin:/bin", "/usr/bin/node", "--permission", "--allow-net" }
	for _, path in { entry, projection, dir .. "/index.html", dir .. "/app.js", dir .. "/app.css" } do
		if (path ~= projection and not tern.fs.exists(path)) or pcall(tern.fs.list, path) then
			cb(nil, if path == projection then "authorization" else "bundle")
			return nil
		end
		table.insert(argv, "--allow-fs-read=" .. path)
	end
	table.insert(argv, entry)
	table.insert(argv, launch_id)
	table.insert(argv, projection)
	local ok, child = pcall(tern.process.spawn, argv, {
		cwd = dir, stdout = stdout, stderr = function() end,
		exit = function(result)
			if handle.child == nil then return end
			handle.child = nil
			lost(handle, if result.status == 0 then "transport" else "process")
		end,
	})
	if not ok then
		cb(nil, "unavailable")
		return nil
	end
	handle.child = child
	local function watch()
		handle.timer = nil
		if handle.child == nil then return end
		if handle.live ~= nil and not handle.live() then
			M.stop(handle)
			return
		end
		if tern.now() >= handle.deadline then
			lost(handle, "heartbeat")
			return
		end
		handle.timer = tern.timer(1000, watch)
	end
	watch()
	return handle
end

type Source = { host: string, project: string, project_id: number? }
type Trusted = (Source) -> boolean
type Launch = {
	id: string, state_path: string, pane: number, agent_pane: number?, window: string?, client: number?, cwd: string?,
	origin: (() -> boolean)?, trusted: Trusted?, expires_at: number, timer: any?, request: number, handle: ViewerHandle?,
	proof: string?, recovered: boolean?, source: any,
	standalone: boolean?, standalone_pid: number?, standalone_start: string?,
}
local launches: { [string]: Launch } = {}
local resuming: { [string]: { agent: number } } = {}
local HANDOFF_MS = 15000

local function native_pane(pane: any): boolean
	return type(pane) == "number" and pane > 0 and pane < 2 ^ 44 and pane == math.floor(pane)
end

local function valid_sender(ev: any): boolean
	-- Tern omits both fields only for this machine's daemonless window.
	-- For daemon senders the disk challenge additionally proves locality.
	return (ev.window == nil and ev.client == nil)
		or (type(ev.window) == "string" and type(ev.client) == "number"
			and ev.client >= 0 and ev.client < 2 ^ 53 and ev.client == math.floor(ev.client))
end

local function live_pane(pane: number, cwd: string?, origin: number?): boolean
	local ok, panes = pcall(tern.pane.list)
	if not ok then return false end
	local live, origin_live = false, origin == nil
	for _, info in ipairs(panes) do
		if info.pane == pane and (not cwd or info.cwd == cwd) then live = true end
		if info.pane == origin then origin_live = true end
		if live and origin_live then return true end
	end
	return false
end

local function standalone_expected_window(launch: Launch): string?
	if launch.window == nil and launch.client == nil then return "" end
	return if type(launch.window) == "string" then launch.window else nil
end

local function standalone_valid(launch: Launch): boolean
	local pane = launch.agent_pane
	if not pane or launch.pane ~= pane or launch.standalone ~= true then return false end
	local rec = standalone_viewer.read_record(pane)
	if rec == nil then return false end
	if rec.id ~= launch.id or rec.pane ~= pane or rec.pid ~= launch.standalone_pid
		or rec.start ~= launch.standalone_start then return false end
	local window = standalone_expected_window(launch)
	if window == nil or rec.window ~= window then return false end
	if not standalone_viewer.process(rec.pid, rec.start) then return false end
	return live_pane(pane, nil)
end

local function active(launch: Launch): boolean
	local agent = launch.agent_pane
	if launches[launch.id] ~= launch or agent == nil then return false end
	if launch.standalone then return standalone_valid(launch) end
	local trusted = launch.trusted
	return trusted ~= nil and trusted(launch.source) and live_pane(agent, launch.cwd)
end

local function assigned(pane: number): boolean
	for _, launch in pairs(launches) do
		if launch.agent_pane == pane then return true end
	end
	return false
end

local function nonce(): string?
	local read, raw = pcall(tern.fs.read, "/proc/sys/kernel/random/uuid", 64)
	if not read then return nil end
	local proof = string.gsub(raw, "[-\n]", "")
	return if #proof == 32 and string.match(proof, "^[0-9a-f]+$") then proof else nil
end

-- Only halves on the same machine share the plugin data directory. This
-- one-use challenge is not a viewer token; never send it in a host reply.
local function challenge(launch: Launch): boolean
	local root = tostring(tern.plugin.data)
	local name = "viewer-local-" .. launch.id
	local listed, files = pcall(tern.fs.list, root)
	if not listed or table.find(files, name) then return false end
	local proof = nonce()
	if not proof then return false end
	local path = root .. "/" .. name
	if tern.fs.exists(path) or not pcall(tern.fs.write, path, proof) then return false end
	launch.proof = proof
	return true
end

local function consume(launch: Launch): boolean
	local proof = launch.proof
	launch.proof = nil
	if proof == nil then return false end
	local path = tostring(tern.plugin.data) .. "/viewer-local-" .. launch.id
	local ok, current = pcall(tern.fs.read, path, 64)
	if not ok or current ~= proof then return false end
	local removed = pcall(tern.fs.remove, path)
	return removed
end

local function revoke(launch: Launch)
	launches[launch.id] = nil
	consume(launch)
	if launch.timer ~= nil then launch.timer:cancel() end
	if launch.handle ~= nil then M.stop(launch.handle) end
end

local function expire_bootstrap(launch: Launch)
	launch.timer = tern.timer(math.max(1, launch.expires_at - tern.now()), function()
		if launches[launch.id] == launch then revoke(launch) end
	end)
end

function M.close_pane(pane: number)
	for _, launch in pairs(launches) do
		if pane == launch.agent_pane or (launch.origin and pane == launch.pane) then revoke(launch) end
	end
	for id, pending in pairs(resuming) do
		if pending.agent == pane then resuming[id] = nil end
	end
end

-- VM replacement does not end the CLI's authority, including when no
-- Browser is open. Only the connected listener itself needs a supervisor.
local function transfer(launch: Launch): boolean
	if not active(launch) then return false end
	local proof_until = if launch.request == 0 and launch.proof then launch.expires_at else nil
	if proof_until and tern.now() >= proof_until then return false end
	if launch.proof and not consume(launch) then return false end
	local name = "viewer-host-" .. launch.id
	local handle = launch.handle
	local connected = handle and handle.status == "connected" and handle.port and (handle.child or handle.control)
	local key = if connected and handle then handle.control or nonce() else nil
	if connected and not key then return false end
	if not handoff.put(name, {
		pane = launch.pane, agent = launch.agent_pane, window = launch.window, client = launch.client,
		request = launch.request, source = if launch.standalone then nil else launch.source,
		cwd = launch.cwd, recovered = launch.recovered,
		terminal = handle and handle.status == "terminal", proof_until = proof_until,
		port = if key and handle then handle.port else nil, key = key,
		standalone = launch.standalone == true, standalone_pid = launch.standalone_pid,
		standalone_start = launch.standalone_start,
	}) then return false end
	if handle and key then
		local child = handle.child
		if child and not pcall(function() child:write("handoff " .. key .. "\n") end) then
			handoff.take(name)
			return false
		end
		handle.child, handle.control = nil, nil
		if child then pcall(function() child:close_stdin() end) end
	end
	-- Stops only untransferred services and cancels the old VM's timers.
	revoke(launch)
	return true
end

function M.unload()
	table.clear(resuming)
	for _, launch in pairs(launches) do
		if not transfer(launch) then revoke(launch) end
	end
end

-- Successful take only. Neither this nor agent_started starts a listener.
function M.register(ev: any, id: string, state_path: string, pane: number, ttl: number, origin: () -> boolean,
	source: Source, trusted: Trusted)
	if not safe_id(id) or launches[id] ~= nil or not valid_sender(ev) or not native_pane(pane)
		or not origin() or not trusted(source) or not live_pane(pane) then return end
	local launch: Launch = {
		id = id, state_path = state_path, pane = pane, window = ev.window, client = ev.client,
		origin = origin, source = source, trusted = trusted, expires_at = tern.now() + ttl, request = 0,
	}
	launches[id] = launch
	expire_bootstrap(launch)
end

local function sender(ev: any): Launch?
	local launch = launches[ev.data.id]
	if launch ~= nil and launch.pane == ev.data.pane and ev.window == launch.window and ev.client == launch.client then
		return launch
	end
	return nil
end

function M.agent_event(ev: any): boolean
	local launch = sender(ev)
	if launch == nil or launch.standalone or launch.agent_pane ~= nil then return false end
	local pane = ev.data.agent_pane
	local origin = launch.origin
	local trusted = launch.trusted
	if ev.data.type ~= "agent_started" or tern.now() >= launch.expires_at or not native_pane(pane)
		or pane == launch.pane or assigned(pane) or not origin or not origin()
		or trusted == nil or not trusted(launch.source) or not live_pane(pane, nil, launch.pane) then
		revoke(launch)
		return false
	end
	if launch.window == nil and launch.client == nil then
		launch.timer:cancel()
		launch.timer = nil
	elseif not challenge(launch) then
		revoke(launch)
		return false
	end
	launch.agent_pane, launch.origin = pane, nil
	return true
end

local function matching_slot(data: ViewerRequest, item: any): boolean
	if type(item.request) ~= "number" or type(data.request) ~= "number" then return false end
	if data.type == "goal_viewer_open" then
		-- An unused local challenge is renewed by a query at slot zero,
		-- not an open that could not yet know the fresh proof.
		return data.request == item.request + 1 and data.recover ~= true
			and (if item.request == 0 then item.proof_until == nil else data.reopen == true)
	end
	return data.request == item.request or (data.type == "goal_viewer_close" and data.request == item.request + 1)
end

local function restore(ev: any, trusted: Trusted): Launch?
	local data: ViewerRequest = ev.data
	if not safe_id(data.id) or launches[data.id] or not valid_sender(ev) then return nil end
	local item = handoff.take("viewer-host-" .. data.id, function(saved)
		return saved.window == ev.window and saved.client == ev.client and saved.pane == data.pane
			and saved.agent == data.agent_pane and matching_slot(data, saved)
	end)
	if not item or not native_pane(item.pane) or not native_pane(item.agent) then return nil end
	local is_standalone = item.standalone == true
	if (is_standalone and item.pane ~= item.agent) or (not is_standalone and item.pane == item.agent) then return nil end
	if is_standalone then
		if not standalone_viewer.safe_id(data.id) or not standalone_viewer.valid_pid(item.standalone_pid)
			or type(item.standalone_start) ~= "string" or not standalone_viewer.valid_start(item.standalone_start) then
			return nil
		end
	elseif type(item.source) ~= "table" or (item.cwd ~= nil and type(item.cwd) ~= "string") then
		return nil
	end
	local launch: Launch = {
		id = data.id,
		state_path = if is_standalone then standalone_viewer.state_path(data.id)
			else tostring(tern.plugin.data) .. "/swarm/" .. data.id .. ".json",
		pane = item.pane, agent_pane = item.agent, window = ev.window, client = ev.client, cwd = item.cwd,
		request = item.request, source = item.source, recovered = item.recovered == true, trusted = trusted, expires_at = 0,
		standalone = is_standalone,
		standalone_pid = if is_standalone then item.standalone_pid else nil,
		standalone_start = if is_standalone then item.standalone_start else nil,
	}
	if item.port ~= nil or item.key ~= nil then
		if type(item.key) ~= "string" or #item.key ~= 32 or not string.match(item.key, "^[0-9a-f]+$")
			or type(item.port) ~= "string" or not string.match(item.port, "^[1-9]%d*$") or #item.port > 5
			or (tonumber(item.port) :: number) > 65535 then return nil end
		launch.handle = { status = "connected", deadline = tern.now() + HANDOFF_MS, control = item.key, port = item.port }
	elseif item.terminal == true then
		launch.handle = { status = "terminal", deadline = 0 }
	end
	local valid = if is_standalone then standalone_valid(launch)
		else trusted(item.source) and live_pane(item.agent, item.cwd)
	if assigned(item.agent) or not valid then
		if launch.handle then M.stop(launch.handle) end
		return nil
	end
	if item.proof_until ~= nil then
		if item.request ~= 0 or type(item.proof_until) ~= "number" or tern.now() >= item.proof_until or not challenge(launch) then return nil end
		launch.expires_at = item.proof_until
		expire_bootstrap(launch)
	end
	launches[data.id] = launch
	return launch
end

local function has_handoff(id: string): boolean
	local present = false
	handoff.take("viewer-host-" .. id, function()
		present = true
		return false -- do not consume another sender's grant
	end)
	return present
end

function M.resume(ev: any, trusted: Trusted): { ok: boolean, pane: number?, error: string? }?
	local data = ev.data
	local id, agent, cwd = data.id, data.agent_pane, data.cwd
	local window, client = ev.window, ev.client
	local denied = { ok = false, error = "authorization" }
	if not safe_id(id) or not valid_sender(ev) or not native_pane(agent)
		or type(cwd) ~= "string" or string.sub(cwd, 1, 1) ~= "/"
		or launches[id] or resuming[id] or assigned(agent) or not live_pane(agent, cwd) or has_handoff(id) then
		return denied
	end
	-- Inventory proves that the host-native pane is still live, not
	-- what it launched. The bound managed lease supplies that identity.
	local pending = { agent = agent }
	resuming[id] = pending
	local function reply(value: { ok: boolean, pane: number?, error: string? }): boolean
		return pcall(function() ev:reply(value) end)
	end
	managed_checkout.viewer_lease(cwd, id, agent, function(unit, pane)
		if resuming[id] ~= pending then reply(denied); return end
		resuming[id] = nil
		if not unit or not pane or not native_pane(pane) or pane == agent
			or launches[id] or assigned(agent) or not live_pane(agent, cwd) or has_handoff(id) then
			reply(denied)
			return
		end
		local source = { host = unit.host, project = unit.project }
		if not trusted(source) then reply(denied); return end
		local launch: Launch = {
			id = id, state_path = tostring(tern.plugin.data) .. "/swarm/" .. id .. ".json",
			pane = pane, agent_pane = agent, window = window, client = client, cwd = cwd,
			request = 0, expires_at = tern.now() + HANDOFF_MS, trusted = trusted, source = source,
		}
		if not challenge(launch) then reply(denied); return end
		launches[id] = launch
		expire_bootstrap(launch)
		if not reply({ ok = true, pane = pane }) then revoke(launch) end
	end)
	return nil
end

-- Standalone /swarm grants come only from the CLI-published pane record,
-- never from a managed GitLab lease. The sender must match the record's
-- window and the live process identity; one local challenge is still
-- issued for the first open (also under a daemonless window).
function M.standalone(ev: any): { ok: boolean, request: number?, error: string? }
	local data = ev.data
	local denied = { ok = false, error = "authorization" }
	if not valid_sender(ev) or type(data) ~= "table" then return denied end
	local id, pane, pid, start = data.id, data.pane, data.pid, data.start
	if not standalone_viewer.safe_id(id) or not native_pane(pane) or not standalone_viewer.valid_pid(pid)
		or type(start) ~= "string" or not standalone_viewer.valid_start(start) then return denied end
	local rec = standalone_viewer.read_record(pane)
	if rec == nil then return denied end
	if rec.id ~= id or rec.pane ~= pane or rec.pid ~= pid or rec.start ~= start then return denied end
	local window = if ev.window == nil and ev.client == nil then "" else ev.window
	if type(window) ~= "string" or not standalone_viewer.valid_window(window) or rec.window ~= window then return denied end
	if not standalone_viewer.process(rec.pid, rec.start) or not live_pane(pane, nil) then return denied end
	local existing = launches[id]
	if existing ~= nil then
		if existing.standalone and existing.pane == pane and existing.agent_pane == pane
			and existing.window == ev.window and existing.client == ev.client
			and existing.standalone_pid == pid and existing.standalone_start == start
			and active(existing) then
			return { ok = true, request = existing.request }
		end
		if not existing.standalone then return denied end
		revoke(existing)
	end
	if resuming[id] ~= nil or has_handoff(id) then return denied end
	for _, pending in pairs(resuming) do
		if pending.agent == pane then return denied end
	end
	local stale: { Launch } = {}
	for other_id, other in pairs(launches) do
		if other_id ~= id and (other.pane == pane or other.agent_pane == pane) then
			if other.standalone and not active(other) then
				table.insert(stale, other)
			else
				return denied
			end
		end
	end
	for _, other in ipairs(stale) do revoke(other) end
	if assigned(pane) then return denied end
	local launch: Launch = {
		id = id, state_path = standalone_viewer.state_path(id), pane = pane, agent_pane = pane,
		window = ev.window, client = ev.client, source = { standalone = true },
		expires_at = tern.now() + HANDOFF_MS, request = 0,
		standalone = true, standalone_pid = pid, standalone_start = start,
	}
	if not challenge(launch) then return denied end
	launches[id] = launch
	expire_bootstrap(launch)
	return { ok = true, request = 0 }
end

local function status_reply(launch: Launch, handle: ViewerHandle): ViewerReply
	if handle.status == "lost" and not launch.proof then
		if launch.recovered or not challenge(launch) then
			handle.status = "unavailable"
		else
			launch.expires_at = tern.now() + 15000
			launch.timer = tern.timer(15000, function()
				if launch.handle == handle and launch.proof then
					consume(launch)
					handle.status = "unavailable"
					launch.timer = nil
				end
			end)
		end
	end
	return { ok = true, status = handle.status, reload = handle.reload, detached = handle.detached }
end

local function poll_owner(ev: any, launch: Launch, handle: ViewerHandle)
	local tag, key = ev.data.reload, handle.control
	local command = if tag and tag == handle.reload then "reload " .. tag else "status"
	control(handle, command, function(response)
		if launch.handle ~= handle or handle.control ~= key or launches[launch.id] ~= launch then return end
		if not active(launch) then revoke(launch); return end
		local body = if response and response.status == 200 then response.body else nil
		local pending = if type(body) == "string" then string.match(body, "^reload ([0-9a-f]+)$") else nil
		if body == "connected" or body == "detached" or (pending and #pending == 32) then
			handle.reload, handle.detached = pending, body == "detached"
			handle.deadline = tern.now() + HANDOFF_MS
		elseif response and response.status == 403 then
			M.stop(handle)
		else
			-- After the final frame Node closes normally. Only a nonterminal
			-- transport loss is eligible for the single local repair.
			local ok, frame = pcall(function()
				local file = string.sub(launch.state_path, 1, -6) .. ".goal-v1.json"
				return tern.json.decode(tern.fs.read(file, 192 * 1024))
			end)
			local terminal = ok and type(frame) == "table" and frame.terminal == true
			if not terminal and tern.now() < handle.deadline then
				-- A missed poll is not EOF. Keep the key for the next status or close.
				ev:reply({ ok = true, status = "waiting" })
				return
			end
			handle.control, handle.reload, handle.detached = nil, nil, nil
			handle.status = if terminal then "terminal" else "lost"
		end
		ev:reply(status_reply(launch, handle))
	end)
end

function M.request(ev: any, trusted: Trusted): ViewerReply?
	local data: ViewerRequest = ev.data
	local launch = sender(ev) or restore(ev, trusted)
	if launch == nil or launch.agent_pane == nil or data.agent_pane ~= launch.agent_pane
		or (launch.standalone and (data.pane ~= launch.agent_pane or launch.pane ~= launch.agent_pane))
		or (launch.standalone ~= true and launch.pane == launch.agent_pane) then
		return { ok = false, error = "authorization" }
	end
	if not active(launch) then
		revoke(launch)
		return { ok = false, error = "authorization" }
	end
	local previous = launch.handle
	if data.type == "goal_viewer_close" or data.type == "goal_viewer_status" then
		-- A lost open may not have arrived at all. Only the verified owner
		-- may reconcile that exact unconsumed slot. This never advances the
		-- counter, issues a binding or consumes the required local proof.
		if data.type == "goal_viewer_close" and data.request == launch.request + 1
			and (not previous or previous.child == nil) then
			return { ok = false, error = "not_admitted" }
		end
		if data.request ~= launch.request then return { ok = false, error = "unavailable" } end
		if launch.request == 0 and data.type == "goal_viewer_close" then return { ok = false, error = "not_admitted" } end
		if previous and data.type == "goal_viewer_close" then
			if previous.status == "lost" and launch.proof then
				consume(launch)
				if launch.timer then launch.timer:cancel(); launch.timer = nil end
			end
			M.stop(previous)
		elseif previous and previous.control then
			poll_owner(ev, launch, previous)
			return nil
		elseif previous and data.reload ~= nil then
			-- Only the same live CLI, window, client and open request reach
			-- here. An acknowledgement for a replaced document is inert.
			if previous.child and previous.reload == data.reload and tern.now() < previous.deadline
				and (previous.status == "waiting" or previous.status == "connected") then
				previous.reload = nil
				local ok = pcall(function() previous.child:write("reload " .. data.reload .. "\n") end)
				if not ok then lost(previous, "transport") end
			end
		end
		return if previous then status_reply(launch, previous) else { ok = true, status = "unavailable" }
	end
	if previous ~= nil and previous.status == "terminal" then return { ok = false, error = "terminal" } end
	if data.type ~= "goal_viewer_open" or data.request ~= launch.request + 1
		or (launch.request > 0 and data.reopen ~= true) then
		return { ok = false, error = "unavailable" }
	end
	local repairing = previous ~= nil and previous.status == "lost"
	if repairing ~= (data.recover == true) or (repairing and not launch.proof) then
		return { ok = false, error = "unavailable" }
	end
	if launch.standalone and launch.request == 0 and launch.proof == nil then
		revoke(launch)
		return { ok = false, error = "authorization" }
	end
	if launch.proof ~= nil then
		local matches = tern.now() < launch.expires_at and data.local_proof == launch.proof
		if not consume(launch) or not matches then
			revoke(launch)
			return { ok = false, error = "authorization" }
		end
		launch.timer:cancel()
		launch.timer = nil
	end
	-- Losing the old subscription to user navigation is not a repair.
	-- Charge the single repair only after a new local proof is consumed.
	if repairing then launch.recovered = true end
	launch.request = data.request
	if previous ~= nil then M.stop(previous) end
	launch.handle = nil
	local handle = M.start(launch.id, launch.state_path, function(binding, err)
		local current = launch.request == data.request and active(launch)
		local answer: ViewerReply = if current and binding ~= nil then { ok = true, binding = binding }
			else { ok = false, error = err or "unavailable" }
		local replied = pcall(function() ev:reply(answer) end)
		if (not current or not replied) and launch.request == data.request and launch.handle ~= nil then
			M.stop(launch.handle)
		end
	end, launch.standalone == true)
	launch.handle = handle
	if handle ~= nil then
		handle.live = function()
			if launch.handle ~= handle or launches[launch.id] ~= launch then return false end
			if active(launch) then return true end
			revoke(launch)
			return false
		end
	end
	return nil
end

return M
