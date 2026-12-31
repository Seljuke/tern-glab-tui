--!strict
-- Pure multi-issue mark store for Swarm (one project, max 24).

local M = {}

export type Snapshot = {
	host: string,
	project_id: number,
	project_path: string,
	iid: number,
	title: string,
}

export type Store = {
	by_key: { [string]: Snapshot },
	order: { string },
}

local MAX_MARKS = 24

local function mark_key(host: string, project_id: number, iid: number): string
	return string.format("%s\0%d\0%d", host, project_id, iid)
end

function M.new(): Store
	return {
		by_key = {},
		order = {},
	}
end

function M.count(store: Store): number
	return #store.order
end

function M.has(store: Store, host: string, project_id: number, iid: number): boolean
	if type(host) ~= "string" or type(project_id) ~= "number" or type(iid) ~= "number" then
		return false
	end
	return store.by_key[mark_key(host, project_id, iid)] ~= nil
end

function M.clear(store: Store)
	store.by_key = {}
	store.order = {}
end

function M.list(store: Store): { Snapshot }
	local snaps: { Snapshot } = {}
	for _, k in ipairs(store.order) do
		local s = store.by_key[k]
		if s ~= nil then
			table.insert(snaps, s)
		end
	end
	table.sort(snaps, function(a, b)
		return a.iid < b.iid
	end)
	return snaps
end

local function remove_key(store: Store, key: string)
	if store.by_key[key] == nil then
		return
	end
	store.by_key[key] = nil
	local order: { string } = {}
	for _, k in ipairs(store.order) do
		if k ~= key then
			table.insert(order, k)
		end
	end
	store.order = order
end

function M.remove_iids(store: Store, host: string, project_id: number, iids: { number })
	if type(host) ~= "string" or type(project_id) ~= "number" or type(iids) ~= "table" then
		return
	end
	for _, iid in ipairs(iids) do
		if type(iid) == "number" then
			remove_key(store, mark_key(host, project_id, iid))
		end
	end
end

local function valid_snapshot(item: any): Snapshot?
	if type(item) ~= "table" then
		return nil
	end
	if type(item.host) ~= "string" or item.host == "" then
		return nil
	end
	if type(item.project_id) ~= "number" or item.project_id ~= item.project_id then
		return nil
	end
	if type(item.project_path) ~= "string" or item.project_path == "" then
		return nil
	end
	if type(item.iid) ~= "number" or item.iid ~= item.iid or item.iid < 1 then
		return nil
	end
	local title = if type(item.title) == "string" then item.title else ""
	return {
		host = item.host,
		project_id = math.floor(item.project_id),
		project_path = item.project_path,
		iid = math.floor(item.iid),
		title = title,
	}
end

-- Returns "marked" | "unmarked" | "limit" | "project". Invalid snapshots → "project"
-- (caller may map missing path to the shared invalid-target toast before calling).
function M.toggle(store: Store, item: Snapshot): string
	local snap = valid_snapshot(item)
	if snap == nil then
		return "project"
	end
	local key = mark_key(snap.host, snap.project_id, snap.iid)
	if store.by_key[key] ~= nil then
		remove_key(store, key)
		return "unmarked"
	end
	if #store.order >= MAX_MARKS then
		return "limit"
	end
	-- One project per store (first mark locks host+project_id).
	if #store.order > 0 then
		local first_key = store.order[1]
		local first = store.by_key[first_key]
		if first ~= nil then
			if first.host ~= snap.host or first.project_id ~= snap.project_id then
				return "project"
			end
		end
	end
	store.by_key[key] = snap
	table.insert(store.order, key)
	return "marked"
end

-- Mark every item on the page, or unmark them all when every page row is already marked.
function M.toggle_page(store: Store, items: { Snapshot }): string
	if type(items) ~= "table" or #items == 0 then
		return "unmarked"
	end
	local function valid(it: any): Snapshot?
		return valid_snapshot(it)
	end
	-- Target project: store lock, else first valid row on the page.
	local lock_host: string? = nil
	local lock_pid: number? = nil
	if #store.order > 0 then
		local first = store.by_key[store.order[1]]
		if first ~= nil then
			lock_host = first.host
			lock_pid = first.project_id
		end
	end
	if lock_host == nil then
		for _, it in ipairs(items) do
			local snap = valid(it)
			if snap ~= nil then
				lock_host = snap.host
				lock_pid = snap.project_id
				break
			end
		end
	end
	if lock_host == nil or lock_pid == nil then
		return "project"
	end
	local same: { Snapshot } = {}
	local foreign = false
	for _, it in ipairs(items) do
		local snap = valid(it)
		if snap == nil then
			foreign = true
		elseif snap.host ~= lock_host or snap.project_id ~= lock_pid then
			foreign = true
		else
			table.insert(same, snap)
		end
	end
	if #same == 0 then
		return "project"
	end
	local all_marked = true
	for _, snap in ipairs(same) do
		if not M.has(store, snap.host, snap.project_id, snap.iid) then
			all_marked = false
			break
		end
	end
	if all_marked then
		for _, snap in ipairs(same) do
			M.toggle(store, snap)
		end
		return "unmarked"
	end
	local hit_limit = false
	for _, snap in ipairs(same) do
		if not M.has(store, snap.host, snap.project_id, snap.iid) then
			local r = M.toggle(store, snap)
			if r == "limit" then
				hit_limit = true
				break
			end
		end
	end
	if hit_limit then
		return "limit"
	end
	if foreign then
		return "project"
	end
	return "marked"
end

M.MAX_MARKS = MAX_MARKS

return M
