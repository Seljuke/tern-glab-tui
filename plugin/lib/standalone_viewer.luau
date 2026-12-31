--!strict
-- Read-only standalone Swarm discovery. The CLI publishes a pane record
-- beside its private projection; this module only parses and checks it.
local M = {}
local root = tostring(tern.plugin.data) .. "/standalone/swarm"
local MAX_RECORD_BYTES = 2048
local MAX_PROC_BYTES = 1024
local MAX_STATUS_BYTES = 8192
local MAX_DEPTH = 64

export type Record = {
	v: number,
	id: string,
	pane: number,
	pid: number,
	start: string,
	window: string,
}

function M.safe_id(id: any): boolean
	return type(id) == "string" and #id == 32 and string.match(id, "^[0-9a-f]+$") ~= nil
end

function M.native_pane(pane: any): boolean
	return type(pane) == "number" and pane > 0 and pane < 2 ^ 44 and pane == math.floor(pane)
end

function M.valid_pid(pid: any): boolean
	return type(pid) == "number" and pid > 0 and pid < 2 ^ 31 and pid == math.floor(pid)
end

function M.valid_start(start: any): boolean
	return type(start) == "string" and #start > 0 and #start <= 24 and string.match(start, "^%d+$") ~= nil
end

function M.valid_window(window: any): boolean
	return type(window) == "string" and #window <= 16 and string.match(window, "^%d*$") ~= nil
end

function M.state_path(id: string): string
	return root .. "/" .. id .. ".json"
end

function M.record_path(pane: number): string
	return root .. "/pane-" .. tostring(pane) .. ".json"
end

local function read_bounded(path: string, max_bytes: number): string?
	-- Keep the missing-file path free of raised errors; the bounded read
	-- still refuses cross-links and anything that is not a regular file.
	if not tern.fs.exists(path) then return nil end
	local ok, raw = pcall(tern.fs.read, path, max_bytes)
	if not ok or type(raw) ~= "string" then return nil end
	return raw
end

function M.read_record(pane: number): Record?
	if not M.native_pane(pane) then return nil end
	local raw = read_bounded(M.record_path(pane), MAX_RECORD_BYTES)
	if raw == nil then return nil end
	local ok, value = pcall(tern.json.decode, raw)
	if not ok or type(value) ~= "table" then return nil end
	local count = 0
	for key in pairs(value) do
		if key ~= "v" and key ~= "id" and key ~= "pane" and key ~= "pid" and key ~= "start" and key ~= "window" then
			return nil
		end
		count += 1
	end
	if count ~= 6 or value.v ~= 1 or not M.safe_id(value.id) or not M.native_pane(value.pane)
		or value.pane ~= pane or not M.valid_pid(value.pid) or not M.valid_start(value.start)
		or not M.valid_window(value.window) then return nil end
	return {
		v = 1,
		id = value.id,
		pane = value.pane,
		pid = value.pid,
		start = value.start,
		window = value.window,
	}
end

-- Linux /proc/<pid>/stat: field 4 is ppid and field 22 is starttime. The
-- command field may contain spaces and closing parentheses, so split after
-- the final ") ".
local function stat_fields(pid: number): (number?, string?)
	if not M.valid_pid(pid) then return nil, nil end
	local raw = read_bounded("/proc/" .. tostring(pid) .. "/stat", MAX_PROC_BYTES)
	if raw == nil then return nil, nil end
	local after = string.match(raw, "^.*%)%s(.*)$")
	if not after then return nil, nil end
	local fields: { string } = {}
	for token in string.gmatch(after, "%S+") do
		table.insert(fields, token)
	end
	local ppid = tonumber(fields[2])
	local start: any = fields[20]
	if ppid == nil or type(start) ~= "string" then return nil, nil end
	if string.match(start, "^%d+$") == nil then return nil, nil end
	return math.floor(ppid), start
end

local own_uid: string? = nil
local function process_uid(path: string): string?
	local raw = read_bounded(path, MAX_STATUS_BYTES)
	if raw == nil then return nil end
	return string.match(raw, "\nUid:%s*(%d+)") or string.match(raw, "^Uid:%s*(%d+)")
end

local function same_user(pid: number): boolean
	if own_uid == nil then own_uid = process_uid("/proc/self/status") end
	if own_uid == nil then return false end
	local uid = process_uid("/proc/" .. tostring(pid) .. "/status")
	return uid ~= nil and uid == own_uid
end

-- Identity of the CLI process: the pinned start time must match and the
-- process must belong to the same user as this Tern half.
function M.process(pid: number, start: string): boolean
	if not M.valid_pid(pid) or not M.valid_start(start) then return false end
	local _, current = stat_fields(pid)
	if current == nil or current ~= start then return false end
	return same_user(pid)
end

-- The CLI runs in the focused local pane, either as the live PTY child or
-- below wrappers/shells that are its ancestors. Walk parents bounded.
function M.ancestry(pid: number, owner_pid: number, start: string): boolean
	if not M.valid_pid(pid) or not M.valid_pid(owner_pid) or not M.valid_start(start) then return false end
	local current = pid
	local seen: { [number]: boolean } = {}
	for depth = 1, MAX_DEPTH do
		if seen[current] then return false end
		seen[current] = true
		local ppid, current_start = stat_fields(current)
		if ppid == nil or current_start == nil then return false end
		if depth == 1 then
			if current_start ~= start or not same_user(current) then return false end
		end
		if current == owner_pid then return true end
		if ppid <= 1 or ppid == current then return false end
		current = ppid
	end
	return false
end

return M
