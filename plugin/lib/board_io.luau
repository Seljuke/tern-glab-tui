--!strict
-- Host-side board reads and one verified, ID-only write per launch/IID.
-- REST supplies board roles and label identities. Only GraphQL supplies
-- status GIDs; a numeric REST status ID is a binding key, not a GID.
local auth = require("./auth")
local url = require("./url")
local gitlab = require("./gitlab")
local graphql = require("./graphql")
local swarm_board = require("./swarm_board")

local M = {}

local MAX_PAGES = 5

-- Reset only at a launch boundary. A different launch ID never inherits
-- an attempt even if it shares a project, selection, or mailbox contents.
local attempted: { [string]: boolean } = {}

function M.reset_attempts()
	attempted = {}
end

local function is_int(v: any): boolean
	return type(v) == "number" and v >= 1 and v < math.huge and v == math.floor(v)
end

local function same_path(a: any, b: string): boolean
	return type(a) == "string" and string.lower(a) == string.lower(b)
end

local function has_value(value: any): boolean
	return value ~= nil and value ~= tern.json.null
end

local function contains_iid(list: any, iid: number): boolean
	if type(list) ~= "table" then
		return false
	end
	for _, v in list do
		if tonumber(v) == iid then
			return true
		end
	end
	return false
end

local function pin_active(): boolean
	return auth.pin_project() ~= nil or auth.pin_project_id() ~= nil
end

-- Liveness is a fresh question each time: the launch may be
-- closed/unloaded while an async read is in flight, so callers
-- re-ask immediately before handing off to the mutation.
local function is_launch_live(launch_ctx: any): boolean
	if type(launch_ctx.is_live) ~= "function" then
		return true
	end
	local ok_live, live = pcall(launch_ctx.is_live)
	return ok_live and live == true
end

-- Exact (case-insensitive) aliases only. Other managed columns still
-- describe workflow membership, but never authorize a transition.
local ROLES: { [string]: string } = {
	backlog = "backlog",
	ready = "ready", todo = "ready", ["to do"] = "ready", queued = "ready",
	doing = "doing", ["in progress"] = "doing", ["in-progress"] = "doing", fazendo = "doing",
	done = "done",
	review = "review", ["in review"] = "review", ["in-review"] = "review",
	["manual later"] = "manual_later", ["manual-later"] = "manual_later", later = "manual_later",
}

local function role(name: any): string
	return if type(name) == "string" then ROLES[string.lower(name)] or "unknown" else "unknown"
end

local function is_array(value: any): boolean
	if type(value) ~= "table" then
		return false
	end
	local size = #value
	local count = 0
	for k in value do
		if not is_int(k) or k > size then
			return false
		end
		count += 1
	end
	return count == size
end

local function bound_label_gid(label: any, gid_by_name: { [string]: string }): string?
	if type(label) ~= "table" or type(label.name) ~= "string" then
		return nil
	end
	local gid = gid_by_name[label.name]
	if has_value(label.id) and (not is_int(label.id) or gid ~= "gid://gitlab/Label/" .. tostring(label.id)) then
		return nil
	end
	return gid
end

local SCOPED_LIST_FIELDS = { "assignee", "milestone", "iteration" }
local UNKNOWN_LIST = table.freeze({ kind = "unknown", role = "unknown" })

local function normalize_list(raw: any, board_id: number, gid_by_name: { [string]: string }): any?
	if type(raw) ~= "table" then
		return UNKNOWN_LIST
	end
	local kind = raw.list_type
	local in_board = is_int(raw.id) and (not has_value(raw.board_id) or raw.board_id == board_id)
	local field: string? = nil
	for _, key in SCOPED_LIST_FIELDS do
		if has_value(raw[key]) then
			if field ~= nil then
				return UNKNOWN_LIST
			end
			field = key
		end
	end
	if type(raw.label) == "table" and not has_value(raw.status) then
		return { kind = "label", role = role(raw.label.name),
			label_id = if in_board and field == nil and (not has_value(kind) or kind == "label")
				then bound_label_gid(raw.label, gid_by_name) else nil }
	elseif type(raw.status) == "table" and not has_value(raw.label) then
		return { kind = "status", role = role(raw.status.name),
			status_id = if in_board and field == nil and (not has_value(kind) or kind == "status") and is_int(raw.status.id)
				then raw.status.id else nil }
	elseif in_board and not has_value(raw.label) and not has_value(raw.status) then
		if field ~= nil and (not has_value(kind) or kind == field) and type(raw[field]) == "table" and is_int(raw[field].id) then
			return { kind = "scoped", field = field, member_id = raw[field].id }
		elseif field == nil and (kind == "backlog" or kind == "closed") then
			-- Built-in lists do not attest membership for this issue.
			return nil
		end
	end
	return UNKNOWN_LIST
end

local function fetch_paged(host: string, path: string, cb: (any?, string?) -> ())
	local group_read = string.sub(path, 1, 8) == "/groups/"
	local items: { any } = {}
	local function fetch_page(page: number)
		if group_read and pin_active() then
			cb(nil, "pin-blocked")
			return
		end
		gitlab.request(host, "GET", path, { query = { per_page = 100, page = page } }, function(data, meta, err)
			if err ~= nil then
				cb(nil, "read-failed")
				return
			elseif not is_array(data) then
				cb(nil, "read-incomplete")
				return
			end
			for _, item in data do
				table.insert(items, item)
			end
			local raw_next = if meta ~= nil then meta.headers["x-next-page"] else nil
			if raw_next == nil or raw_next == "" then
				cb(items, nil)
				return
			end
			local next_page = tonumber(raw_next)
			if next_page == nil or not is_int(next_page) or next_page <= page or next_page > MAX_PAGES then
				cb(nil, "read-incomplete")
				return
			end
			fetch_page(next_page)
		end)
	end
	fetch_page(1)
end

local function label_gids(labels: { any }): ({ [string]: string }?, string?)
	local gid_by_name: { [string]: string } = {}
	local name_by_id: { [number]: string } = {}
	for _, label in labels do
		if type(label) ~= "table" or not is_int(label.id) or type(label.name) ~= "string" or label.name == "" then
			return nil, "read-incomplete"
		end
		local gid = "gid://gitlab/Label/" .. tostring(label.id)
		if (gid_by_name[label.name] ~= nil and gid_by_name[label.name] ~= gid)
			or (name_by_id[label.id] ~= nil and name_by_id[label.id] ~= label.name) then
			return nil, "ambiguous-label"
		end
		gid_by_name[label.name] = gid
		name_by_id[label.id] = label.name
	end
	return gid_by_name, nil
end

local function owner_matches(raw: any, scope: string, owner_id: number, owner_path: string): boolean
	local other = if scope == "project" then "group" else "project"
	if has_value(raw[other]) or has_value(raw[other .. "_id"])
		or (has_value(raw[scope .. "_id"]) and raw[scope .. "_id"] ~= owner_id) then
		return false
	end
	local owner = raw[scope]
	-- The scoped REST endpoint establishes the owner unless the returned
	-- record claims a contradictory or unidentifiable owner.
	return not has_value(owner) or (type(owner) == "table"
		and (has_value(owner.id) or has_value(owner.full_path) or has_value(owner.path_with_namespace))
		and (not has_value(owner.id) or owner.id == owner_id)
		and (not has_value(owner.full_path) or same_path(owner.full_path, owner_path))
		and (not has_value(owner.path_with_namespace) or same_path(owner.path_with_namespace, owner_path)))
end

local function read_boards(
	host: string,
	path: string,
	scope: string,
	owner_id: number,
	owner_path: string,
	gid_by_name: { [string]: string },
	cb: (any?, string?, string?) -> ()
)
	fetch_paged(host, path, function(rows, err)
		if rows == nil then
			cb(nil, err, nil)
			return
		end

		local boards: { any } = {}
		local skipped: string? = nil
		local function append_board(raw: any, raw_lists: { any })
			local lists: { any } = {}
			local has_doing, has_status = false, false
			for _, raw_list in raw_lists do
				local list = normalize_list(raw_list, raw.id, gid_by_name)
				if list ~= nil then
					table.insert(lists, list)
					has_doing = has_doing or list.role == "doing"
					has_status = has_status or list.status_id ~= nil
				end
			end
			if #lists > 0 then
				table.insert(boards, {
					raw = raw, scope = scope, workflow_id = scope .. ":" .. tostring(raw.id),
					has_doing = has_doing, has_status = has_status, lists = lists,
				})
			end
		end

		local function read_lists(first: number)
			for i = first, #rows do
				local raw = rows[i]
				if type(raw) ~= "table" or not is_int(raw.id) then
					cb(nil, "read-incomplete", skipped)
					return
				end
				if not owner_matches(raw, scope, owner_id, owner_path) then
					skipped = if scope == "group" then "group-board-unverified" else "board-scope-unverified"
				elseif is_array(raw.lists) then
					append_board(raw, raw.lists)
				else
					fetch_paged(host, path .. "/" .. tostring(raw.id) .. "/lists", function(lists, list_err)
						if lists == nil then
							cb(nil, list_err, skipped)
							return
						end
						append_board(raw, lists)
						read_lists(i + 1)
					end)
					return
				end
			end
			cb(boards, nil, skipped)
		end
		read_lists(1)
	end)
end

local IDENTITY_FILTERS = { "milestone", "iteration" }

local function assigned_to(assignees: any, id: number): boolean?
	if not is_array(assignees) then
		return nil
	end
	local matches = false
	for _, assignee in assignees do
		if type(assignee) ~= "table" or not is_int(assignee.id) then
			return nil
		end
		matches = matches or assignee.id == id
	end
	return matches
end

local function matches_identity(current: any, id: number): boolean?
	if current == tern.json.null then
		return false
	elseif type(current) == "table" and is_int(current.id) then
		return current.id == id
	end
	return nil
end

local function scoped_membership(list: any, issue: any): boolean?
	return if list.field == "assignee" then assigned_to(issue.assignees, list.member_id)
		else matches_identity(issue[list.field], list.member_id)
end

-- A configured filter with missing evidence is unknown, not disproven.
-- One proved mismatch still excludes the view. After a write, allow a
-- previously verified view to report conflicts if just the removed label
-- would restore applicability; this does not make it a target.
local function board_applies(
	board: any,
	issue: any,
	labels: { [string]: boolean },
	gids: { [string]: string },
	removed_filter: string?
): (boolean?, boolean)
	local raw = board.raw
	local unknown, lost_filter = false, false
	if has_value(raw.project_ids) then
		if not is_array(raw.project_ids) then
			unknown = true
		else
			local matches, valid = false, true
			for _, id in raw.project_ids do
				valid = valid and is_int(id)
				matches = matches or id == issue.project_id
			end
			if not valid then
				unknown = true
			elseif not matches then
				return false, false
			end
		end
	end
	if has_value(raw.labels) then
		if not is_array(raw.labels) then
			unknown = true
		else
			local required: { [string]: boolean }? = nil
			for _, label in raw.labels do
				local gid = bound_label_gid(label, gids)
				if gid == nil then
					unknown = true
					continue
				end
				if not labels[gid] then
					if gid ~= removed_filter then
						return false, false
					end
					lost_filter = true
				end
				if required == nil then
					required = {}
				end
				required[gid] = true
			end
			board.required_labels = required
		end
	end
	for _, key in IDENTITY_FILTERS do
		local filter = raw[key]
		if has_value(filter) then
			local matches = if type(filter) == "table" and is_int(filter.id) then matches_identity(issue[key], filter.id) else nil
			if matches == false then
				return false, false
			end
			unknown = unknown or matches == nil
		end
	end
	if has_value(raw.assignee) then
		local matches = if type(raw.assignee) == "table" and is_int(raw.assignee.id)
			then assigned_to(issue.assignees, raw.assignee.id) else nil
		if matches == false then
			return false, false
		end
		unknown = unknown or matches == nil
	end
	if has_value(raw.weight) then
		if raw.weight ~= 0 and not is_int(raw.weight) then
			unknown = true
		elseif issue.weight == tern.json.null then
			return false, false
		elseif issue.weight == 0 or is_int(issue.weight) then
			if issue.weight ~= raw.weight then
				return false, false
			end
		else
			unknown = true
		end
	end
	return (if unknown then nil else not lost_filter), (not unknown and lost_filter)
end

local function read_issue(host: string, path: string, project_id: number, iid: number, cb: (any?, string?) -> ())
	gitlab.request(host, "GET", path .. "/issues/" .. tostring(iid), nil, function(data, _meta, err)
		if err ~= nil or type(data) ~= "table" then
			cb(nil, "read-failed")
			return
		end
		if not is_int(data.id) or data.iid ~= iid or data.project_id ~= project_id then
			cb(nil, "identity-mismatch")
			return
		end
		if not is_array(data.labels) or (data.state ~= "opened" and data.state ~= "closed") then
			cb(nil, "read-incomplete")
			return
		end
		for _, name in data.labels do
			if type(name) ~= "string" or name == "" then
				cb(nil, "read-incomplete")
				return
			end
		end
		cb(data, nil)
	end)
end

local function bind_statuses(boards: { any }, by_id: { [number]: string })
	for _, board in boards do
		if board.has_status and (board.applicable ~= false or board.retained_for_conflicts) then
			for _, list in board.lists do
				if list.status_id ~= nil then
					list.status_gid = by_id[list.status_id]
				end
			end
		end
	end
end

local function label_membership(labels: { string }, gid_by_name: { [string]: string }): { [string]: boolean }
	local present: { [string]: boolean } = {}
	for _, name in labels do
		local gid = gid_by_name[name]
		if gid ~= nil then
			present[gid] = true
		end
	end
	return present
end

local function same_target(a: any, b: any): boolean
	return a.destination == b.destination and a.workflow_id == b.workflow_id
end

local function status_read_reason(err: string?): string
	if err == "graphql: identity-mismatch" then
		return "identity-mismatch"
	elseif err == "graphql: read-incomplete" then
		return "read-incomplete"
	elseif err == "graphql: ambiguous-status" then
		return "ambiguous-status"
	end
	return "status-read-unavailable"
end

local function matches_issue_gid(gid: string, issue_id: number): boolean
	-- WorkItem and REST Issue share the same row ID. Compare the GID read
	-- by GraphQL; never supply a GID to the mutation from a REST record.
	return tonumber(string.match(gid, "^gid://gitlab/WorkItem/(%d+)$")) == issue_id
end

function M.apply_board_transition(
	host: string,
	project_ref: string | number,
	iid: number,
	mailbox: any,
	launch_ctx: any,
	cb: (any) -> ()
)
	local done = false
	local group_skip_reason: string? = nil
	local function finish(reason: string, written: boolean?)
		if not done then
			done = true
			cb({ ok = reason == "ok", written = written == true, reason = reason, group_skip_reason = group_skip_reason })
		end
	end

	if type(host) ~= "string" or host == "" or type(launch_ctx) ~= "table" or launch_ctx.host ~= host
		or type(launch_ctx.launch_id) ~= "string" or launch_ctx.launch_id == "" or not is_int(iid) then
		finish("invalid-input")
		return
	end
	if not contains_iid(launch_ctx.iids, iid) then
		finish("not-in-subset")
		return
	end
	if type(mailbox) ~= "table" or #mailbox == 0 then
		finish("mailbox-empty")
		return
	end
	if not contains_iid(mailbox, iid) then
		finish("not-in-mailbox")
		return
	end
	if not is_launch_live(launch_ctx) then
		finish("launch-not-live")
		return
	end
	if type(launch_ctx.project_id) == "number" and type(project_ref) == "number" and project_ref ~= launch_ctx.project_id then
		finish("project-mismatch")
		return
	end
	if type(launch_ctx.project) == "string" and type(project_ref) == "string"
		and string.lower(project_ref) ~= string.lower(launch_ctx.project) then
		finish("project-mismatch")
		return
	end
	if auth.get_profile(host) == nil then
		finish("untrusted-host")
		return
	end

	local pin_path, pin_id = auth.pin_project(), auth.pin_project_id()
	local pinned = pin_path ~= nil or pin_id ~= nil
	local expected_path = if type(project_ref) == "string" then project_ref else launch_ctx.project
	local expected_id = if type(project_ref) == "number" then project_ref else launch_ctx.project_id
	if not auth.is_project_allowed(expected_path, expected_id) then
		finish("pin-blocked")
		return
	end

	local key = launch_ctx.launch_id .. "|" .. tostring(iid)
	if attempted[key] then
		finish("already-attempted")
		return
	end

	-- Resolve the configured pin itself, never a caller-claimed path under
	-- a numeric pin. A dual pin must agree with both parts of the REST pair.
	gitlab.get_project(host, pin_path or pin_id or project_ref, function(project, err)
		if err ~= nil or type(project) ~= "table" or type(project.path_with_namespace) ~= "string"
			or project.path_with_namespace == "" or not is_int(project.id) then
			finish("project-read-failed")
			return
		end
		local full_path, project_id = project.path_with_namespace, project.id
		if (type(expected_id) == "number" and expected_id ~= project_id)
			or (type(expected_path) == "string" and not same_path(full_path, expected_path)) then
			finish("project-mismatch")
			return
		end
		if not auth.is_project_allowed(full_path, project_id) then
			finish("pin-blocked")
			return
		end

		local path = "/projects/" .. (if pin_path ~= nil then url.encode_component(pin_path) else tostring(project_id))
		local function scope_error(): string?
			if not is_launch_live(launch_ctx) then
				return "launch-not-live"
			elseif auth.get_profile(host) == nil then
				return "untrusted-host"
			elseif auth.pin_project() ~= pin_path or auth.pin_project_id() ~= pin_id
				or not auth.is_project_allowed(full_path, project_id) then
				return "pin-blocked"
			elseif not contains_iid(launch_ctx.iids, iid) then
				return "not-in-subset"
			end
			return nil
		end

		local function read_snapshot(on_result: (any?, string?) -> (), previous_transition: any?)
			local auth_error = scope_error()
			if auth_error ~= nil then
				on_result(nil, auth_error)
				return
			end
			fetch_paged(host, path .. "/labels", function(labels, label_err)
				if labels == nil then
					on_result(nil, label_err)
					return
				end
				local gids, gid_err = label_gids(labels)
				if gids == nil then
					on_result(nil, gid_err)
					return
				end
				read_boards(host, path .. "/boards", "project", project_id, full_path, gids,
					function(project_boards, board_err, project_skip)
						if project_boards == nil then
							on_result(nil, board_err)
							return
						end

						local function read_membership(group_boards: { any })
							read_issue(host, path, project_id, iid, function(issue, issue_err)
								if issue == nil then
									on_result(nil, issue_err)
									return
								end
								local label_set = label_membership(issue.labels, gids)
								local outside = false
								local affected = if previous_transition ~= nil then previous_transition.affected_views else nil
								local function configure(boards: { any }): boolean
									for _, board in boards do
										local removed_filter = if affected ~= nil and affected[board.workflow_id]
											then previous_transition.predecessor else nil
										local applies, retained = board_applies(board, issue, label_set, gids, removed_filter)
										if applies == nil and board.has_doing then
											return false
										end
										board.applicable = applies
										board.retained_for_conflicts = retained
										outside = outside or (board.has_doing and applies == false)
										if applies ~= false or retained then
											for _, list in board.lists do
												if list.kind == "scoped" then
													list.occupied = scoped_membership(list, issue)
												end
											end
										end
									end
									return true
								end
								if issue.state == "opened" and (not configure(project_boards) or not configure(group_boards)) then
									on_result(nil, "board-scope-unverified")
									return
								end
								local input = {
									pin_active = pinned, project_boards = project_boards, group_boards = group_boards,
									fresh = { state = issue.state, labels = label_set, status_gid = nil, status_read = false },
									previous_transition = previous_transition,
								}
								local function complete(decision: any)
									if decision.reason == "no-destination" then
										decision.reason = project_skip or group_skip_reason
											or (if outside then "board-out-of-scope" else decision.reason)
									end
									on_result({ issue_id = issue.id, decision = decision, labels = label_set }, nil)
								end
								local decision = swarm_board.decide(input)
								if decision.reason ~= "status-read-required" then
									complete(decision)
									return
								end
								local status_auth_error = scope_error()
								if status_auth_error ~= nil then
									on_result(nil, status_auth_error)
									return
								end
								graphql.graphql_query(host, "workItemStatus", {
									fullPath = full_path, iid = iid, project_id = project_id, catalog = true,
								}, function(status, status_err)
									if status == nil then
										on_result(nil, status_read_reason(status_err))
									elseif not matches_issue_gid(status.work_item_gid, issue.id) then
										on_result(nil, "identity-mismatch")
									else
										bind_statuses(project_boards, status.by_id)
										bind_statuses(group_boards, status.by_id)
										input.fresh.status_gid = status.current
										input.fresh.status_read = true
										if status.closed then
											input.fresh.state = "closed"
										end
										complete(swarm_board.decide(input))
									end
								end)
							end)
						end

						local ns = project.namespace
						if pinned or (type(ns) == "table" and ns.kind == "user") then
							read_membership({})
						elseif type(ns) ~= "table" or ns.kind ~= "group" or not is_int(ns.id)
							or type(ns.full_path) ~= "string" or ns.full_path ~= string.match(full_path, "^(.+)/[^/]+$") then
							group_skip_reason = "group-board-unverified"
							read_membership({})
						else
							read_boards(host, "/groups/" .. url.encode_component(ns.full_path) .. "/boards", "group",
								ns.id, ns.full_path, gids, function(group_boards, group_err, skipped)
									group_skip_reason = skipped or group_skip_reason
									if group_boards ~= nil then
										read_membership(group_boards)
									else
										on_result(nil, group_err)
									end
								end)
						end
					end)
			end)
		end

		local function before_attempt(): string?
			return scope_error() or (if attempted[key] then "already-attempted" else nil)
		end

		read_snapshot(function(initial, initial_err)
			if initial == nil then
				finish(initial_err or "read-failed")
				return
			end
			local decision = initial.decision
			if decision.action ~= "write" then
				finish(decision.reason)
				return
			end
			local auth_error = before_attempt()
			if auth_error ~= nil then
				finish(auth_error)
				return
			end

			local write = decision.write
			local widget = if write.status ~= nil then { kind = "status", status = write.status }
				else { kind = "labels", addLabelIds = write.addLabelIds, removeLabelIds = write.removeLabelIds }
			local guard_reason: string? = nil
			local verified_before_post: any? = nil

			-- The adapter calls this after resolving the WorkItem identity,
			-- immediately before the one permitted mutation.
			local function recheck_before_write(derived_gid: string, proceed: (boolean) -> ())
				local function block(reason: string)
					guard_reason = reason
					proceed(false)
				end
				local early_error = before_attempt()
				if early_error ~= nil then
					block(early_error)
				elseif not matches_issue_gid(derived_gid, initial.issue_id) then
					block("identity-mismatch")
				else
					read_snapshot(function(latest, latest_err)
						if latest == nil then
							block(latest_err or "read-failed")
						elseif latest.issue_id ~= initial.issue_id then
							block("identity-mismatch")
						else
							local fresh = latest.decision
							local same = same_target(decision, fresh)
							if fresh.action ~= "write" or not same or fresh.predecessor ~= decision.predecessor then
								block(if same and fresh.reason == "already-destination" then fresh.reason else "diverged")
								return
							end
							local final_error = before_attempt()
							if final_error ~= nil then
								block(final_error)
								return
							end
							verified_before_post = fresh
							attempted[key] = true
							proceed(true)
						end
					end)
				end
			end

			graphql.graphql_query(host, "workItemUpdate", {
				fullPath = full_path, iid = iid, project_id = project_id, widget = widget,
			}, function(_data, write_err)
				if write_err ~= nil then
					finish(guard_reason or (if write_err == "workItemUpdate: identity-mismatch" then "identity-mismatch" else "write-failed"))
					return
				end
				-- The server exposes no compare-and-swap or rollback here.
				-- Verify the same workflow afresh, never retry a mutation.
				read_snapshot(function(latest, latest_err)
					if latest == nil then
						finish(latest_err or "read-failed", true)
					elseif latest.issue_id ~= initial.issue_id or latest.decision.reason ~= "already-destination"
						or not same_target(decision, latest.decision) then
						finish("diverged", true)
					else
						if write.removeLabelIds ~= nil then
							for _, gid in write.removeLabelIds do
								if latest.labels[gid] then
									finish("diverged", true)
									return
								end
							end
						end
						finish("ok", true)
					end
				end, verified_before_post)
			end, recheck_before_write)
		end)
	end)
end

return M
