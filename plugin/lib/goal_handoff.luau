--!strict
-- One-shot VM replacement records. The CLI creates this private directory.
-- No Browser URL, subscription token or GitLab credential belongs here.
local M = {}
local root = tostring(tern.plugin.data) .. "/swarm/"
local MAX_BYTES = 32768
local TTL = 15000

function M.put(name: string, value: any): boolean
	local listed, entries = pcall(tern.fs.list, root)
	if not listed or table.find(entries, name) then return false end
	local encoded = tern.json.encode({ at = tern.now(), value = value })
	if #encoded > MAX_BYTES then return false end
	local wrote = pcall(tern.fs.write, root .. name, encoded)
	return wrote
end

function M.take(name: string, accept: ((any) -> boolean)?): any
	local path = root .. name
	local read, encoded = pcall(tern.fs.read, path, MAX_BYTES)
	if not read then return nil end
	local ok, record = pcall(tern.json.decode, encoded)
	local now = tern.now()
	if not ok or type(record) ~= "table" or type(record.at) ~= "number" or type(record.value) ~= "table"
		or now < record.at or now - record.at >= TTL then
		pcall(tern.fs.remove, path)
		return nil
	end
	if accept and not accept(record.value) then return nil end
	return if pcall(tern.fs.remove, path) then record.value else nil
end

return M
