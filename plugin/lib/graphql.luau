--!strict
-- Fixed, typed GraphQL adapter over tern.fetch.
--
-- Only relatedBranches, workItemStatus, and workItemUpdate are accepted.
-- There is no generic query entry point. Trust/pin are checked BEFORE any
-- network access, using the same validated project path/ID pair as the REST
-- client. Writes are never retried, are preceded by a fresh identity read
-- that derives the WorkItem GID, and send a whitelisted input built only
-- from a sealed caller context (never a caller-supplied GID or raw fields).
-- Pagination is finite and each request has a timeout. Returned
-- fullPath/iid (and WorkItem GID) are validated against the request before
-- any success callback fires. Data/shape errors surface as fixed reason
-- tokens only — never raw upstream error text.

local auth = require("./auth")
local gitlab = require("./gitlab")

local M = {}

local MAX_GRAPHQL_PAGES = 5
local GRAPHQL_TIMEOUT_MS = 30000

local RELATED_BRANCHES_QUERY = [[
query relatedBranches($fullPath: ID!, $iid: String!, $first: Int!, $after: String) {
  namespace(fullPath: $fullPath) {
    workItem(iid: $iid) {
      id
      iid
      project {
        id
        fullPath
      }
      features {
        development {
          relatedBranches(first: $first, after: $after) {
            nodes {
              name
              comparePath
            }
            pageInfo {
              hasNextPage
              endCursor
            }
          }
        }
      }
    }
  }
}]]

-- Legacy capability fallback ONLY (pre-19.7 servers without
-- features.development.relatedBranches). Never used for auth or
-- malformed-response failures.
local RELATED_BRANCHES_LEGACY_QUERY = [[
query relatedBranchesLegacy($fullPath: ID!, $iid: String!, $first: Int!, $after: String) {
  namespace(fullPath: $fullPath) {
    workItem(iid: $iid) {
      id
      iid
      project {
        id
        fullPath
      }
      widgets {
        __typename
        ... on WorkItemWidgetDevelopment {
          relatedBranches(first: $first, after: $after) {
            nodes {
              name
              comparePath
            }
            pageInfo {
              hasNextPage
              endCursor
            }
          }
        }
      }
    }
  }
}]]

local WORK_ITEM_IDENTITY_QUERY = [[
query workItemIdentity($fullPath: ID!, $iid: String!) {
  namespace(fullPath: $fullPath) {
    workItem(iid: $iid) {
      id
      iid
      project {
        id
        fullPath
      }
    }
  }
}]]

local STATUS_QUERY_HEAD = [[
  namespace(fullPath: $fullPath) {
    workItem(iid: $iid) {
      id
      iid
      state
      project { id fullPath }
]]
local STATUS_QUERY_TAIL = [[
    }
    statuses(first: $first, after: $after) @include(if: $catalog) {
      nodes { id }
      pageInfo { hasNextPage endCursor }
    }
  }
}]]
local WORK_ITEM_STATUS_QUERY = [[
query workItemStatus($fullPath: ID!, $iid: String!, $catalog: Boolean!, $first: Int!, $after: String) {
]] .. STATUS_QUERY_HEAD .. [[
      features { status { status { id } } }
]] .. STATUS_QUERY_TAIL
local WORK_ITEM_STATUS_LEGACY_QUERY = [[
query workItemStatusLegacy($fullPath: ID!, $iid: String!, $catalog: Boolean!, $first: Int!, $after: String) {
]] .. STATUS_QUERY_HEAD .. [[
      widgets(onlyTypes: [STATUS]) {
        ... on WorkItemWidgetStatus { status { id } }
      }
]] .. STATUS_QUERY_TAIL

local WORK_ITEM_UPDATE_MUTATION = [[
mutation workItemUpdate($input: WorkItemUpdateInput!) {
  workItemUpdate(input: $input) {
    errors
    workItem {
      id
      iid
      project {
        fullPath
      }
    }
  }
}]]

local function called_once(cb: gitlab.ReadCallback): gitlab.ReadCallback
	local called = false
	return function(data: any?, err: string?, failure: gitlab.AuthorizationFailure?)
		if called then
			return
		end
		called = true
		cb(data, err, failure)
	end
end

local function path_matches(a: string, b: string): boolean
	return string.lower(a) == string.lower(b)
end

local function positive_id(raw: any): number?
	local id = if type(raw) == "number" then raw
		elseif type(raw) == "string" and string.match(raw, "^%d+$") then tonumber(raw) else nil
	return if id ~= nil and id > 0 and id <= 9007199254740991 and id % 1 == 0 then id else nil
end

local function decode_json(body: string?): (any?, string?)
	if type(body) ~= "string" or body == "" then
		return nil, "graphql: bad-response"
	end
	local ok, parsed = pcall(tern.json.decode, body)
	if not ok or type(parsed) ~= "table" then
		return nil, "graphql: bad-response"
	end
	return parsed, nil
end

local function has_graphql_errors(payload: any): boolean
	if type(payload) ~= "table" then
		return false
	end
	local errs = payload.errors
	return errs ~= nil and (not gitlab.is_record_array(errs, 64) or #errs > 0)
end

-- Legacy fallback is eligible ONLY on a top-level schema-capability error:
-- extensions.code == "undefinedField" (or "fieldNotFound") naming
-- `features`/`development` on the workItem query. Auth, permission,
-- malformed, transport, and unknown errors never trigger it.
local function is_capability_error(payload: any, status_query: boolean): boolean
	if type(payload) ~= "table" or not gitlab.is_record_array(payload.errors, 64) or #payload.errors == 0 then
		return false
	end
	for _, e in payload.errors do
		local ext = e.extensions
		if type(ext) ~= "table" or (ext.code ~= "undefinedField" and ext.code ~= "fieldNotFound")
			or (ext.fieldName ~= "features" and ext.fieldName ~= (if status_query then "status" else "development")) then
			return false
		end
	end
	return true
end

-- Single authenticated POST /api/graphql. No 401 replay, no retry of any kind.
-- All upstream failures surface as fixed reason tokens. A top-level schema
-- capability error is surfaced as the sentinel "graphql:capability" so the
-- caller may retry once with the legacy document.
type PostGate = (proceed: (boolean) -> ()) -> ()
type UpdateGate = (work_item_gid: string, proceed: (boolean) -> ()) -> ()

local function post_graphql(
	host: string,
	project: gitlab.ProjectIdentity,
	query_text: string,
	variables: { [string]: any },
	cb: gitlab.ReadCallback,
	before_post: PostGate?,
	keep_going: (() -> boolean)?
)
	local done = called_once(cb)
	local function stopped(): boolean
		if keep_going ~= nil and not keep_going() then
			done(nil, "cancelled-or-deadline")
			return true
		end
		return false
	end
	if stopped() then
		return
	end
	local profile, profile_err = gitlab.profile_for_project(host, project)
	if profile == nil then
		done(nil, profile_err, "authorization-failed")
		return
	end
	local function authorized(): boolean
		local current, err = gitlab.profile_for_project(host, project)
		if current == nil then
			done(nil, err, "authorization-failed")
			return false
		end
		return true
	end
	auth.resolve_token(profile.host, false, function(tok_info, terr)
		if tok_info == nil then
			done(nil, terr or "graphql: auth", "authorization-failed")
			return
		end
		if stopped() then
			return
		end
		local payload = { query = query_text, variables = variables }
		local ok_enc, encoded = pcall(tern.json.encode, payload)
		if not ok_enc then
			done(nil, "graphql: bad-response")
			return
		end
		local fetch_opts: { [string]: any } = {
			method = "POST",
			headers = {
				Authorization = "Bearer " .. tok_info.token,
				Accept = "application/json",
				["Content-Type"] = "application/json",
			},
			body = encoded,
			timeout_ms = GRAPHQL_TIMEOUT_MS,
		}
		local function send(allowed: boolean)
			if stopped() or not authorized() then
				return
			end
			if not allowed then
				done(nil, "workItemUpdate: guard-rejected")
				return
			end
			local ok_fetch = pcall(tern.fetch, profile.api_origin .. "/api/graphql", fetch_opts, function(r)
				if not authorized() then
					return
				end
				if r.status == 401 then
					done(nil, "graphql: auth", "authorization-failed")
					return
				end
				if stopped() then
					return
				end
				if r.error ~= nil or r.status == 0 then
					done(nil, if r.timed_out then "graphql: timeout" else "graphql: network")
					return
				end
				if r.status < 200 or r.status >= 300 then
					done(nil, "graphql: http-error")
					return
				end
				local parsed, derr = decode_json(r.body)
				if derr ~= nil then
					done(nil, derr)
					return
				end
				if has_graphql_errors(parsed) then
					if is_capability_error(parsed, query_text == WORK_ITEM_STATUS_QUERY) then
						done(nil, "graphql:capability")
					else
						done(nil, "graphql: upstream-error")
					end
					return
				end
				done(parsed.data, nil)
			end)
			if not ok_fetch then
				done(nil, "graphql: network")
			end
		end
		if before_post ~= nil then
			before_post(send)
		else
			send(true)
		end
	end)
end

local function require_string(v: any): string?
	if type(v) ~= "string" or v == "" then
		return nil
	end
	return v
end

-- Validate the returned work item's identity against the bound project.
local function check_work_item_identity(
	data: any,
	full_path: string,
	iid: number,
	expected_project_id: number
): (any?, string?)
	if type(data) ~= "table" or type(data.namespace) ~= "table" then
		return nil, "graphql: identity-mismatch"
	end
	local wi = data.namespace.workItem
	if type(wi) ~= "table" then
		return nil, "graphql: identity-mismatch"
	end
	if positive_id(wi.iid) ~= iid then
		return nil, "graphql: identity-mismatch"
	end
	if type(wi.id) ~= "string" or positive_id(string.match(wi.id, "^gid://gitlab/WorkItem/(%d+)$")) == nil then
		return nil, "graphql: identity-mismatch"
	end
	if type(wi.project) ~= "table" then
		return nil, "graphql: identity-mismatch"
	end
	local proj_fp = wi.project.fullPath
	if type(proj_fp) ~= "string" or not path_matches(proj_fp, full_path) then
		return nil, "graphql: identity-mismatch"
	end
	local project_gid = wi.project.id
	local id = if type(project_gid) == "string" then positive_id(string.match(project_gid, "^gid://gitlab/Project/(%d+)$")) else nil
	if id ~= expected_project_id then
		return nil, "graphql: identity-mismatch"
	end
	return wi, nil
end

local function status_number(gid: any): number?
	if type(gid) ~= "string" then
		return nil
	end
	return tonumber(string.match(gid, "^gid://gitlab/WorkItems::Statuses::SystemDefined::Status/(%d+)$")
		or string.match(gid, "^gid://gitlab/WorkItems::Statuses::Custom::Status/(%d+)$"))
end

local function status_widget(wi: any, legacy: boolean): any
	if legacy then
		-- The read filters to STATUS widgets; there must be just one.
		if gitlab.is_record_array(wi.widgets, 1) and #wi.widgets == 1 then
			return wi.widgets[1]
		end
	elseif type(wi.features) == "table" then
		return wi.features.status
	end
	return nil
end

local function run_work_item_status(
	host: string,
	project: gitlab.ProjectIdentity,
	iid: number,
	catalog: boolean,
	cb: gitlab.ReadCallback,
	keep_going: (() -> boolean)?
)
	local legacy = false
	local by_id: { [number]: string }? = if catalog then {} else nil
	local seen_cursors: { [string]: boolean }? = nil
	local current: any = nil
	local function page(after: string?, count: number)
		post_graphql(host, project, if legacy then WORK_ITEM_STATUS_LEGACY_QUERY else WORK_ITEM_STATUS_QUERY, {
			fullPath = project.full_path,
			iid = tostring(iid),
			catalog = catalog,
			first = 100,
			after = after,
		}, function(data, err, failure)
			if err == "graphql:capability" and count == 1 and not legacy then
				legacy = true
				page(nil, 1)
				return
			elseif err ~= nil or failure ~= nil then
				cb(nil, err, failure)
				return
			end

			local wi, identity_err = check_work_item_identity(data, project.full_path, iid, project.id)
			if wi == nil then
				cb(nil, identity_err)
				return
			end
			local widget = status_widget(wi, legacy)
			local status = if type(widget) == "table" then widget.status else nil
			local gid = if type(status) == "table" then status.id else nil
			local status_id = status_number(gid)
			local state = if type(wi.state) == "string" then string.lower(wi.state) else nil
			if status_id == nil or (state ~= "open" and state ~= "opened" and state ~= "closed") then
				cb(nil, "graphql: status-read-unavailable")
				return
			end
			if current == nil then
				current = { current = gid, work_item_gid = wi.id, closed = state == "closed", by_id = by_id }
				if by_id ~= nil then
					by_id[status_id] = gid
				end
			elseif gid ~= current.current or wi.id ~= current.work_item_gid or (state == "closed") ~= current.closed then
				cb(nil, "graphql: read-incomplete")
				return
			end
			if by_id == nil then
				cb(current, nil)
				return
			end

			local conn = data.namespace.statuses
			if type(conn) ~= "table" then
				cb(nil, "graphql: status-read-unavailable")
				return
			end
			if not gitlab.is_record_array(conn.nodes, 100) or (count > 1 and #conn.nodes == 0)
				or type(conn.pageInfo) ~= "table" or type(conn.pageInfo.hasNextPage) ~= "boolean" then
				cb(nil, "graphql: read-incomplete")
				return
			end
			-- Distinct status kinds can reuse a numeric suffix.
			for _, node in conn.nodes do
				local status_gid = if type(node) == "table" then node.id else nil
				local id = status_number(status_gid)
				if id == nil then
					cb(nil, "graphql: status-read-unavailable")
					return
				end
				if by_id[id] ~= nil and by_id[id] ~= status_gid then
					cb(nil, "graphql: ambiguous-status")
					return
				end
				by_id[id] = status_gid
			end
			local next_cursor = conn.pageInfo.endCursor
			if next_cursor ~= nil and (type(next_cursor) ~= "string" or next_cursor == "" or #next_cursor > 2048
				or (seen_cursors ~= nil and seen_cursors[next_cursor])) then
				cb(nil, "graphql: read-incomplete")
				return
			end
			if not conn.pageInfo.hasNextPage then
				cb(current, nil)
				return
			end
			if next_cursor == nil or #conn.nodes == 0 or count >= MAX_GRAPHQL_PAGES then
				cb(nil, "graphql: read-incomplete")
				return
			end
			if seen_cursors == nil then
				seen_cursors = {}
			end
			seen_cursors[next_cursor] = true
			page(next_cursor, count + 1)
		end, nil, keep_going)
	end
	page(nil, 1)
end

-- Strict connection validation: `nodes` must be a DENSE array (every index
-- 1..#nodes present, each a table with a string name) and `pageInfo`
-- must carry a boolean hasNextPage. Missing/malformed metadata is an
-- error, never a complete-empty result.
local function extract_nodes(conn: any): ({ any }?, { has_next: boolean, end_cursor: string? }?)
	if type(conn) ~= "table" or not gitlab.is_record_array(conn.nodes, 25) then
		return nil, nil
	end
	for _, n in conn.nodes do
		if type(n.name) ~= "string" or n.name == "" or (n.comparePath ~= nil and type(n.comparePath) ~= "string") then
			return nil, nil
		end
	end
	if type(conn.pageInfo) ~= "table" or type(conn.pageInfo.hasNextPage) ~= "boolean" then
		return nil, nil
	end
	local cursor = conn.pageInfo.endCursor
	if cursor ~= nil and (type(cursor) ~= "string" or cursor == "" or #cursor > 2048) then
		return nil, nil
	end
	if conn.pageInfo.hasNextPage and (cursor == nil or #conn.nodes == 0) then
		return nil, nil
	end
	return conn.nodes, { has_next = conn.pageInfo.hasNextPage, end_cursor = cursor }
end

-- Returns (nodes, page_info, state) where state is "ok" | "bad" | "identity".
-- "bad" means the connection is absent or malformed while identity is valid;
-- it is surfaced as a bounded error, never a complete-empty result.
local function validate_related_branches_page(
	data: any,
	project: gitlab.ProjectIdentity,
	iid: number,
	use_legacy: boolean,
	issue_id: number?
): ({ any }?, { has_next: boolean, end_cursor: string? }?, string, string?)
	local wi = check_work_item_identity(data, project.full_path, iid, project.id)
	if wi == nil or (issue_id ~= nil and positive_id(string.match(wi.id, "^gid://gitlab/WorkItem/(%d+)$")) ~= issue_id) then
		return nil, nil, "identity", nil
	end
	local conn = nil
	if use_legacy then
		if gitlab.is_record_array(wi.widgets, 64) then
			for _, w in wi.widgets do
				if w.__typename == "WorkItemWidgetDevelopment" then
					if conn ~= nil or type(w.relatedBranches) ~= "table" then
						return nil, nil, "bad", nil
					end
					conn = w.relatedBranches
				end
			end
		end
	elseif type(wi.features) == "table" and type(wi.features.development) == "table" then
		conn = wi.features.development.relatedBranches
	end
	if type(conn) ~= "table" then
		return nil, nil, "bad"
	end
	local nodes, page_info = extract_nodes(conn)
	if nodes == nil or page_info == nil then
		return nil, nil, "bad", nil
	end
	return nodes, page_info, "ok", wi.id
end

local function run_related_branches(
	host: string,
	project: gitlab.ProjectIdentity,
	iid: number,
	cb: gitlab.ReadCallback,
	keep_going: (() -> boolean)?,
	issue_id: number?
)
	local collected: { { name: string, confirmed: boolean, comparePath: string? } } = {}
	local cursors: { [string]: boolean } = {}
	local work_item_gid: string? = nil
	local use_legacy = false
	local function fetch_page(after: string?, page_no: number)
		local vars: { [string]: any } = {
			fullPath = project.full_path,
			iid = tostring(iid),
			first = 25,
		}
		if after ~= nil then
			vars.after = after
		end
		local query_text = if use_legacy then RELATED_BRANCHES_LEGACY_QUERY else RELATED_BRANCHES_QUERY
		post_graphql(host, project, query_text, vars, function(data, err, failure)
			if failure ~= nil then
				cb(nil, err, failure)
				return
			end
			if err ~= nil then
				if err == "graphql:capability" and not use_legacy and after == nil then
					-- Schema-capability error only: retry once with the
					-- legacy widgets document (one request per page).
					use_legacy = true
					fetch_page(nil, 1)
					return
				end
				cb(nil, if err == "graphql:capability" then "graphql: bad-response" else err)
				return
			end
			local nodes, page_info, state, gid = validate_related_branches_page(data, project, iid, use_legacy, issue_id)
			if state == "identity" or (gid ~= nil and work_item_gid ~= nil and gid ~= work_item_gid) then
				cb(nil, "graphql: identity-mismatch")
				return
			end
			if nodes == nil or page_info == nil then
				cb(nil, "graphql: bad-response")
				return
			end
			work_item_gid = gid
			local cursor = page_info.end_cursor
			if (after ~= nil and #nodes == 0) or (cursor ~= nil and cursors[cursor]) then
				cb(nil, "graphql: bad-pagination")
				return
			end
			for _, n in nodes do
				table.insert(collected, { name = n.name, confirmed = true, comparePath = n.comparePath })
			end
			if not page_info.has_next or page_no == MAX_GRAPHQL_PAGES then
				cb({ complete = not page_info.has_next, exhausted = page_info.has_next, items = collected }, nil)
			else
				cursors[cursor :: string] = true
				fetch_page(cursor, page_no + 1)
			end
		end, nil, keep_going)
	end
	fetch_page(nil, 1)
end

-- Sealed workItemUpdate context: identity (fullPath, iid, project_id) plus
-- exactly one widget. No caller-supplied GID, no raw input fields.
local function parse_work_item_update_context(variables: any): ({ [string]: any }?, string?)
	if type(variables) ~= "table" then
		return nil, "workItemUpdate: invalid-input"
	end
	for k, _ in variables do
		if k ~= "fullPath" and k ~= "iid" and k ~= "project_id" and k ~= "widget" then
			return nil, "workItemUpdate: invalid-input"
		end
	end
	local full_path = require_string(variables.fullPath)
	local iid = positive_id(variables.iid)
	local project_id = positive_id(variables.project_id)
	if full_path == nil or iid == nil or (variables.project_id ~= nil and project_id == nil) then
		return nil, "workItemUpdate: invalid-input"
	end
	local widget = variables.widget
	if type(widget) ~= "table" then
		return nil, "workItemUpdate: invalid-input"
	end
	if widget.kind == "labels" then
		for k, _ in widget do
			if k ~= "kind" and k ~= "addLabelIds" and k ~= "removeLabelIds" then
				return nil, "workItemUpdate: invalid-input"
			end
		end
		local function valid_ids(list: any): boolean
			if list == nil then
				return true
			end
			if type(list) ~= "table" then
				return false
			end
			for _, gid in list do
				if type(gid) ~= "string" or string.match(gid, "^gid://gitlab/Label/%d+$") == nil then
					return false
				end
			end
			return true
		end
		if not valid_ids(widget.addLabelIds) or not valid_ids(widget.removeLabelIds) then
			return nil, "workItemUpdate: invalid-input"
		end
		local has_add = type(widget.addLabelIds) == "table" and #widget.addLabelIds > 0
		local has_remove = type(widget.removeLabelIds) == "table" and #widget.removeLabelIds > 0
		if not has_add and not has_remove then
			return nil, "workItemUpdate: invalid-input"
		end
	elseif widget.kind == "status" then
		for k, _ in widget do
			if k ~= "kind" and k ~= "status" then
				return nil, "workItemUpdate: invalid-input"
			end
		end
		if status_number(widget.status) == nil then
			return nil, "workItemUpdate: invalid-input"
		end
	else
		return nil, "workItemUpdate: invalid-input"
	end
	return {
		fullPath = full_path,
		iid = iid,
		project_id = project_id,
		widget = widget,
	}, nil
end

-- Build the outgoing WorkItemUpdateInput from a whitelist only: { id } plus
-- exactly one widget. Internal metadata never leaves this module.
local function build_work_item_update_input(derived_gid: string, widget: any): { [string]: any }
	if widget.kind == "labels" then
		return {
			id = derived_gid,
			labelsWidget = {
				addLabelIds = widget.addLabelIds or {},
				removeLabelIds = widget.removeLabelIds or {},
			},
		}
	end
	return {
		id = derived_gid,
		statusWidget = { status = widget.status },
	}
end

-- Fresh identity read: namespace(fullPath).workItem(iid). The returned
-- fullPath/iid/GID must match the request; on any failure no write follows.
local function read_work_item_identity(
	host: string,
	project: gitlab.ProjectIdentity,
	iid: number,
	cb: (string?, string?, gitlab.AuthorizationFailure?) -> (),
	keep_going: (() -> boolean)?
)
	post_graphql(host, project, WORK_ITEM_IDENTITY_QUERY, {
		fullPath = project.full_path,
		iid = tostring(iid),
	}, function(data, err, failure)
		if err ~= nil or failure ~= nil then
			cb(nil, "workItemUpdate: identity-mismatch", failure)
			return
		end
		local wi = check_work_item_identity(data, project.full_path, iid, project.id)
		if wi == nil then
			cb(nil, "workItemUpdate: identity-mismatch")
			return
		end
		cb(wi.id, nil)
	end, nil, keep_going)
end

local function with_project(
	host: string,
	full_path: string?,
	project_id: number?,
	on_project: (gitlab.ProjectIdentity) -> (),
	on_error: gitlab.ReadCallback,
	keep_going: (() -> boolean)?
)
	gitlab.resolve_project_identity(host, full_path, project_id, function(project, err, failure)
		if project == nil then
			on_error(nil, err, failure)
			return
		end
		on_project(project)
	end, keep_going)
end

function M.graphql_query(host: string, op: string, variables: any, cb: gitlab.ReadCallback, update_gate: UpdateGate?, keep_going: (() -> boolean)?)
	local done = called_once(cb)
	if op ~= "relatedBranches" and op ~= "workItemUpdate" and op ~= "workItemStatus" then
		done(nil, "graphql: unsupported-operation")
		return
	end

	if op == "relatedBranches" or op == "workItemStatus" then
		if type(variables) ~= "table" then
			done(nil, "graphql: bad-response")
			return
		end
		local full_path, iid = require_string(variables.fullPath), positive_id(variables.iid)
		local project_id = positive_id(variables.project_id)
		if full_path == nil or iid == nil or ((op == "workItemStatus" or variables.project_id ~= nil) and project_id == nil) then
			done(nil, "graphql: bad-response")
			return
		end
		local catalog = variables.catalog == true
		with_project(host, full_path, project_id, function(project)
			if op == "relatedBranches" then
				run_related_branches(host, project, iid, done, keep_going)
			else
				run_work_item_status(host, project, iid, catalog, done, keep_going)
			end
		end, done, keep_going)
		return
	end

	-- workItemUpdate: bind to REST project identity before the fresh
	-- WorkItem identity read or the guarded, non-retried mutation.
	local ctx, cerr = parse_work_item_update_context(variables)
	if ctx == nil or cerr ~= nil then
		done(nil, cerr)
		return
	end
	with_project(host, ctx.fullPath, ctx.project_id, function(project)
		read_work_item_identity(host, project, ctx.iid, function(derived_gid, rerr, failure)
			if rerr ~= nil or derived_gid == nil or failure ~= nil then
				done(nil, rerr or "workItemUpdate: identity-mismatch", failure)
				return
			end
			local input = build_work_item_update_input(derived_gid, ctx.widget)
			local before_post: PostGate? = nil
			if update_gate ~= nil then
				before_post = function(proceed)
					update_gate(derived_gid, proceed)
				end
			end
			post_graphql(host, project, WORK_ITEM_UPDATE_MUTATION, { input = input }, function(data, err, post_failure)
				if err ~= nil or post_failure ~= nil then
					done(nil, err, post_failure)
					return
				end
				if type(data) ~= "table" or type(data.workItemUpdate) ~= "table" then
					done(nil, "graphql: bad-response")
					return
				end
				local res = data.workItemUpdate
				if type(res.errors) == "table" and #res.errors > 0 then
					done(nil, "workItemUpdate: upstream-error")
					return
				end
				if type(res.workItem) ~= "table" then
					done(nil, "graphql: bad-response")
					return
				end
				local wi = res.workItem
				if wi.id ~= derived_gid or positive_id(wi.iid) ~= ctx.iid then
					done(nil, "workItemUpdate: identity-mismatch")
					return
				end
				local fp = type(wi.project) == "table" and wi.project.fullPath or nil
				if type(fp) ~= "string" or not path_matches(fp, project.full_path) then
					done(nil, "workItemUpdate: identity-mismatch")
					return
				end
				done(wi, nil)
			end, before_post, keep_going)
		end, keep_going)
	end, done, keep_going)
end

-- The launch supplies a pair obtained once from the REST client. A raw
-- ref also works, but must be resolved before any GraphQL request.
function M.related_branches(
	host: string,
	project_ref: string | number | gitlab.ProjectIdentity,
	iid: number,
	cb: gitlab.ReadCallback,
	keep_going: (() -> boolean)?,
	issue_id: number?
)
	local done = called_once(cb)
	if type(iid) ~= "number" or positive_id(iid) ~= iid or (issue_id ~= nil and positive_id(issue_id) ~= issue_id) then
		done(nil, "graphql: invalid-identity")
		return
	end
	if type(project_ref) == "table" then
		run_related_branches(host, project_ref, iid, done, keep_going, issue_id)
		return
	end
	local path = if type(project_ref) == "string" then project_ref else nil
	local id = if type(project_ref) == "number" then project_ref else nil
	with_project(host, path, id, function(project)
		run_related_branches(host, project, iid, done, keep_going, issue_id)
	end, done, keep_going)
end

return M
