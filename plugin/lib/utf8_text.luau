--!strict
-- Pure: UTF-8-safe string prefix (character boundary cut). Shared by swarm_state / notes.

local M = {}

-- Longest prefix of `s` of at most `limit` bytes ending on a UTF-8 character boundary.
-- Invalid bytes stop the prefix before them, so the result is always valid UTF-8.
function M.utf8_prefix(s: string, limit: number): string
	if type(s) ~= "string" then
		return ""
	end
	if type(limit) ~= "number" or limit <= 0 then
		return ""
	end
	if #s <= limit then
		return s
	end
	local i = 1
	local last = 0
	while i <= limit do
		local b = string.byte(s, i)
		if b == nil then
			break
		end
		-- if-expression: no `end` (that would close the while).
		local len = if b < 0x80 then 1
			elseif b >= 0xC2 and b <= 0xDF then 2
			elseif b >= 0xE0 and b <= 0xEF then 3
			elseif b >= 0xF0 and b <= 0xF4 then 4
			else 0
		if len == 0 or i + len - 1 > limit then
			break
		end
		local ok = true
		for j = 1, len - 1 do
			local c = string.byte(s, i + j)
			if c == nil or c < 0x80 or c > 0xBF then
				ok = false
				break
			end
		end
		if not ok then
			break
		end
		last = i + len - 1
		i = last + 1
	end
	if last <= 0 then
		return ""
	end
	return string.sub(s, 1, last)
end

return M
