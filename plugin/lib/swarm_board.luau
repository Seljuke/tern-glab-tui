--!strict
-- Pure board-destination reducer for the swarm "move to Doing" transition.
--
-- No tern calls, no I/O, no network: decide() is a pure function over
-- normalized, injected fixtures. Host wiring (polling, fresh reads,
-- GraphQL calls) is intentionally out of scope; this module only decides
-- whether a write is safe and exactly what ID-only payload it would carry.
--
-- The adapter supplies applicable boards (verified owner and issue filters)
-- and fresh issue membership (an opened/closed state, a label GID set and,
-- for status workflows, a verified current status GID). List roles and IDs
-- describe configuration, not the issue's position.
--
-- Both a write and "already-destination" carry the verified destination GID
-- and workflow identity so the adapter can compare before/after decisions.
-- A position is usable only when the issue has exactly one known predecessor
-- or unambiguously occupies Doing in that workflow.

local M = {}

local LABEL_GID_PATTERN = "^gid://gitlab/Label/[1-9]%d*$"
-- Lua patterns have no alternation: check both concrete prefixes.
local STATUS_GID_PATTERNS = {
	"^gid://gitlab/WorkItems::Statuses::SystemDefined::Status/[1-9]%d*$",
	"^gid://gitlab/WorkItems::Statuses::Custom::Status/[1-9]%d*$",
}

local function skip(reason: string): { [string]: any }
	return { action = "skip", reason = reason }
end

local function is_table(v: any): boolean
	return type(v) == "table"
end

local function is_verified_label_gid(v: any): boolean
	return type(v) == "string" and string.match(v, LABEL_GID_PATTERN) ~= nil
end

local function is_verified_status_gid(v: any): boolean
	if type(v) ~= "string" then
		return false
	end
	for _, pat in STATUS_GID_PATTERNS do
		if string.match(v, pat) ~= nil then
			return true
		end
	end
	return false
end

local function dest_id_of(list: any): string?
	if not is_table(list) then
		return nil
	end
	if list.kind == "label" then
		return is_verified_label_gid(list.label_id) and list.label_id or nil
	end
	if list.kind == "status" then
		return is_verified_status_gid(list.status_gid) and list.status_gid or nil
	end
	return nil
end

local function workflow_views(input: any): { any }
	local boards: { any } = {}
	local function collect(source: any, scope: string)
		if is_table(source) then
			for _, board in source do
				if is_table(board) and board.scope == scope
					and (board.applicable ~= false or board.retained_for_conflicts == true)
					and type(board.workflow_id) == "string" and board.workflow_id ~= "" and is_table(board.lists) then
					table.insert(boards, board)
				end
			end
		end
	end
	collect(input.project_boards, "project")
	if input.pin_active ~= true then
		collect(input.group_boards, "group")
	end
	return boards
end

local function has_destination(board: any, gid: string): boolean
	for _, list in board.lists do
		if is_table(list) and list.role == "doing" and dest_id_of(list) == gid then
			return true
		end
	end
	return false
end

local function is_later_role(role: any): boolean
	return role == "done" or role == "review" or role == "manual_later"
end

local function unverified_reason(list: any, fresh: any, fallback: string): string
	return if is_table(list) and list.kind == "status" and list.status_id ~= nil and fresh.status_read ~= true
		then "status-read-required" else fallback
end

local function membership(list: any, fresh: any): (string?, boolean, string?)
	local id = dest_id_of(list)
	if id ~= nil then
		return id, (if list.kind == "label" then fresh.labels[id] == true else fresh.status_gid == id), nil
	elseif is_table(list) and list.kind == "scoped" and list.occupied == false then
		return nil, false, nil
	end
	return nil, false, unverified_reason(list, fresh, "current-unknown")
end

local function overlaps(board: any, workflow_ids: { [string]: boolean }): boolean
	for _, list in board.lists do
		local id = dest_id_of(list)
		if id ~= nil and workflow_ids[id] == true then
			return true
		end
	end
	return false
end

function M.decide(input: any): { [string]: any }
	if not is_table(input) or not is_table(input.fresh) or not is_table(input.fresh.labels) then
		return skip("invalid-input")
	end
	local fresh = input.fresh
	if fresh.state == "closed" then
		return skip("issue-closed")
	elseif fresh.state ~= "opened" then
		return skip("invalid-input")
	end

	local boards = workflow_views(input)
	local destination: string? = nil
	local workflow: string? = nil
	local scope: string? = nil
	local kind: string? = nil
	for _, board in boards do
		if board.applicable ~= true then
			continue
		end
		for _, list in board.lists do
			if is_table(list) and list.role == "doing" then
				local id = dest_id_of(list)
				if id == nil then
					return skip(unverified_reason(list, fresh, "unverified-destination"))
				end
				if destination ~= nil and (destination ~= id or workflow ~= board.workflow_id or scope ~= board.scope) then
					return skip("ambiguous-destination")
				end
				destination, workflow, scope, kind = id, board.workflow_id, board.scope, list.kind
			end
		end
	end
	if destination == nil then
		return skip("no-destination")
	end
	if kind == "status" and fresh.status_gid ~= nil and not is_verified_status_gid(fresh.status_gid) then
		return skip("unverified-destination")
	end

	local at_destination = if kind == "label" then fresh.labels[destination] == true else fresh.status_gid == destination
	local predecessor: string? = nil
	local competing = false
	local status_in_workflow = false
	local status_matched = false
	local workflow_ids: { [string]: boolean }? = if #boards > 1 then { [destination] = true } else nil
	local function is_destination_board(board: any): boolean
		return board.applicable == true and board.scope == scope and board.workflow_id == workflow
			and has_destination(board, destination)
	end
	for _, board in boards do
		if not is_destination_board(board) then
			continue
		end
		for _, list in board.lists do
			local id, present, err = membership(list, fresh)
			if err ~= nil then
				return skip(err)
			end
			if id == nil then
				continue
			end
			if list.kind == "status" then
				status_in_workflow = true
				status_matched = status_matched or present
			end
			if workflow_ids ~= nil and list.kind == kind and (list.role == "backlog" or list.role == "ready") then
				workflow_ids[id] = true
			end
			if not present then
				continue
			end
			if is_later_role(list.role) then
				return skip("current-done-or-later")
			elseif list.role == "backlog" or list.role == "ready" then
				if list.kind ~= kind or (predecessor ~= nil and predecessor ~= id) then
					competing = true
				else
					predecessor = id
				end
			elseif list.role ~= "doing" then
				return skip("current-unknown")
			end
		end
	end

	if at_destination then
		if predecessor ~= nil or competing then
			return skip("predecessor-conflict")
		elseif status_in_workflow and not status_matched then
			return skip("current-unknown")
		end
	elseif predecessor == nil then
		return skip("predecessor-unknown")
	elseif competing then
		return skip("predecessor-conflict")
	elseif status_in_workflow and not status_matched then
		return skip("current-unknown")
	end

	-- Overlapping views can veto by membership even when scope is unknown
	-- or this update removed their sole missing scope label. Only a
	-- positively applicable target board can supply the transition itself.
	local affected_views: { [string]: boolean }? = nil
	if workflow_ids ~= nil then
		local prior = input.previous_transition
		if at_destination and is_table(prior) and prior.destination == destination and prior.workflow_id == workflow
			and (if kind == "label" then is_verified_label_gid(prior.predecessor) else is_verified_status_gid(prior.predecessor)) then
			workflow_ids[prior.predecessor] = true
		end
		for _, board in boards do
			if is_destination_board(board) or not overlaps(board, workflow_ids) then
				continue
			end
			if kind == "label" and predecessor ~= nil and board.applicable == true
				and is_table(board.required_labels) and board.required_labels[predecessor] == true then
				if affected_views == nil then
					affected_views = {}
				end
				affected_views[board.workflow_id] = true
			end
			for _, list in board.lists do
				local id, present, err = membership(list, fresh)
				if err ~= nil then
					return skip(err)
				elseif present then
					if is_later_role(list.role) then
						return skip("current-done-or-later")
					elseif list.role == "backlog" or list.role == "ready" then
						if id ~= predecessor then
							return skip("predecessor-conflict")
						end
					elseif list.role ~= "doing" or id ~= destination then
						return skip("current-unknown")
					end
				end
			end
		end
	end

	if at_destination then
		return { action = "skip", reason = "already-destination", destination = destination, workflow_id = workflow }
	end
	if kind == "label" then
		for _, board in boards do
			if is_destination_board(board) and is_table(board.required_labels) and board.required_labels[predecessor] == true then
				return skip("board-filter-conflict")
			end
		end
	end

	return {
		action = "write",
		reason = "ok",
		destination = destination,
		workflow_id = workflow,
		predecessor = predecessor,
		affected_views = affected_views,
		write = if kind == "status" then { status = destination }
			else { addLabelIds = { destination }, removeLabelIds = { predecessor } },
	}
end

return M
