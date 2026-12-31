--!strict
-- Test-only fake for plugin/lib/auth.luau (board-io harness only).
-- Pin state lives in fake_state (reset by the harness host per
-- scenario).

local state = require("./fake_state")

local M = {}

function M.pin_project(): string?
	local v = state.pin_path
	return if type(v) == "string" and v ~= "" then v else nil
end

function M.pin_project_id(): number?
	local v = state.pin_id
	return if type(v) == "number" then v else nil
end

function M.get_profile(host: string?): any
	if type(host) == "string" and host ~= "" then
		return { host = host, api_origin = "http://127.0.0.1:1" }
	end
	return nil, "invalid host"
end

function M.resolve_token(_host: string, _refresh: boolean, cb: any)
	cb({ token = "board-io-fixture" }, nil)
end

function M.is_project_allowed(project_path: string?, project_id: number?): boolean
	local pin_path = M.pin_project()
	local pin_id = M.pin_project_id()
	if pin_path == nil and pin_id == nil then
		return true
	end
	if pin_id ~= nil and project_id ~= nil and tonumber(project_id) ~= pin_id then
		return false
	end
	if pin_path ~= nil then
		if project_path ~= nil then
			return string.lower(project_path) == string.lower(pin_path)
		end
		return pin_id ~= nil and project_id == pin_id
	end
	return true
end

return M
