--!strict
-- Window half entry for tern-glab-tui: lightweight command and GitLab MR link router.

local BLOCK_KIND = "tern-glab-tui.mrs"
local BYPASS_SUFFIX = "#tern-glab-browser"

tern.command({
	id = "open",
	title = "GitLab: Merge Requests",
	icon = "merge",
	group = "GitLab MRs",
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
			cx:toast("error", "Could not open GitLab MRs", "Block " .. BLOCK_KIND .. " is not ready on this host.")
		end
	end,
})

tern.route.link(function(link, cx)
	local raw_url = link.url
	if type(raw_url) ~= "string" then
		return nil
	end

	-- Explicit browser open from inside the plugin bypasses MR link interception.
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

	local authority, project_path, iid, tail =
		string.match(base, "^https?://([^/%?#@]+)/(.+)/%-/merge_requests/(%d+)(.*)$")
	if authority == nil then
		authority, project_path, iid, tail =
			string.match(base, "^https?://([^/%?#@]+)/(.+)/merge_requests/(%d+)(.*)$")
	end
	if authority == nil or project_path == nil or iid == nil then
		return nil
	end
	if tail ~= "" and string.sub(tail, 1, 1) ~= "/" then
		return nil
	end
	if string.find(project_path, "..", 1, true) ~= nil or string.find(project_path, "/", 1, true) == nil then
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

	local host = string.lower((string.gsub(string.gsub(authority, ":443$", ""), ":80$", "")))
	local tab = "overview"
	if tail == "/diffs" or string.sub(tail, 1, 7) == "/diffs/" then
		tab = "changes"
	elseif tail == "/commits" or string.sub(tail, 1, 9) == "/commits/" then
		tab = "commits"
	elseif tail == "/pipelines" or string.sub(tail, 1, 11) == "/pipelines/" then
		tab = "pipelines"
	end

	return {
		block = BLOCK_KIND,
		args = { host, project_path, iid, tab },
	}
end)
