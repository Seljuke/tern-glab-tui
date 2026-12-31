--!strict
-- Test-only transport for gitlab.request (board-io harness only).
-- The real project resolution and binding use this transport too.
-- It enforces the lexical pin rule for the REST prefixes it serves.
--
-- Routing is driven by fake_state.rest: handlers keyed by exact path,
-- each returning (data, next_page) or (nil, err, status).
-- Unmatched requests fail with 404. Handlers may be stateful (e.g.
-- change the fresh read between board_io's pre-write read and its
-- post-write re-read) to simulate manual-later divergence.

local state = require("./fake_state")

local M = {}

local function pin_blocked(api_path: string): boolean
	local auth = require("./auth")
	local pin_path = auth.pin_project()
	local pin_id = auth.pin_project_id()
	if pin_path == nil and pin_id == nil then
		return false
	end
	if api_path == "/user" or api_path == "/version" then
		return false
	end
	local seg = string.match(api_path, "^/projects/([^/]+)")
	if seg == nil then
		-- Group routes carry no project segment: any pin blocks them
		-- (the real client blocks non-/projects paths outright).
		return true
	end
	local seg_num = tonumber(seg)
	if seg_num ~= nil then
		if pin_id ~= nil then
			return seg_num ~= pin_id
		end
		return true
	end
	if pin_path ~= nil then
		local url = require("./url")
		return string.lower(seg) ~= string.lower(url.encode_component(pin_path))
	end
	return false
end

function M.request(host: string, method: string, api_path: string, opts: any, cb: (any?, any?, string?, number?) -> ())
	local s = state.rest
	table.insert(s.calls, { host = host, method = method, path = api_path, opts = opts })
	if pin_blocked(api_path) then
		cb(nil, nil, "Blocked by pin (fake)", 0)
		return
	end
	local fn = s.handlers[api_path]
	if type(fn) ~= "function" then
		cb(nil, nil, "404 Not Found (fake)", 404)
		return
	end
	-- Paged handlers return (page_data, next_page_string).
	local req: any = { host = host, method = method, path = api_path, opts = opts }
	local data, extra, status = fn(req)
	if data ~= nil then
		local headers: { [string]: string } = {}
		if type(extra) == "string" and extra ~= "" then
			headers["x-next-page"] = extra
		end
		cb(data, { status = status or 200, headers = headers }, nil, status or 200)
	else
		cb(nil, nil, extra or "fake error", status or 0)
	end
end

return M
