--!strict
-- Pure reader for the launch mailbox written by omp/swarm/logic/mailbox.ts.
-- Stored IIDs are positive, strictly ascending and bounded. An empty list
-- is legal only in a close-only terminal, never as a board-work request.

local M = {}

local MAX_IIDS = 24
local MAX_BYTES = 4096
local MAX_EXACT_IID = 9007199254740991 -- Largest safe integer shared with JS.

type MailboxRecord = {
	v: number,
	iids: { number },
	terminal: boolean?,
	close_only: boolean?,
	host: string?,
	project_id: number?,
}

function M.parse_mailbox_payload(raw: string?): MailboxRecord?
	if type(raw) ~= "string" or raw == "" or #raw > MAX_BYTES then
		return nil
	end
	local text: string = raw
	local pos = 1
	local function skip_space()
		while true do
			local byte = string.byte(text, pos)
			if byte ~= 32 and byte ~= 9 and byte ~= 10 and byte ~= 13 then
				return
			end
			pos += 1
		end
	end
	local function take(token: string): boolean
		skip_space()
		if string.sub(text, pos, pos + #token - 1) ~= token then
			return false
		end
		pos += #token
		return true
	end
	local function take_iid(): number?
		skip_space()
		local byte = string.byte(text, pos)
		if byte == nil or byte < 49 or byte > 57 then
			return nil
		end
		local iid = 0
		while byte ~= nil and byte >= 48 and byte <= 57 do
			iid = iid * 10 + (byte - 48)
			if iid > MAX_EXACT_IID then
				return nil
			end
			pos += 1
			byte = string.byte(text, pos)
		end
		return iid
	end

	-- Only a top-level object and one flat integer list are recognized.
	-- Match literal keys instead of decoding strings or recursing on values.
	if not take("{") then
		return nil
	end
	local has_version = false
	local iids: { number }? = nil
	local terminal: boolean? = nil
	repeat
		if take('"v"') then
			if has_version or not take(":") or not take("1") then
				return nil
			end
			has_version = true
		elseif take('"iids"') then
			if iids ~= nil or not take(":") or not take("[") then
				return nil
			end
			local ids: { number } = {}
			if not take("]") then
				local prev = 0
				repeat
					if #ids == MAX_IIDS then
						return nil
					end
					local iid = take_iid()
					if iid == nil or iid <= prev then
						return nil
					end
					ids[#ids + 1] = iid
					prev = iid
				until not take(",")
				if not take("]") then
					return nil
				end
			end
			iids = ids
		elseif take('"terminal"') then
			if terminal ~= nil or not take(":") or not take("true") then
				return nil
			end
			terminal = true
		else
			return nil
		end
	until not take(",")

	if not has_version or iids == nil or (#iids == 0 and terminal ~= true) or not take("}") then
		return nil
	end
	skip_space()
	if pos <= #text then
		return nil
	end
	return { v = 1, iids = iids, terminal = terminal, close_only = if #iids == 0 then true else nil }
end

-- The entire snapshot is rejected if any IID is outside the confirmed
-- launch's eligible subset. Only the launch supplies host/project identity.
function M.confirm_launch_mailbox(raw: string?, launch: any): MailboxRecord?
	if type(launch) ~= "table" then
		return nil
	end
	local rec = M.parse_mailbox_payload(raw)
	if rec == nil then
		return nil
	end
	local allowed = launch.iids
	for _, iid in rec.iids do
		if type(allowed) ~= "table" or table.find(allowed, iid) == nil then
			return nil
		end
	end
	if type(launch.host) == "string" and launch.host ~= "" then
		rec.host = launch.host
	end
	if type(launch.project_id) == "number" then
		rec.project_id = launch.project_id
	end
	return rec
end

-- Canonical mailbox file name for a launch id: hex only, 8..64 chars.
function M.mailbox_file_name(launch_id: string?): string?
	if type(launch_id) ~= "string" or #launch_id < 8 or #launch_id > 64 then
		return nil
	end
	if string.match(launch_id, "^[0-9a-fA-F]+$") == nil then
		return nil
	end
	return launch_id .. ".mailbox.json"
end

return M
