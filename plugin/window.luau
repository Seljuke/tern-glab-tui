--!strict
-- Window half entry for tern-glab-tui: lightweight command and GitLab link router.

local BLOCK_KIND = "tern-glab-tui.gitlab"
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

tern.route.link(function(link, cx)
	local raw_url = link.url
	if type(raw_url) ~= "string" then
		return nil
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
