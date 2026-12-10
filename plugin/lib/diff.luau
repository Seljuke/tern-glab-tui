--!strict
-- Two-counter unified diff hunk parser with bounded cost.

local M = {}

M.MAX_DIFF_BYTES = 262144
M.MAX_PARSED_LINES = 4000

export type DiffLine = {
	kind: "add" | "del" | "ctx",
	old_line: number?,
	new_line: number?,
	text: string,
	id: string,
	label: string,
}

local function trunc72(text: string): string
	local clean = string.gsub(text, "\r$", "")
	clean = string.gsub(clean, "\t", "  ")
	if #clean <= 72 then
		return clean
	end
	return string.sub(clean, 1, 71) .. "…"
end

function M.parse_stats(diff_text: string?): (number, number)
	if type(diff_text) ~= "string" or diff_text == "" then
		return 0, 0
	end
	local adds = 0
	local dels = 0
	local in_hunk = false
	local i = 1
	local n = #diff_text
	while i <= n do
		local nl = string.find(diff_text, "\n", i, true)
		local line: string
		if nl ~= nil then
			line = string.sub(diff_text, i, nl - 1)
			i = nl + 1
		else
			line = string.sub(diff_text, i)
			i = n + 1
		end
		if string.sub(line, 1, 3) == "@@ " and string.match(line, "^@@ %-%d+,?%d* %+%d+,?%d* @@") ~= nil then
			in_hunk = true
		elseif string.sub(line, 1, 11) == "diff --git " then
			in_hunk = false
		elseif in_hunk then
			local first = string.sub(line, 1, 1)
			if first == "+" then
				adds += 1
			elseif first == "-" then
				dels += 1
			end
		end
	end
	return adds, dels
end

function M.parse_lines(diff_text: string?): ({ DiffLine }, boolean)
	if type(diff_text) ~= "string" or diff_text == "" then
		return {}, false
	end
	if #diff_text > M.MAX_DIFF_BYTES then
		return {}, true
	end

	local out: { DiffLine } = {}
	local in_hunk = false
	local old_ln = 0
	local new_ln = 0
	local truncated = false
	local i = 1
	local n = #diff_text

	while i <= n do
		local nl = string.find(diff_text, "\n", i, true)
		local line: string
		if nl ~= nil then
			line = string.sub(diff_text, i, nl - 1)
			i = nl + 1
		else
			line = string.sub(diff_text, i)
			i = n + 1
		end
		line = string.gsub(line, "\r$", "")

		local a, _b, c = string.match(line, "^@@ %-(%d+),?(%d*) %+(%d+),?(%d*) @@")
		if a ~= nil and c ~= nil then
			in_hunk = true
			old_ln = tonumber(a) or 0
			new_ln = tonumber(c) or 0
		elseif string.sub(line, 1, 11) == "diff --git " then
			in_hunk = false
		elseif in_hunk then
			if #out >= M.MAX_PARSED_LINES then
				truncated = true
				break
			end
			local first = string.sub(line, 1, 1)
			if first == "\\" then
				-- "\ No newline at end of file": skip without advancing line counters.
			elseif first == "+" then
				local body = string.sub(line, 2)
				local ln = new_ln
				table.insert(out, {
					kind = "add",
					old_line = nil,
					new_line = ln,
					text = body,
					id = "new:" .. tostring(ln),
					label = "New L" .. tostring(ln) .. " + " .. trunc72(body),
				})
				new_ln += 1
			elseif first == "-" then
				local body = string.sub(line, 2)
				local ln = old_ln
				table.insert(out, {
					kind = "del",
					old_line = ln,
					new_line = nil,
					text = body,
					id = "old:" .. tostring(ln),
					label = "Old L" .. tostring(ln) .. " - " .. trunc72(body),
				})
				old_ln += 1
			elseif first == " " or line == "" then
				local body = if line == "" then "" else string.sub(line, 2)
				local oln = old_ln
				local nln = new_ln
				table.insert(out, {
					kind = "ctx",
					old_line = oln,
					new_line = nln,
					text = body,
					id = "ctx:" .. tostring(oln) .. ":" .. tostring(nln),
					label = "Ctx L" .. tostring(oln) .. "/L" .. tostring(nln) .. "   " .. trunc72(body),
				})
				old_ln += 1
				new_ln += 1
			end
		end
	end

	return out, truncated
end

function M.context_snippet(lines: { DiffLine }, target_id: string, radius: number?): (string, number?)
	local r = radius or 2
	local idx: number? = nil
	for i, ln in lines do
		if ln.id == target_id then
			idx = i
			break
		end
	end
	if idx == nil then
		return "", nil
	end
	local lo = math.max(1, idx - r)
	local hi = math.min(#lines, idx + r)
	local rows = table.create(hi - lo + 1)
	local start_num: number? = nil
	for i = lo, hi do
		local ln = lines[i]
		local pointer = if i == idx then ">" else " "
		local sigil = if ln.kind == "add" then "+" elseif ln.kind == "del" then "-" else " "
		local num = ln.new_line or ln.old_line or 0
		if start_num == nil and num > 0 then
			start_num = num
		end
		rows[i - lo + 1] = string.format("%s %4d %s %s", pointer, num, sigil, ln.text)
	end
	return table.concat(rows, "\n"), start_num
end

return M
