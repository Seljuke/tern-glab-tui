--!strict
-- Production host hooks + viewer supervisor, with only clock, panes and subprocesses under test control.
local sdk = require("./lib/host_fixture_sdk")
local children: { any } = {}
local binary = true
local origin_live, agent_live = true, true
local agent_cwd = tostring(tern.plugin.data) .. "/issue-1"
sdk.tern.fs = setmetatable({
	exists = function(path: string)
		if path == "/usr/bin/node" then return binary end
		local package_root = tostring(tern.plugin.dir) .. "/omp/swarm/"
		if path == package_root .. "index.ts" or string.find(path, package_root .. "viewer/dist/", 1, true) == 1 then return true end
		return tern.fs.exists(path)
	end,
}, { __index = tern.fs })
sdk.tern.pane = { list = function()
	local panes = {}
	if origin_live then table.insert(panes, { pane = 11, program = "gitlab" }) end
	if agent_live then table.insert(panes, { pane = 22, cwd = agent_cwd, program = "omp" }) end
	return panes
end }
sdk.tern.process = { spawn = function(argv: { string }, opts: any)
	local child: any = { argv = argv, opts = opts }
	function child:write(data)
		assert(not self.killed and not self.eof)
		self.writes = (self.writes or "") .. data
	end
	function child:close_stdin() self.eof = true end
	function child:kill(signal) self.killed = signal end
	table.insert(children, child)
	return child
end }
sdk.tern.process.run = function(argv, _, cb)
	assert(argv[2] == "--version" and (argv[1] == "omp" or argv[1] == "tern"), "unexpected external command")
	cb({ status = 0, stdout = if argv[1] == "omp" then "19.8.15" else "1.0.6" })
end
local pending_launch = require("./host_for_viewer")
local id: string
local window: string? = "local"
local client: number? = 7
local proof: string? = nil
local open = "goal_viewer_open"
local close = "goal_viewer_close"
local status = "goal_viewer_status"

local function event(kind: string, request: number?, reopen: boolean?): any
	return {
		client = client, window = window, data = {
			type = kind, id = id, pane = 11, agent_pane = 22, request = request, reopen = reopen,
			local_proof = if kind == open and request == 1 then proof else nil,
		},
		reply = function(self, answer)
			self.replies = (self.replies or 0) + 1
			self.answer = answer
		end,
	}
end

local function send(ev: any): any
	return sdk.emit("message", ev) or ev.answer
end

local function take(mode: string): any
	local origin
	origin, id = pending_launch()
	proof = nil
	local ev = event("take_agent_launch")
	ev.data.omp_agent = true
	ev.data.exec_mode = mode
	send(ev)
	for _ = 1, 5 do sdk.tick(1001) end
	assert(ev.answer and ev.answer.ok and ev.replies == 1 and ev.answer.mode == "work", "production take failed")
	assert((ev.answer.swarm_state_path ~= nil) == (mode == "swarm"), "wrong launch mode")
	return origin
end

local function challenge(): string
	return tostring(tern.plugin.data) .. "/viewer-local-" .. id
end

local function start(): any
	local origin = take("swarm")
	local ack = send(event("agent_started"))
	assert(ack.ok and ack.viewer == agent_live, "viewer acknowledgment did not match the live launch")
	if client and window == "local" and tern.fs.exists(challenge()) then
		proof = tern.fs.read(challenge(), 64)
	end
	return origin
end

-- Run both production halves. Only the transport can drop a request;
-- only the Browser controls when its prior stream has actually seen EOF.
local function check_window()
	local command
	sdk.tern.command = function(c) command = c end
	local binding = "http://127.0.0.1:41811/#" .. string.rep("a", 64)
	local reopened = "http://127.0.0.1:41812/#" .. string.rep("b", 64)
	local page, floating = { driven = true }, true
	local drop, readEOF, reloading = true, false, false
	local releases = 0
	local cx = {
		sessions = { current = function() return { id = 5 } end },
		hosts = {
			current = function() return { id = 0, kind = "local" } end,
			list = function() return { { id = 0, kind = "local", sessions = { 5 }, panes = { 11, 22, 33 } } } end,
		},
		agents = { list = function() return {} end },
		window_key = function() return "7" end,
		session = {
			tabs = function() return { { id = 1, session = 5 } } end,
			panes = function()
				local panes = { { pane = 11, kind = "plugin", tab = 1 }, { pane = 22, kind = "agent", tab = 1 } }
				if page.url then table.insert(panes, { pane = 33, kind = "browser", tab = 1, floating = floating }) end
				return panes
			end,
			tab_of = function() return 1 end,
			focused = function() return 22 end,
			pane = function(_, pane)
				return { tab = 1, kind = if pane == 22 then "agent" elseif pane == 33 then "browser" else "plugin",
					floating = pane == 33 and floating }
			end,
			read = function() return page end,
			layout = function()
				return { floats = { { pane = 33, over = 22, corner = "br" } },
					root = { split = "right", { pane = 22 }, { pane = 33 } } }
			end,
		},
		layout = { dock = function() floating = false; return true end },
		browser = {}, toast = function() end,
	}
	local function answer(reply, err)
		return { next = function(_, cb) cb(reply, err, cx) end }
	end
	function cx.hosts:send(_, data)
		if drop and data.type == open then
			drop = false
			return answer(nil, "timeout") -- host did not see this open
		end
		local ev = event(data.type)
		ev.data = data
		local reply = send(ev)
		if not reply then
			local child = children[#children]
			child.opts.stdout(if data.recover then reopened else binding)
			child.opts.stdout("connected")
			reply = ev.answer
		end
		return answer(reply)
	end
	function cx.browser:call(op)
		if op.op == "open" then
			assert(floating, "opened another pane")
			page.url = string.match(op.url, "^[^#]+")
			return answer({ ok = { block = 33, url = op.url } })
		elseif op.op == "snapshot" then
			return answer(if readEOF then { ok = {} } else { error = { kind = "not_found" } })
		elseif op.op == "release" then
			assert(op.block == 33, "released another Browser")
			page.driven = false
			releases += 1
			return answer({ ok = {} })
		elseif op.op == "goto" then
			assert(readEOF and op.block == 33 and op.url == reopened and not reloading, "wrong navigation")
			page.url, page.back, reloading = string.match(op.url, "^[^#]+"), true, true
			return answer({ ok = {} })
		end
		error("unexpected Browser operation")
	end
	-- The headless SDK drives host timers without arguments. Window
	-- timers, including the status poll, receive a fresh WindowCx.
	local timer = sdk.tern.timer
	sdk.tern.timer = function(ms, fn)
		return timer(ms, function() fn(cx) end)
	end
	local dock = require("./lib/goal_dock")
	local count = #children
	take("swarm")
	dock.started(cx, id, 11, 22, 0, 5)
	assert(command.available(cx) and #children == count, "failed handoff lost manual reopen")
	command.run(cx)
	assert(not floating and #children == count + 1, "missed open permanently desynchronized the host")
	sdk.tick(2001)
	children[#children].opts.exit({ status = -1 })
	sdk.tick(2001)
	assert(tern.fs.exists(challenge()) and #children == count + 1 and not reloading, "rotated before browser EOF")
	readEOF = true
	sdk.tick(500)
	assert(#children == count + 2 and reloading and releases == 0, "did not repair after delayed EOF")
	page.url, page.loading, page.forward = "about:blank", true, true
	sdk.emit("pane_exited", { pane = 22 })
	assert(children[#children].killed == "kill", "repair leaked past agent close")
	sdk.tick(2001)
	sdk.tick(2001)
	assert(releases == 1 and not page.driven and page.url == "about:blank", "automation retained on repurposed panel")
	sdk.tern.timer = timer
end

local function check_handoff()
	tern.fs.mkdir(tostring(tern.plugin.data) .. "/swarm", true)
	start()
	send(event(open, 1))
	local child = children[#children]
	child.opts.stdout("http://127.0.0.1:41811/#" .. string.rep("a", 64))
	child.opts.stdout("connected")
	origin_live = false
	sdk.emit("pane_exited", { pane = 11 })
	sdk.emit("unload")
	assert(child.eof and not child.killed, "reload stopped the connected observer after origin exit")
	local stopped = false
	local fetch = sdk.tern.fetch
	sdk.tern.fetch = function(path, opts, cb)
		local key = string.match(child.writes or "", "^handoff ([0-9a-f]+)\n$")
		assert(path == "http://127.0.0.1:41811/owner" and key and opts.headers.Authorization == "Owner " .. key)
		stopped = opts.headers["X-Swarm-Control"] == "close"
		cb({ status = 200, body = "connected" })
	end
	for _, field in { "window", "client", "pane", "agent_pane", "request" } do
		local wrong = event(status, 1)
		if field == "window" then wrong.window = "other"
		elseif field == "client" then wrong.client = 99
		else wrong.data[field] = 99 end
		assert(not send(wrong).ok, "foreign observer restored another grant")
	end
	local watching = send(event(status, 1))
	assert(watching.ok and watching.status == "connected" and not watching.binding, "owner could not reclaim connected observer")
	local respond = sdk.tern.fetch
	sdk.tern.fetch = function(_, _, cb) cb(nil) end
	assert(send(event(status, 1)).status == "waiting", "single missed status revoked a live owner")
	sdk.tern.fetch = respond
	assert(send(event(status, 1)).status == "connected", "owner could not recover from a missed poll")
	assert(send(event(close, 1)).ok and stopped, "restored observer could not be closed")
	sdk.tern.fetch = fetch
	sdk.emit("unload")
	assert(send(event(status, 1)).status == "unavailable", "closed viewer lost its authorizing grant")
	local reopened = event(open, 2, true)
	local count = #children
	send(reopened)
	assert(#children == count + 1, "closed viewer could not reopen after reload")
	sdk.emit("pane_exited", { pane = 22 })
	assert(children[#children].killed == "kill" and not send(event(open, 3, true)).ok, "CLI exit did not revoke restored grant")

	origin_live = true
	start()
	local previous = proof
	origin_live = false
	sdk.emit("pane_exited", { pane = 11 })
	sdk.emit("unload")
	assert(not tern.fs.exists(challenge()), "reload retained an unused proof")
	assert(send(event(status, 0)).ok, "never-opened observer lost its grant")
	proof = tern.fs.read(challenge(), 64)
	assert(proof ~= previous, "reload reused a boot proof")
	count = #children
	send(event(open, 1))
	assert(#children == count + 1, "never-opened observer could not open after reload")
	sdk.emit("pane_exited", { pane = 22 })
	origin_live = true
end

local function check_resume()
	local managed = require("./lib/managed_checkout")
	local pins = require("./lib/fake_state")
	local viewer_lease = managed.viewer_lease
	local finish
	local unit = { id = "abcdef012345", host = "gitlab.mock.local", project = "demo/test",
		root = tostring(tern.plugin.data), deviceId = "1", inode = "2" }
	id = "f0abcdef0123456789"
	managed.viewer_lease = function(cwd, launch, pane, cb)
		if cwd == agent_cwd and launch == id and pane == 22 then finish = cb
		else cb(nil, nil) end
	end
	local function resume(): any
		local ev = event("goal_viewer_resume")
		ev.data.cwd = agent_cwd
		return ev
	end
	local wrong = resume()
	wrong.client = nil
	assert(not send(wrong).ok, "incomplete sender acquired a managed grant")
	wrong = resume()
	wrong.data.agent_pane = 22 + 2 ^ 44
	assert(not send(wrong).ok, "remote pane tag acquired a local grant")
	wrong = resume()
	wrong.data.cwd ..= "/other"
	assert(not send(wrong).ok, "wrong cwd acquired a managed grant")
	local missing = resume()
	send(missing)
	finish(nil, nil)
	assert(not missing.answer.ok, "unverified lease acquired a grant")

	local vanished = resume()
	send(vanished)
	agent_live = false
	finish(unit, 11)
	assert(not vanished.answer.ok and not tern.fs.exists(challenge()), "async lease outlived the CLI")
	agent_live = true
	local exited = resume()
	send(exited)
	sdk.emit("pane_exited", { pane = 22 })
	finish(unit, 11)
	assert(not exited.answer.ok and not tern.fs.exists(challenge()), "exit during lease lookup granted access")
	pins.pin_id = 501 -- managed storage alone does not prove a numeric GitLab ID
	local pinned = resume()
	send(pinned)
	finish(unit, 11)
	assert(not pinned.answer.ok and not tern.fs.exists(challenge()), "unproved project ID bypassed the numeric pin")
	pins.pin_id = nil

	origin_live = false
	for _, daemonless in { false, true } do
		if daemonless then window, client = nil, nil end
		local count = #children
		local boot = resume()
		send(boot)
		finish(unit, 11)
		assert(boot.answer.ok and boot.answer.pane == 11 and #children == count, "managed resume did not return an idle grant")
		proof = tern.fs.read(challenge(), 64)
		assert(not send(resume()).ok and tern.fs.read(challenge(), 64) == proof, "duplicate resume replaced the grant")
		send(event(open, 1))
		assert(#children == count + 1 and not tern.fs.exists(challenge()), "first open did not consume the managed grant")
		sdk.emit("pane_exited", { pane = 22 })
		assert(children[#children].killed == "kill", "CLI exit left a resumed viewer alive")
	end
	window, client = "local", 7
	origin_live = true
	managed.viewer_lease = viewer_lease
end

local function check_standalone()
	local root = tostring(tern.plugin.data) .. "/standalone/swarm"
	tern.fs.mkdir(root)
	local slot = root .. "/pane-22.json"
	local count = #children
	id = string.rep("e7", 16)
	local own, fields = string.match(tern.fs.read("/proc/self/stat", 4096), "^(%d+) %(.+%) (.+)")
	local pid = assert(tonumber(own))
	local birth = assert(string.split(fields, " ")[20])
	local record = { v = 1, pane = 22, id = id, window = "7", pid = pid, start = birth }
	local function authorize()
		local ev = event("standalone_viewer_authorize")
		ev.data = { type = "standalone_viewer_authorize", id = id, pane = 22, pid = pid, start = record.start }
		return send(ev)
	end
	window = "7"
	assert(not authorize().ok, "chat without a pane record was admitted")
	record.start = "0"
	tern.fs.write(slot, tern.json.encode(record))
	assert(not authorize().ok, "recycled PID granted a viewer")
	record.start = birth
	tern.fs.write(slot, tern.json.encode(record))
	window = "8"
	assert(not authorize().ok, "another window acquired the chat")
	window = "7"
	agent_live = false
	assert(not authorize().ok, "closed chat acquired a viewer")
	agent_live = true
	assert(not tern.fs.exists(challenge()) and #children == count, "invalid chat got a challenge or listener")
	assert(authorize().ok and tern.fs.exists(challenge()) and #children == count, "live chat not recognized")
	local function chat_event(kind: string): any
		local ev = event(kind, 1)
		ev.data.pane = 22
		return ev
	end
	proof = nil
	assert(not send(chat_event(open)).ok and #children == count, "pane record alone opened a Browser")
	assert(not tern.fs.exists(challenge()) and authorize().ok, "failed open retained a reusable challenge")
	proof = tern.fs.read(challenge(), 64)
	assert(not send(event(open, 1)).ok, "chat was treated as a GitLab launch")
	send(chat_event(open))
	assert(#children == count + 1 and not tern.fs.exists(challenge()), "chat did not consume the local proof")
	local child = children[#children]
	assert(child.argv[#child.argv] == root .. "/" .. id .. ".goal-v1.json", "wrong projection granted")
	child.opts.stdout("http://127.0.0.1:41812/#" .. string.rep("a", 64))
	child.opts.stdout("connected")
	tern.fs.remove(slot)
	sdk.tick(2001)
	assert(child.killed == "kill" and not send(chat_event(status)).ok, "chat viewer outlived /swarm off")
	sdk.emit("pane_exited", { pane = 22 })
	window, client = "local", 7
end

local function check()
	take("default")
	local ordinary = event("agent_started")
	ordinary.data.agent_pane = nil
	assert(send(ordinary).ok and not tern.fs.exists(challenge()), "ordinary work acknowledgment changed")
	assert(not send(event(open, 1)).ok, "ordinary work acquired a viewer")
	take("swarm")
	assert(not send(event(open, 1)).ok, "take alone authorized a viewer")
	local foreign = event("agent_started")
	foreign.window = "foreign"
	assert(not send(foreign).viewer, "foreign start acknowledged as viewer owner")
	assert(not send(event(open, 1)).ok, "foreign acknowledgement authorized a viewer")
	send(event("agent_start_failed"))
	send(event("agent_started"))
	assert(not send(event(open, 1)).ok, "failed start was replayed")
	take("swarm")
	origin_live = false
	sdk.emit("pane_exited", { pane = 11 })
	assert(not send(event("agent_started")).viewer and not tern.fs.exists(challenge()), "unconfirmed launch survived origin exit")
	origin_live = true
	take("swarm")
	sdk.tick(300001)
	send(event("agent_started"))
	assert(not send(event(open, 1)).ok, "expired take accepted")
	agent_live = false
	start()
	agent_live = true
	local denied = send(event(open, 1))
	assert(denied ~= nil and not denied.ok and #children == 0, "missing agent pane was replaced before viewer request")

	-- Same reported sender and pane numbers throughout, but the remote
	-- window cannot read a challenge from this machine's plugin data.
	window, client = "remote", 8
	start()
	local remote = event(open, 1)
	remote.data.local_only = true
	remote.data.local_proof = string.rep("0", 32)
	local refused = send(remote)
	assert(refused and not refused.ok and not refused.binding and #children == 0, "matching remote sender acquired listener")
	assert(not tern.fs.exists(challenge()), "failed proof left a file")
	window, client = "local", 7
	take("swarm")
	tern.fs.write(challenge(), "unowned")
	assert(send(event("agent_started")).ok and not send(event(open, 1)).ok, "unowned challenge allowed")
	assert(tern.fs.read(challenge()) == "unowned", "pre-existing file overwritten")
	tern.fs.remove(challenge())
	start()
	assert(proof and #proof == 32 and string.match(proof, "^[0-9a-f]+$"), "missing private challenge")
	sdk.tick(300001)
	assert(not tern.fs.exists(challenge()) and not send(event(open, 1)).ok, "stale challenge accepted")
	start()
	tern.fs.write(challenge(), "replacement")
	sdk.emit("pane_exited", { pane = 22 })
	assert(tern.fs.read(challenge()) == "replacement", "removed foreign replacement")
	tern.fs.remove(challenge())

	start()
	for _, key in { "client", "window", "pane", "agent_pane", "id", "request" } do
		local wrong = event(open, 1)
		if key == "id" then wrong.data.id = "abcdef1234567891"
		elseif wrong[key] then wrong[key] = 88
		else wrong.data[key] = 88 end
		assert(not send(wrong).ok, "accepted foreign " .. key)
	end
	assert(#children == 0, "started a listener without an authorized request")
	binary = false
	assert(send(event(open, 1)).error == "runtime" and #children == 0, "missing Node reported no actionable reason")
	assert(not tern.fs.exists(challenge()), "binding proof survived startup")
	binary = true
	assert(not send(event(open, 2)).ok, "automatic retry authorized")
	local pending = event(open, 2, true)
	assert(send(pending) == nil, "replied before service readiness")
	local first = children[1]
	local dir = tostring(tern.plugin.dir) .. "/omp/swarm/viewer/dist"
	local path = tostring(tern.plugin.data) .. "/swarm/" .. id .. ".goal-v1.json"
	local expected = { "/usr/bin/env", "-i", "PATH=/usr/bin:/bin", "/usr/bin/node", "--permission", "--allow-net" }
	for _, file in { dir .. "/a73bd4e1.mjs", path, dir .. "/index.html", dir .. "/app.js", dir .. "/app.css" } do
		table.insert(expected, "--allow-fs-read=" .. file)
	end
	assert(table.concat(first.argv, "|") == table.concat(expected, "|") .. "|" .. dir .. "/a73bd4e1.mjs|" .. id .. "|" .. path
		and first.opts.cwd == dir and first.opts.env == nil, "unrestricted process launch")
	local url = "http://127.0.0.1:41811/#" .. string.rep("a", 64)
	first.opts.stdout(url)
	first.opts.stdout("connected")
	assert(pending.answer.binding.url == url and pending.replies == 1, "private binding not delivered once")
	local connected = send(event(status, 2))
	assert(connected.status == "connected" and not connected.binding, "status leaked or replaced the binding")
	first.opts.stdout("detached")
	local tag = string.rep("d", 32)
	first.opts.stdout("reload " .. tag)
	local refresh = event(status, 2)
	refresh.data.reload = tag
	refresh.client = 99
	assert(not send(refresh).ok and not first.writes, "another client approved the reload")
	refresh.client = client
	first.opts.stdout("withdrawn")
	send(refresh)
	assert(not first.writes, "abandoned document regained the stream")
	first.opts.stdout("reload " .. tag)
	local waiting = send(event(status, 2))
	assert(waiting.detached and waiting.reload == tag and not waiting.binding, "waiting document lost its owner")
	send(refresh)
	send(refresh)
	first.opts.stdout("connected")
	assert(first.writes == "reload " .. tag .. "\n" and not send(event(status, 2)).detached, "reload not granted exactly once")
	origin_live = false
	sdk.emit("pane_exited", { pane = 11 })
	-- Consuming the local challenge starts a live observer, not a five-minute session lease.
	for _ = 1, 158 do
		sdk.tick(2000)
		first.opts.stdout("alive")
	end
	assert(not first.killed and send(event(status, 2)).status == "connected", "closing the origin killed a healthy observer")
	assert(not send(event(open, 2, true)).ok and #children == 1, "duplicate open replaced the viewer")
	assert(send(event(close, 2)).ok and first.eof and first.killed == "kill", "close left service alive")
	local reopen = event(open, 3, true)
	send(reopen)
	local second = children[2]
	first.opts.stdout(url)
	first.opts.exit({ status = 0 })
	assert(not send(event(close, 2)).ok and not second.killed, "old cleanup killed new observer")
	local replacement = "http://127.0.0.1:41812/#" .. string.rep("b", 64)
	second.opts.stdout(replacement)
	assert(reopen.answer.binding.url == replacement and pending.replies == 1, "reopen reused old authorization")
	second.opts.stdout("terminal")
	second.opts.exit({ status = 0 })
	assert(send(event(status, 3)).status == "terminal" and not send(event(open, 4, true)).ok, "terminal viewer reopened")
	sdk.emit("pane_exited", { pane = 22 })
	origin_live = true

	start()
	local hung = event(open, 1)
	send(hung)
	sdk.tick(9000)
	assert(not hung.answer.ok and children[3].killed == "kill", "hung startup leaked a server")
	send(event(open, 2, true))
	children[4].opts.stdout(url)
	children[4].opts.stdout("connected")
	sdk.tick(9000)
	children[4].opts.stdout("alive")
	assert(not children[4].killed and send(event(status, 2)).status == "connected", "one slow callback killed the stream")
	sdk.tick(30001)
	assert(children[4].killed == "kill", "hung connected service survived watchdog")
	assert(not send(event(open, 3, true)).ok, "a lost service skipped proof without an explicit close")
	assert(send(event(close, 2)).ok, "user could not close the stalled observer")
	send(event(open, 3, true))
	agent_live = false
	sdk.tick()
	assert(children[5].killed == "kill" and not send(event(open, 4, true)).ok, "vanished CLI retained authority")
	agent_live = true
	start()
	send(event(open, 1))
	sdk.emit("pane_exited", { pane = 22 })
	assert(children[6].killed == "kill", "agent pane exit left a listener")
	start()
	send(event(open, 1))
	local stopped = table.remove(children)
	stopped.opts.stdout(url)
	stopped.opts.stdout("connected")
	stopped.opts.exit({ status = -1 })
	local lost = send(event(status, 1))
	assert(lost.status == "lost" and tern.fs.exists(challenge()), "authenticated hard loss not eligible for a new local proof")
	assert(not send(event(status, 2)).ok, "foreign request got the new challenge")
	local recover = event(open, 2, true)
	recover.data.recover = true
	recover.data.local_proof = tern.fs.read(challenge(), 64)
	send(recover)
	local repaired = table.remove(children)
	assert(not tern.fs.exists(challenge()) and not send(recover).ok, "spent repair grant accepted")
	repaired.opts.stdout(replacement)
	repaired.opts.stdout("connected")
	assert(recover.replies == 1 and recover.answer.binding.url == replacement, "no fresh limited grant")
	repaired.opts.exit({ status = -1 })
	assert(send(event(status, 2)).status == "unavailable" and not tern.fs.exists(challenge()), "unbounded automatic repair")
	sdk.emit("pane_exited", { pane = 22 })

	start()
	send(event(open, 1))
	local lostAgain = table.remove(children)
	lostAgain.opts.stdout(url)
	lostAgain.opts.stdout("connected")
	lostAgain.opts.exit({ status = -1 })
	assert(send(event(status, 1)).status == "lost", "lost grant missing")
	local replay = event(open, 2, true)
	replay.data.recover = true
	replay.data.local_proof = proof
	assert(not send(replay).ok and not tern.fs.exists(challenge()), "original proof reopened a lost viewer")
	assert(#children == 6, "unauthorized recovery spawned a process")
	window, client = nil, nil
	start()
	assert(not tern.fs.exists(challenge()), "daemonless sender required a challenge")
	send(event(open, 1))
	local waiting = children[7]
	waiting.opts.stdout(url)
	for _ = 1, 5 do
		sdk.tick(2000)
		waiting.opts.stdout("alive")
	end
	assert(not waiting.killed, "unclaimed binding killed before waiting deadline")
	sdk.tick(2001)
	assert(waiting.killed == "kill", "alive kept an unclaimed binding alive")
	send(event(open, 2, true))
	sdk.emit("unload")
	sdk.tick(301001) -- expire the ordinary pending-launch timers
	assert(children[8].killed == "kill" and not sdk.has_timer(), "unload left watcher or child")
	window, client = "local", 7
	check_handoff()
	check_resume()
	check_standalone()
	check_window()
end

local ok, message = pcall(check)
tern.fs.write(tern.getenv("VIEWER_REPORT"), (if ok then "PASS goal-viewer-host" else "FAIL " .. tostring(message)) .. "\n")
