--!strict
-- Pure: POSIX-style shell word split / quote / join for Tern agents:start command lines.
-- Proven: double quotes, single quotes, and backslash escapes each produce one argv element.

local M = {}

-- Quote one argv element for Tern's POSIX-like split. Prefer double quotes
-- with \ and " escaped when the token needs protection; bare tokens stay bare.
function M.shell_quote(s: any): string?
	if type(s) ~= "string" then
		return nil
	end
	if string.find(s, "%z") ~= nil then
		return nil
	end
	-- Newline / CR cannot be safely quoted for agents:start — refuse.
	if string.find(s, "[\r\n]") ~= nil then
		return nil
	end
	-- Safe unquoted: nonempty, no whitespace or shell-specials Tern's split cares about.
	if s ~= "" and string.find(s, "[%s\"'\\;|&$`<>%(%)%{%}%[%]!*?~#]") == nil then
		return s
	end
	local escaped = string.gsub(s, '([\\"])', "\\%1")
	return '"' .. escaped .. '"'
end

-- Split a command string the way Tern does for agents:start (POSIX word split).
-- Returns nil on unclosed quotes or a trailing bare backslash.
function M.shell_tokenize(command: any): { string }?
	if type(command) ~= "string" then
		return nil
	end
	local s = command
	local n = #s
	local tokens: { string } = {}
	local i = 1
	while i <= n do
		while i <= n and string.match(string.sub(s, i, i), "%s") do
			i += 1
		end
		if i > n then
			break
		end
		local buf: { string } = {}
		local in_single = false
		local in_double = false
		while i <= n do
			local c = string.sub(s, i, i)
			if not in_single and not in_double then
				if string.match(c, "%s") then
					break
				elseif c == "'" then
					in_single = true
					i += 1
				elseif c == '"' then
					in_double = true
					i += 1
				elseif c == "\\" then
					i += 1
					if i > n then
						return nil
					end
					table.insert(buf, string.sub(s, i, i))
					i += 1
				else
					table.insert(buf, c)
					i += 1
				end
			elseif in_single then
				if c == "'" then
					in_single = false
					i += 1
				else
					table.insert(buf, c)
					i += 1
				end
			else
				-- double quotes
				if c == '"' then
					in_double = false
					i += 1
				elseif c == "\\" then
					i += 1
					if i > n then
						return nil
					end
					local n2 = string.sub(s, i, i)
					if n2 == '"' or n2 == "\\" or n2 == "$" or n2 == "`" or n2 == "\n" then
						table.insert(buf, n2)
					else
						table.insert(buf, "\\")
						table.insert(buf, n2)
					end
					i += 1
				else
					table.insert(buf, c)
					i += 1
				end
			end
		end
		if in_single or in_double then
			return nil
		end
		table.insert(tokens, table.concat(buf))
	end
	return tokens
end

function M.join_command(tokens: { string }): string?
	if type(tokens) ~= "table" or #tokens == 0 then
		return nil
	end
	local parts: { string } = {}
	for _, tok in ipairs(tokens) do
		local q = M.shell_quote(tok)
		if q == nil then
			return nil
		end
		table.insert(parts, q)
	end
	return table.concat(parts, " ")
end

-- Basename of a path-like token (last / segment).
function M.basename(token: string): string
	return string.match(token, "([^/]+)$") or token
end

export type SwarmMultiFlags = {
	issues: string,
	base: string,
	lead_branch: string?,
	-- Triaged route: --swarm-triaged (allows 1..24 --swarm-issues).
	triaged: boolean?,
	-- Verify-only CSV; omitted entirely when empty/nil.
	verify_only: string?,
	-- Configured default is protected from reuse, never a source base.
	default_branch: string?,
}

export type SwarmLaunch =
	{ mode: "single-issue", iid: number, branch: string, base: string }
	| { mode: "mr", iid: number, base: string, head: string }

function M.is_git_object_id(value: any): boolean
	return type(value) == "string" and (#value == 40 or #value == 64)
		and string.match(value, "^[0-9a-fA-F]+$") ~= nil and string.match(value, "^0+$") == nil
end

function M.is_safe_swarm_branch(name: any): boolean
	if type(name) ~= "string" or #name == 0 or #name > 255
		or string.sub(name, 1, 1) == "-" or string.sub(name, 1, 1) == "/"
		or string.sub(name, -1) == "/" or string.sub(name, -1) == "."
		or name == "@" or string.find(name, "@{", 1, true) ~= nil
		or string.find(name, "//", 1, true) ~= nil or string.find(name, "..", 1, true) ~= nil
		or string.find(name, "[%s%z\1-\31\127~^:?*%[\\]") ~= nil then
		return false
	end
	for component in string.gmatch(name, "[^/]+") do
		if string.sub(component, 1, 1) == "." or string.sub(component, -5) == ".lock" then
			return false
		end
	end
	return true
end

function M.is_safe_swarm_iid(iid: any): boolean
	return type(iid) == "number" and iid >= 1 and iid <= 9007199254740991 and iid % 1 == 0
end

local function swarm_launch_token(launch: any): string?
	if type(launch) ~= "table" or not M.is_safe_swarm_iid(launch.iid) or not M.is_git_object_id(launch.base) then
		return nil
	end
	local base = string.lower(launch.base)
	local iid = string.format("%.0f", launch.iid)
	if launch.mode == "single-issue" and M.is_safe_swarm_branch(launch.branch) and launch.head == nil then
		return "single-issue:" .. iid .. ":" .. launch.branch .. ":" .. base
	end
	if launch.mode == "mr" and launch.branch == nil and M.is_git_object_id(launch.head) and #launch.head == #base then
		return "mr:" .. iid .. ":" .. base .. ":" .. string.lower(launch.head)
	end
	return nil
end

export type ModelChoice = { selector: string, effort: string? }

local EFFORT_RANK: { [string]: number } = {
	minimal = 1, low = 2, medium = 3, high = 4, xhigh = 5, max = 6, persistent = 7,
}

function M.effort_rank(level: any): number?
	return if type(level) == "string" then EFFORT_RANK[level] else nil
end

-- The host filters the catalog; the window checks the same grammar before
-- rewriting argv. Tilde is part of an OpenRouter vendor name, not a path.
function M.model_provider(selector: string): string?
	local provider, rest = string.match(selector, "^([A-Za-z0-9][A-Za-z0-9._%-]*)/(.+)$")
	if not provider or not rest or string.sub(rest, -1) == "/" then return nil end
	provider = string.lower(provider)
	if provider == "auto" or provider == "router" then return nil end
	if string.sub(rest, 1, 1) == "~" then
		if provider ~= "openrouter" or not string.match(rest, "^~[A-Za-z0-9][A-Za-z0-9._%-]*/") then return nil end
		rest = string.sub(rest, 2)
	end
	while rest ~= "" do
		local seg, tail = string.match(rest, "^([^/]+)/?(.*)$")
		if not seg or not string.match(seg, "^[A-Za-z0-9][A-Za-z0-9._%:%@%-%+]*$") then return nil end
		local lower = string.lower(seg)
		if lower == "auto" or lower == "router" or string.sub(lower, -5) == ":free" then return nil end
		rest = tail
	end
	return provider
end

-- Worker model for --swarm-worker-model: non-empty, no leading dash,
-- no whitespace or control characters. Further slashes/colons are allowed.
function M.is_safe_swarm_worker_model(selector: string?): boolean
	if type(selector) ~= "string" or selector == "" then
		return false
	end
	if string.sub(selector, 1, 1) == "-" then
		return false
	end
	if string.find(selector, "[%s%z\1-\31\127]") ~= nil then
		return false
	end
	return true
end

-- Multi flags and a trusted single/MR launch token are mutually exclusive.
-- Protect the latter from conflicting flags in the configured command.
function M.append_swarm_command(
	command: string?,
	extension_path: string,
	state_path: string,
	multi: SwarmMultiFlags?,
	worker_model: string?,
	launch: SwarmLaunch?
): string?
	if type(extension_path) ~= "string" or extension_path == "" then
		return nil
	end
	if type(state_path) ~= "string" or state_path == "" then
		return nil
	end
	if string.sub(extension_path, 1, 1) ~= "/" or string.sub(state_path, 1, 1) ~= "/" then
		return nil
	end
	local tokens: { string }
	if type(command) ~= "string" or command == "" then
		tokens = { "omp" }
	else
		local parsed = M.shell_tokenize(command)
		if parsed == nil or #parsed == 0 then
			return nil
		end
		tokens = parsed
	end
	for i = 2, #tokens do
		local arg = tokens[i]
		local flag = string.match(arg, "^([^=]+)=") or arg
		if flag == "--swarm-launch"
			or (multi ~= nil and multi.default_branch ~= nil and (flag == "--swarm-default" or flag == "--"))
			or (launch ~= nil and (flag == "--" or flag == "--swarm-issues" or flag == "--swarm-verify-only")) then
			return nil
		end
	end
	table.insert(tokens, "--extension")
	table.insert(tokens, extension_path)
	table.insert(tokens, "--swarm-state")
	table.insert(tokens, state_path)
	if launch ~= nil then
		local token = swarm_launch_token(launch)
		if multi ~= nil or token == nil then
			return nil
		end
		table.insert(tokens, "--swarm-launch")
		table.insert(tokens, token)
	end
	if type(multi) == "table" then
		if type(multi.issues) ~= "string" or multi.issues == "" then
			return nil
		end
		if type(multi.base) ~= "string" or multi.base == "" or string.sub(multi.base, 1, 1) == "-" then
			return nil
		end
		if string.find(multi.base, "[\r\n%z]") ~= nil or string.find(multi.issues, "[\r\n%z]") ~= nil then
			return nil
		end
		table.insert(tokens, "--swarm-issues")
		table.insert(tokens, multi.issues)
		table.insert(tokens, "--swarm-base")
		table.insert(tokens, multi.base)
		if multi.default_branch ~= nil then
			if not M.is_safe_swarm_branch(multi.default_branch) then
				return nil
			end
			table.insert(tokens, "--swarm-default")
			table.insert(tokens, multi.default_branch)
		end
		if multi.triaged == true then
			table.insert(tokens, "--swarm-triaged")
		end
		if type(multi.verify_only) == "string" and multi.verify_only ~= "" then
			if string.find(multi.verify_only, "[\r\n%z]") ~= nil then
				return nil
			end
			table.insert(tokens, "--swarm-verify-only")
			table.insert(tokens, multi.verify_only)
		end
		if type(multi.lead_branch) == "string" and multi.lead_branch ~= "" then
			if string.find(multi.lead_branch, "[\r\n%z]") ~= nil or string.sub(multi.lead_branch, 1, 1) == "-" then
				return nil
			end
			table.insert(tokens, "--swarm-lead-branch")
			table.insert(tokens, multi.lead_branch)
		end
	end
	if worker_model ~= nil then
		if not M.is_safe_swarm_worker_model(worker_model) then
			return nil
		end
		table.insert(tokens, "--swarm-worker-model")
		table.insert(tokens, worker_model)
	end
	return M.join_command(tokens)
end

return M
