--!strict
-- Parse and sanitize swarm state JSON for state-file pruning.
-- Mirrors omp/swarm/logic caps (epoch ms numbers; no result bodies).

local utf8_text = require("./utf8_text")

local M = {}

local STATE_MAX_BYTES = 196608
local MAX_NODES = 72
local ID_CAP = 32
local TITLE_CAP = 80
local NOTE_CAP = 160
local ERROR_CAP = 200
local TOOL_CAP = 40
local AGENT_ID_CAP = 48

-- C0 controls + bidirectional isolates/overrides (U+200E/F, U+202A-E, U+2066-9).
local CTRL = "[%z\1-\8\11\12\14-\31\127]"
local BIDI_PATS = {
	"\226\128\142", -- U+200E LRM
	"\226\128\143", -- U+200F RLM
	"\226\128\170", -- U+202A LRE
	"\226\128\171", -- U+202B RLE
	"\226\128\172", -- U+202C PDF
	"\226\128\173", -- U+202D LRO
	"\226\128\174", -- U+202E RLO
	"\226\129\166", -- U+2066 LRI
	"\226\129\167", -- U+2067 RLI
	"\226\129\168", -- U+2068 FSI
	"\226\129\169", -- U+2069 PDI
}

local DRAW_STATES: { [string]: boolean } = {
	pending = true,
	running = true,
	checking = true,
	done = true,
	failed = true,
	aborted = true,
}

local function sanitize_text(input: any, cap: number): string
	if type(input) ~= "string" then
		return ""
	end
	local cleaned = string.gsub(input, CTRL, "")
	for _, pat in ipairs(BIDI_PATS) do
		cleaned = string.gsub(cleaned, pat, "")
	end
	cleaned = string.match(cleaned, "^%s*(.-)%s*$") or cleaned
	if cap <= 0 then
		return ""
	end
	-- Cut on a UTF-8 character boundary (never mid "ç" / emoji).
	return utf8_text.utf8_prefix(cleaned, cap)
end

local function as_epoch_ms(v: any): number?
	if type(v) == "number" and v == v and v >= 0 then
		return math.floor(v)
	end
	return nil
end


-- Branch name for multi-issue swarm nodes (same rule as TS side).
function M.is_valid_branch_name(name: any): boolean
	if type(name) ~= "string" then
		return false
	end
	local n = #name
	if n < 1 or n > 100 then
		return false
	end
	if string.sub(name, 1, 1) == "-" or string.sub(name, 1, 1) == "/" or string.sub(name, 1, 1) == "." then
		return false
	end
	local last = string.sub(name, -1)
	if last == "/" or last == "." then
		return false
	end
	-- No slash-separated part may end with ".lock" (git rejects a.lock/b).
	for part in string.gmatch(name, "[^/]+") do
		if string.sub(part, -5) == ".lock" then
			return false
		end
	end
	if string.find(name, "..", 1, true) or string.find(name, "//", 1, true) or string.find(name, "/.", 1, true) then
		return false
	end
	if string.find(name, "[^A-Za-z0-9._/-]") then
		return false
	end
	return true
end

local function parse_node(raw: any): { [string]: any }?
	if type(raw) ~= "table" then
		return nil
	end
	local id = sanitize_text(raw.id, ID_CAP)
	if id == "" or not string.match(id, "^[A-Z][A-Za-z0-9]*$") then
		return nil
	end
	local title = sanitize_text(raw.title, TITLE_CAP)
	if title == "" then
		return nil
	end
	local state = if type(raw.state) == "string" and DRAW_STATES[raw.state] then raw.state else "pending"
	local needs: { string } = {}
	if type(raw.needs) == "table" then
		for _, d in ipairs(raw.needs) do
			local dep = sanitize_text(d, ID_CAP)
			if dep ~= "" and #needs < 23 then
				table.insert(needs, dep)
			end
		end
	end
	local tries = 0
	if type(raw.tries) == "number" and raw.tries >= 0 then
		tries = math.min(3, math.floor(raw.tries))
	end
	local node: { [string]: any } = {
		id = id,
		title = title,
		needs = needs,
		state = state,
		tries = tries,
	}
	local started = as_epoch_ms(raw.startedAt)
	if started ~= nil then
		node.startedAt = started
	end
	local ended = as_epoch_ms(raw.endedAt)
	if ended ~= nil then
		node.endedAt = ended
	end
	if type(raw.tokens) == "number" and raw.tokens >= 0 then
		node.tokens = math.floor(raw.tokens)
	end
	local tool = sanitize_text(raw.tool, TOOL_CAP)
	if tool ~= "" then
		node.tool = tool
	end
	local agent_id = sanitize_text(raw.agentId, AGENT_ID_CAP)
	if agent_id ~= "" then
		node.agentId = agent_id
	end
	local note = sanitize_text(raw.note, NOTE_CAP)
	if note ~= "" then
		node.note = note
	end
	if type(raw.checks) == "table" and type(raw.checks.passed) == "number" and type(raw.checks.total) == "number" then
		node.checks = {
			passed = math.max(0, math.floor(raw.checks.passed)),
			total = math.max(0, math.floor(raw.checks.total)),
		}
	end
	-- Optional multi-issue fields: drop invalid, keep node.
	local br = raw.branch
	if type(br) == "string" and M.is_valid_branch_name(br) then
		node.branch = br
	end
	if type(raw.issues) == "table" then
		local iids: { number } = {}
		for _, v in ipairs(raw.issues) do
			if type(v) == "number" and v == v and v >= 1 and v == math.floor(v) and #iids < 24 then
				local dup = false
				for _, e in ipairs(iids) do
					if e == v then
						dup = true
						break
					end
				end
				if not dup then
					table.insert(iids, math.floor(v))
				end
			end
		end
		if #iids >= 1 then
			node.issues = iids
		end
	end
	local st = raw.stage
	if st == "investigate" or st == "implement" or st == "verify" then
		node.stage = st
	end
	-- Never keep result / handoff / free-text bodies from hostile JSON.
	return node
end

-- Parse raw JSON string (or already-decoded table) into draw state, or nil.
function M.parse_draw_state(raw: any, max_bytes: number?): { [string]: any }?
	local limit = if type(max_bytes) == "number" and max_bytes > 0 then math.floor(max_bytes) else STATE_MAX_BYTES
	local data: any = raw
	if type(raw) == "string" then
		if #raw > limit then
			return nil
		end
		local ok, decoded = pcall(tern.json.decode, raw)
		if not ok or type(decoded) ~= "table" then
			return nil
		end
		data = decoded
	elseif type(raw) ~= "table" then
		return nil
	end

	if data.v ~= 1 then
		return nil
	end
	local startedAt = as_epoch_ms(data.startedAt)
	local updatedAt = as_epoch_ms(data.updatedAt)
	if startedAt == nil or updatedAt == nil then
		return nil
	end
	local seq = 0
	if type(data.seq) == "number" and data.seq >= 0 then
		seq = math.floor(data.seq)
	end
	local nodes_in = data.nodes
	if type(nodes_in) ~= "table" then
		return nil
	end
	local nodes: { any } = {}
	for _, n in ipairs(nodes_in) do
		if #nodes >= MAX_NODES then
			break
		end
		local node = parse_node(n)
		if node ~= nil then
			table.insert(nodes, node)
		end
	end
	-- Empty nodes allowed (no plan yet / Drawing the plan).
	local out: { [string]: any } = {
		v = 1,
		seq = seq,
		startedAt = startedAt,
		updatedAt = updatedAt,
		ended = data.ended == true,
		nodes = nodes,
	}
	local err = sanitize_text(data.error, ERROR_CAP)
	if err ~= "" then
		out.error = err
	end
	return out
end

M.STATE_MAX_BYTES = STATE_MAX_BYTES

return M
