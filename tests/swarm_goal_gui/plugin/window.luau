
-- Desktop-only controls installed in the disposable test copy. Never read
-- page addresses, task commands, prompt contents or the viewer binding.
do
	local box = assert(tern.getenv("GOAL_BOX"))
	local focus = {}
	local browser_opens = 0
	local function pane(cx, kind)
		for _, p in cx.session:panes() do
			if p.kind == kind or p.block == kind then return p.pane end
		end
		error("fixture pane absent")
	end
	local function layout(cx, agent, browser)
		local tree = cx.session:layout(cx.session:tab_of(agent))
		local root = tree and tree.root
		return { right = root and root.split == "right" and root[1].pane == agent and root[2].pane == browser,
			floating = cx.session:pane(browser).floating, links = cx.settings:get("link_target"),
			focused = cx.session:focused() == agent }
	end
	if tern.fs.exists(box .. "/standalone") then
		-- No --control endpoint: only automate the fixture's picker choices.
		pick_exec_mode_and_continue = function(cx, _, choose) choose("swarm", cx) end
		pick_model_and_continue = function(cx, _, _, _, choose) choose(nil, cx) end
		tern.on("window_start", function()
			tern.timer(500, function(cx)
				tern.fs.write(box .. "/links", cx.settings:get("link_target"))
				assert(cx:new_block("tern-glab-tui.fixture", {}, "tab"))
			end)
		end)
	end
	tern.on("pane_created", function(ev, cx)
		local info = cx.session:pane(ev.pane)
		if not info or info.kind ~= "browser" then return end
		browser_opens += 1
		local target = box .. "/race"
		if tern.fs.exists(target) then
			local action = tern.fs.read(target, 16)
			tern.fs.remove(target)
			if action == "browser" then
				-- The user leaves while the native page is mounting, before
				-- the Browser open reply and any layout change.
				cx.layout:focus(pane(cx, "tern-glab-tui.fixture"))
			elseif action == "panel-close" then
				cx.layout:close(ev.pane)
			elseif action == "panel-reused" then
				cx.browser:call({ op = "goto", block = ev.pane, url = "about:blank" })
			end
		end
		if tern.fs.exists(box .. "/standalone") then
			local function check(fresh)
				fresh.browser:call({ op = "snapshot", block = ev.pane, root = "#card-p2" }):next(function(result, _, ready)
					if result and result.ok then
						local state = layout(ready, pane(ready, "agent"), ev.pane)
						tern.fs.write(box .. "/card", tern.json.encode(state))
					else
						tern.timer(150, check)
					end
				end)
			end
			tern.timer(200, check)
		end
	end)
	tern.on("focus", function(ev, cx)
		table.insert(focus, { pane = ev.pane, time = tern.now() })
		tern.fs.write(box .. "/focus", tern.json.encode(focus))
		-- A user leaves the new CLI during desktop handoff. This uses
		-- normal focus commands; it never touches a viewer request.
		local target = box .. "/race"
		if tern.fs.exists(target) and tern.fs.read(target, 16) == "agent" and cx.session:pane(ev.pane).kind == "agent" then
			tern.fs.remove(box .. "/race")
			cx.layout:focus(pane(cx, "tern-glab-tui.fixture"))
		end
	end)
	local function command(id, run)
		tern.command({ id = id, title = id, run = run })
	end
	command("fixture", function(cx) assert(cx:new_block("tern-glab-tui.fixture", {}, "tab")) end)
	command("chat", function(cx)
		-- A normal configured local agent pane: no legacy launch command,
		-- no Swarm flags and no GitLab panel binding.
		local pane = cx.agents:start({ cwd = box .. "/chat", prompt = "swarm-check", how = "tab" })
		assert(type(pane) == "number", "normal local agent pane did not open")
	end)
	tern.bind("ctrl+alt+shift+j", "plugin.tern-glab-tui.swarm_flow")
	command("join_terminal", function(cx)
		local destination = cx.session:tab_of(pane(cx, "terminal"))
		assert(cx.layout:move_to_tab(pane(cx, "agent"), destination, { focus = true }))
	end)
	command("move_chat", function(cx)
		assert(cx.layout:move_to_new_tab(pane(cx, "agent"), nil, { focus = true }))
	end)
	command("other_tab", function(cx) assert(cx.layout:new_tab({ cwd = box })) end)
	command("cli", function(cx) cx.layout:focus(pane(cx, "agent")) end)
	command("origin", function(cx) cx.layout:focus(pane(cx, "tern-glab-tui.fixture")) end)
	command("reuse", function(cx) cx.browser:call({ op = "goto", block = pane(cx, "browser"), url = "about:blank" }) end)
	command("back", function(cx) cx.browser:call({ op = "nav", block = pane(cx, "browser"), go = "back" }) end)
	command("type", function(cx)
		local agent = pane(cx, "agent")
		assert(cx.session:focused() == agent)
		cx:run(agent, "swarm-check")
	end)
	command("page", function(cx) cx.layout:focus(pane(cx, "browser")) end)
	command("reload_page", function(cx) cx:action("browser.reload") end)
	command("close_page", function(cx) cx.layout:close(pane(cx, "browser")) end)
	command("close_origin", function(cx) cx.layout:close(pane(cx, "tern-glab-tui.fixture")) end)
	command("close_loading", function(cx) cx.layout:close(pane(cx, "tern-glab-tui.loading")) end)
	command("reference", function(cx)
		cx.browser:call({ op = "snapshot", block = pane(cx, "browser"), root = "#card-p2" }):next(function(r)
			local function ref(node)
				if type(node) ~= "table" then return nil end
				if node.ref ~= nil then return node.ref end
				for _, child in node do
					local found = ref(child)
					if found then return found end
				end
				return nil
			end
			local value = r and ref(r.ok)
			if type(value) == "string" and #value < 128 then
				tern.fs.write(box .. "/reference", value)
			else
				local k = if r and r.error then r.error.kind else nil
				local info = if type(k) == "string" and string.match(k, "^[a-z_]+$") then k else "no-element"
				tern.fs.write(box .. "/reference", if r and r.ok then "!no-ref" else "!" .. info)
			end
		end)
	end)
	command("inspect", function(cx)
		local panes = {}
		local browser, agent
		for _, p in cx.session:panes() do
			if p.kind == "agent" then agent = p.pane end
			if p.kind == "browser" then browser = p.pane end
			table.insert(panes, { pane = p.pane, kind = p.kind, block = p.block, tab = p.tab,
				exited = p.exited ~= nil, focused = p.focused })
		end
		local host = {}
		host.kind = cx.hosts:current().kind
		host.id = cx.hosts:current().id
		host.session = cx.sessions:current().id
		local panel = if browser and agent then layout(cx, agent, browser) else nil
		if panel then
			local page = cx.session:read(browser)
			panel.blank = page.url == "about:blank"
			panel.scrubbed = not string.find(page.url, "#", 1, true)
			panel.back = page.back
			panel.forward = page.forward
			panel.driven = page.driven
		end
		tern.fs.write(box .. "/panes", tern.json.encode({ panes = panes, host = host, focused = cx.session:focused(),
			links = cx.settings:get("link_target"), panel = panel, browser_opens = browser_opens }))
	end)
end
