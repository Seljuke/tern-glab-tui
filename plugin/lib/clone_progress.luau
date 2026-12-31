--!strict
-- Git emits progress on stderr, separated by CR even when no line ends.
-- Only fixed phase names, numbers and known errors can reach the panel.
local M = {}
local STAGES = {
	["Enumerating objects"] = true, ["Counting objects"] = true,
	["Compressing objects"] = true, ["Receiving objects"] = true,
	["Resolving deltas"] = true, ["Updating files"] = true,
	["Checking out files"] = true, ["Filtering content"] = true,
	["Checking connectivity"] = true, ["Writing objects"] = true,
}
local IDLE_MS = 600000
local PREFIX_BYTES = 384

export type Meter = {
	started: number,
	last: number,
	label: string,
	partial: string,
	failure: string?,
	transferring: boolean,
}

function M.new(): Meter
	local now = tern.now()
	return { started = now, last = now, label = "", partial = "", transferring = false }
end

function M.stage(meter: Meter, label: string, transferring: boolean?)
	meter.last = tern.now()
	meter.label = label
	meter.transferring = transferring == true
end

local function line(meter: Meter, text: string)
	local stage, value = string.match(text, "^([A-Za-z ]+):%s*(.*)$")
	if stage == "remote" then stage, value = string.match(value, "^([A-Za-z ]+):%s*(.*)$") end
	if stage and STAGES[stage] then
		local n = tonumber(string.match(value, "^(%d%d?%d?)%%"))
		local label = if n and n <= 100 then stage .. " " .. tostring(n) .. "%" else stage
		local amount, unit = string.match(value, ",%s+(%d+%.?%d*)%s+([KMG]iB)")
		if amount and #amount <= 12 then label ..= " · " .. amount .. " " .. unit end
		meter.label = label
		meter.last = tern.now()
		return
	end
	-- A transport can print many follow-on errors. Keep the first useful
	-- category, never a URL, path, message, or credential.
	if meter.failure then return end
	local http = string.match(text, "HTTP%s+([45]%d%d)%D") or string.match(text, "HTTP%s+([45]%d%d)$")
		or string.match(text, "returned error: ([45]%d%d)")
	if string.find(text, "Disk quota exceeded", 1, true) or string.find(text, "No space left on device", 1, true)
		or string.find(text, "error: unable to write file ", 1, true) then
		meter.failure = "disk"
	elseif string.find(text, "Authentication failed", 1, true) or http == "401" or http == "403" then
		meter.failure = "auth"
	elseif http then
		meter.failure = "HTTP " .. http
	elseif string.find(text, "not found", 1, true) then
		meter.failure = "missing"
	elseif string.find(text, "Could not resolve host", 1, true) or string.find(text, "Connection refused", 1, true)
		or string.find(text, "early EOF", 1, true) or string.find(text, "RPC failed", 1, true)
		or string.find(text, "unexpected disconnect", 1, true) or string.find(text, "Connection reset", 1, true)
		or string.find(text, "Failed to connect", 1, true) then
		meter.failure = "transport"
	end
end

function M.feed(meter: Meter, data: string)
	local pos = 1
	while pos <= #data do
		local stop = string.find(data, "[\r\n]", pos)
		if #meter.partial < PREFIX_BYTES then
			local last = math.min((stop or (#data + 1)) - 1, pos + PREFIX_BYTES - #meter.partial - 1)
			meter.partial ..= string.sub(data, pos, last)
		end
		if not stop then return end
		if meter.partial ~= "" then line(meter, meter.partial) end
		meter.partial = ""
		pos = stop + 1
	end
end

local function duration(ms: number): string
	local seconds = math.floor(ms / 1000)
	return string.format("%d:%02d", math.floor(seconds / 60), seconds % 60)
end

function M.display(meter: Meter): (string, boolean)
	local now = tern.now()
	local idle = now - meter.last
	local text = meter.label .. " · " .. duration(now - meter.started)
	if idle >= 60000 then text ..= " · No progress for " .. duration(idle) end
	return text, idle >= (if meter.transferring then IDLE_MS else 120000)
end

return M
