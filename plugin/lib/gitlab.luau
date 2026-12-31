--!strict
-- GitLab REST API v4 client over tern.fetch with trusted-host enforcement,
-- bounded 401 rotation replay, atomic diff version snapshots, and 512 KiB streaming job trace tail.

local auth = require("./auth")
local url = require("./url")

local M = {}

local MAX_PAGINATION_PAGES = 5
local MAX_JOB_TRACE_BYTES = 524288 -- 512 KiB rolling tail for streaming job traces

-- GitLab REST /issues rejects unknown order_by values with 400; project/status
-- are local-only column sorts and map to updated_at on the wire.
local ALLOWED_ORDER_BY: { [string]: string } = {
	updated = "updated_at",
	updated_at = "updated_at",
	created = "created_at",
	created_at = "created_at",
	title = "title",
	priority = "priority",
	due_date = "due_date",
	weight = "weight",
	iid = "iid",
	milestone = "milestone",
	label_priority = "label_priority",
	relative_position = "relative_position",
}

export type ServerVersion = {
	major: number,
	minor: number,
	raw: string,
	supports_auto_merge: boolean,
}

export type AuthorizationFailure = "authorization-failed"
export type ReadCallback = (any?, string?, AuthorizationFailure?) -> ()

export type ProjectIdentity = {
	id: number,
	full_path: string,
	ref: string | number,
	default_branch: string?,
}

type ProjectRef = string | number | ProjectIdentity

export type RequestOpts = {
	query: { [string]: any }?,
	body: any?,
	raw_text: boolean?,
	timeout_ms: number?,
	allow_401_retry: boolean?,
	stream_tail_bytes: number?,
	keep_going: (() -> boolean)?,
	bound_project: ProjectIdentity?,
}

export type Meta = {
	status: number,
	headers: { [string]: string },
	api_origin: string,
}

local version_cache: { [string]: ServerVersion } = {}
local JSON_ARRAY_TAG = getmetatable(tern.json.array({}))

-- Tern tags decoded arrays, including empty ones; an empty JSON object
-- must not be interpreted as a successful empty evidence page.
function M.is_record_array(data: any, limit: number): boolean
	if type(data) ~= "table" or getmetatable(data) ~= JSON_ARRAY_TAG then
		return false
	end
	local length = #data
	if length > limit then
		return false
	end
	local count = 0
	for index, record in data do
		if type(index) ~= "number" or index < 1 or index > length or index % 1 ~= 0
			or type(record) ~= "table" or getmetatable(record) == JSON_ARRAY_TAG then
			return false
		end
		count += 1
	end
	return count == length
end

local function copy_array(src: any): { any }
	local out = {}
	if type(src) ~= "table" then
		return out
	end
	for i = 1, #src do
		out[i] = src[i]
	end
	return out
end

local function parse_opt_int(headers: { [string]: string }?, name: string): number?
	if headers == nil then
		return nil
	end
	local v = headers[name]
	if type(v) ~= "string" or v == "" then
		return nil
	end
	return tonumber(v)
end

local function project_segment(project_ref: string | number): string
	if type(project_ref) == "number" then
		return tostring(project_ref)
	end
	return url.encode_component(project_ref)
end

local function extract_error_message(body: string?, status: number): string
	if type(body) == "string" and body ~= "" then
		local ok, parsed = pcall(tern.json.decode, body)
		if ok and type(parsed) == "table" then
			local msg = parsed.message
			if type(msg) == "string" and msg ~= "" then
				return msg
			elseif type(msg) == "table" then
				local parts: { string } = {}
				for k, v in msg do
					if type(k) == "number" then
						table.insert(parts, tostring(v))
					elseif type(v) == "table" then
						local sub: { string } = {}
						for _, sv in v do
							table.insert(sub, tostring(sv))
						end
						table.insert(parts, tostring(k) .. " " .. table.concat(sub, ", "))
					else
						table.insert(parts, tostring(k) .. ": " .. tostring(v))
					end
				end
				if #parts > 0 then
					return table.concat(parts, "; ")
				end
			end
			if type(parsed.error) == "string" and parsed.error ~= "" then
				if type(parsed.error_description) == "string" and parsed.error_description ~= "" then
					return parsed.error .. ": " .. parsed.error_description
				end
				return parsed.error
			end
		end
	end
	return "HTTP " .. tostring(status)
end

-- Strips leading UTF-8 continuation bytes and partial first line when a rolling tail truncated the head.
local function clean_truncated_tail(raw: string, truncated: boolean): string
	if not truncated or raw == "" then
		return raw
	end
	local start = 1
	local n = #raw
	-- Advance past any UTF-8 continuation bytes (0x80..0xBF).
	while start <= n do
		local b = string.byte(raw, start)
		if b >= 0x80 and b <= 0xBF then
			start += 1
		else
			break
		end
	end
	-- Trim leading partial line up to first newline if one exists.
	local nl = string.find(raw, "\n", start, true)
	if nl ~= nil and nl < n then
		start = nl + 1
	end
	return string.sub(raw, start)
end

local function check_pin_for_api_path(api_path: string): string?
	local pin_path = auth.pin_project()
	local pin_id = auth.pin_project_id()
	if pin_path == nil and pin_id == nil then
		return nil
	end
	if api_path == "/user" or api_path == "/version" then
		return nil
	end
	local seg = string.match(api_path, "^/projects/([^/]+)")
	if seg == nil then
		return "Blocked by TERN_GLAB_PIN_PROJECT (" .. tostring(pin_path or pin_id) .. ")."
	end
	local seg_num = tonumber(seg)
	if seg_num ~= nil then
		if pin_id ~= nil then
			if seg_num == pin_id then
				return nil
			end
			return "Blocked by TERN_GLAB_PIN_PROJECT_ID (" .. tostring(pin_id) .. ")."
		end
		return "Blocked by TERN_GLAB_PIN_PROJECT (set TERN_GLAB_PIN_PROJECT_ID for numeric project IDs)."
	end
	if pin_path ~= nil then
		local expected = string.lower(url.encode_component(pin_path))
		if string.lower(seg) == expected then
			return nil
		end
		return "Blocked by TERN_GLAB_PIN_PROJECT (" .. pin_path .. ")."
	end
	return nil
end

function M.request(
	host: string,
	method: string,
	api_path: string,
	opts: RequestOpts?,
	cb: (any?, Meta?, string?, number?, AuthorizationFailure?) -> ()
)
	local o: RequestOpts = opts or {}
	local called = false
	local function done(data: any?, meta: Meta?, err: string?, status: number?, failure: AuthorizationFailure?)
		if called then
			return
		end
		called = true
		cb(data, meta, err, status, failure)
	end

	local function stopped(): boolean
		if o.keep_going ~= nil and not o.keep_going() then
			done(nil, nil, "cancelled-or-deadline", 0)
			return true
		end
		return false
	end
	if stopped() then
		return
	end
	local bound_project = o.bound_project
	local profile, perr
	if bound_project ~= nil then
		profile, perr = M.profile_for_project(host, bound_project)
	else
		profile, perr = auth.get_profile(host)
	end
	if profile == nil then
		done(nil, nil, perr, 0, "authorization-failed")
		return
	end

	local pin_err = check_pin_for_api_path(api_path)
	if pin_err ~= nil then
		done(nil, nil, pin_err, 0, "authorization-failed")
		return
	end

	local function authorized(): boolean
		if bound_project ~= nil then
			local current, err = M.profile_for_project(host, bound_project)
			if current == nil then
				done(nil, nil, err, 0, "authorization-failed")
				return false
			end
		end
		return true
	end

	local upper_method = string.upper(method)
	local query_str = url.build_query(o.query)
	local full_url = profile.api_origin .. "/api/v4" .. api_path .. (if query_str ~= "" then ("?" .. query_str) else "")

	local encoded_body: string? = nil
	if o.body ~= nil then
		local ok_enc, enc = pcall(tern.json.encode, o.body)
		if not ok_enc then
			done(nil, nil, "Failed to encode request payload.", 0)
			return
		end
		encoded_body = enc
	end

	local function execute(tok_info: auth.TokenInfo, is_retry: boolean)
		if stopped() or not authorized() then
			return
		end
		local headers: { [string]: string } = {
			Authorization = "Bearer " .. tok_info.token,
			Accept = if o.raw_text then "text/plain" else "application/json",
		}
		if encoded_body ~= nil then
			headers["Content-Type"] = "application/json"
		end

		local tail_limit = o.stream_tail_bytes
		local tail_chunks: { string } = {}
		local tail_head_idx = 1
		local tail_bytes = 0
		local total_bytes = 0
		local truncated = false

		local fetch_opts: { [string]: any } = {
			method = upper_method,
			headers = headers,
			body = encoded_body,
			timeout_ms = o.timeout_ms or 30000,
		}

		if tail_limit ~= nil and tail_limit > 0 then
			fetch_opts.stream = function(chunk: string, _head: any)
				local clen = #chunk
				if clen == 0 then
					return nil
				end
				total_bytes += clen
				if clen >= tail_limit then
					tail_chunks = { string.sub(chunk, clen - tail_limit + 1) }
					tail_head_idx = 1
					tail_bytes = tail_limit
					truncated = true
					return nil
				end
				table.insert(tail_chunks, chunk)
				tail_bytes += clen
				while tail_bytes > tail_limit and tail_head_idx <= #tail_chunks do
					local oldest = tail_chunks[tail_head_idx]
					local overflow = tail_bytes - tail_limit
					if #oldest <= overflow then
						tail_chunks[tail_head_idx] = ""
						tail_head_idx += 1
						tail_bytes -= #oldest
						truncated = true
					else
						tail_chunks[tail_head_idx] = string.sub(oldest, overflow + 1)
						tail_bytes -= overflow
						truncated = true
						break
					end
				end
				return nil
			end
		end

		local ok_fetch, ferr = pcall(tern.fetch, full_url, fetch_opts, function(r)
			if not authorized() or (r.status ~= 401 and stopped()) then
				return
			end
			if r.error ~= nil or r.status == 0 then
				local msg = if r.timed_out then "Request timed out." else tostring(r.error or "Network error")
				done(nil, nil, msg, 0)
				return
			end

			local meta: Meta = {
				status = r.status,
				headers = r.headers or {},
				api_origin = profile.api_origin,
			}

			if r.status == 401 then
				local function reject()
					local msg = extract_error_message(r.body, r.status)
					done(nil, meta, "Authentication failed (401): " .. msg, 401, "authorization-failed")
				end
				if is_retry or (o.keep_going ~= nil and not o.keep_going()) then
					reject()
					return
				end
				auth.invalidate_if_gen(profile.host, tok_info.gen)
				auth.resolve_token(profile.host, true, function(new_tok, _terr)
					local can_replay = (upper_method == "GET" or o.allow_401_retry == true)
					if can_replay and new_tok ~= nil and new_tok.token ~= tok_info.token then
						execute(new_tok, true)
					else
						reject()
					end
				end)
				return
			end

			if r.status < 200 or r.status >= 300 then
				local body_for_err = r.body
				if (body_for_err == nil or body_for_err == "") and tail_limit ~= nil then
					body_for_err = table.concat(tail_chunks, "", tail_head_idx, #tail_chunks)
				end
				local msg = extract_error_message(body_for_err, r.status)
				done(nil, meta, msg, r.status)
				return
			end

			if tail_limit ~= nil and tail_limit > 0 then
				local joined = table.concat(tail_chunks, "", tail_head_idx, #tail_chunks)
				local clean = clean_truncated_tail(joined, truncated)
				done({
					text = clean,
					truncated = truncated,
					total_bytes = total_bytes,
					not_found = false,
				}, meta, nil, r.status)
				return
			end

			if o.raw_text or r.status == 204 or r.body == "" then
				done(r.body, meta, nil, r.status)
				return
			end

			local ok_dec, parsed = pcall(tern.json.decode, r.body)
			if not ok_dec then
				done(nil, meta, "Invalid JSON from GitLab API.", r.status)
				return
			end
			done(parsed, meta, nil, r.status)
		end)

		if not ok_fetch then
			done(nil, nil, "Fetch error: " .. tostring(ferr), 0)
		end
	end

	auth.resolve_token(profile.host, false, function(tok_info, terr)
		if tok_info == nil then
			done(nil, nil, terr or "Authentication unavailable.", 0, "authorization-failed")
			return
		end
		execute(tok_info, false)
	end)
end

function M.get_cached_version(host: string?): ServerVersion?
	local canon = url.canonical_host(host)
	if canon == nil then
		return nil
	end
	return version_cache[canon]
end

function M.get_version(host: string, cb: (ServerVersion?, string?) -> ())
	local profile, perr = auth.get_profile(host)
	if profile == nil then
		cb(nil, perr)
		return
	end
	local cached = version_cache[profile.host]
	if cached ~= nil then
		cb(cached, nil)
		return
	end
	M.request(profile.host, "GET", "/version", nil, function(data, _meta, err)
		if err ~= nil or type(data) ~= "table" or type(data.version) ~= "string" then
			cb(nil, err or "Could not determine GitLab version.")
			return
		end
		local maj_s, min_s = string.match(data.version, "^(%d+)%.(%d+)")
		local maj = tonumber(maj_s)
		local min = tonumber(min_s)
		if maj == nil or min == nil then
			cb(nil, "Unrecognized GitLab version: " .. data.version)
			return
		end
		local v: ServerVersion = {
			major = maj,
			minor = min,
			raw = data.version,
			supports_auto_merge = (maj > 17) or (maj == 17 and min >= 11),
		}
		version_cache[profile.host] = v
		cb(v, nil)
	end)
end

function M.get_current_user(host: string, cb: (any?, string?) -> ())
	M.request(host, "GET", "/user", nil, function(data, _meta, err)
		cb(data, err)
	end)
end

function M.list_mrs(
	host: string,
	context: { kind: string, path: string?, project_id: number? },
	params: {
		state: string?,
		scope: string?,
		username: string?,
		search: string?,
		labels: string?,
		not_labels: string?,
		author_username: string?,
		not_author_username: string?,
		assignee_username: string?,
		not_assignee_username: string?,
		reviewer_username: string?,
		not_reviewer_username: string?,
		milestone: string?,
		not_milestone: string?,
		source_branch: string?,
		target_branch: string?,
		draft: boolean?,
		wip: boolean?,
		order_by: string?,
		sort: string?,
		page: number?,
		per_page: number?,
	},
	cb: (any?, string?) -> ()
)
	local api_path: string
	if context.kind == "project" then
		if context.project_id ~= nil then
			api_path = "/projects/" .. tostring(context.project_id) .. "/merge_requests"
		elseif type(context.path) == "string" and context.path ~= "" then
			api_path = "/projects/" .. url.encode_component(context.path) .. "/merge_requests"
		else
			cb(nil, "Project path is required.")
			return
		end
	elseif context.kind == "group" then
		if type(context.path) ~= "string" or context.path == "" then
			cb(nil, "Group path is required.")
			return
		end
		api_path = "/groups/" .. url.encode_component(context.path) .. "/merge_requests"
	else
		api_path = "/merge_requests"
	end

	local q: { [string]: any } = {
		state = params.state or "opened",
		page = params.page or 1,
		per_page = params.per_page or 25,
	}

	local explicit_reviewer = (type(params.reviewer_username) == "string" and params.reviewer_username ~= "")
		or (type(params.not_reviewer_username) == "string" and params.not_reviewer_username ~= "")
	local scope = params.scope or "all"
	if scope == "review_requested" and not explicit_reviewer then
		if type(params.username) ~= "string" or params.username == "" then
			cb(nil, "Waiting for current user profile before filtering review requests.")
			return
		end
		q.scope = "all"
		q.reviewer_username = params.username
	else
		q.scope = if scope == "review_requested" then "all" else scope
	end

	if type(params.search) == "string" and params.search ~= "" then
		q.search = params.search
	end
	if type(params.labels) == "string" and params.labels ~= "" then
		q.labels = params.labels
	end
	if type(params.not_labels) == "string" and params.not_labels ~= "" then
		q["not[labels]"] = params.not_labels
	end
	if type(params.author_username) == "string" and params.author_username ~= "" then
		q.author_username = params.author_username
	end
	if type(params.not_author_username) == "string" and params.not_author_username ~= "" then
		q["not[author_username]"] = params.not_author_username
	end
	-- GitLab documents the positive assignee filter as the array form
	-- assignee_username[] and the negated filter as not[assignee_username].
	if type(params.assignee_username) == "string" and params.assignee_username ~= "" then
		q["assignee_username[]"] = params.assignee_username
	end
	if type(params.not_assignee_username) == "string" and params.not_assignee_username ~= "" then
		q["not[assignee_username]"] = params.not_assignee_username
	end
	if type(params.reviewer_username) == "string" and params.reviewer_username ~= "" then
		q.reviewer_username = params.reviewer_username
	end
	if type(params.not_reviewer_username) == "string" and params.not_reviewer_username ~= "" then
		q["not[reviewer_username]"] = params.not_reviewer_username
	end
	if type(params.milestone) == "string" and params.milestone ~= "" then
		q.milestone = params.milestone
	end
	if type(params.not_milestone) == "string" and params.not_milestone ~= "" then
		q["not[milestone]"] = params.not_milestone
	end
	if type(params.source_branch) == "string" and params.source_branch ~= "" then
		q.source_branch = params.source_branch
	end
	if type(params.target_branch) == "string" and params.target_branch ~= "" then
		q.target_branch = params.target_branch
	end
	if params.draft ~= nil then
		q.draft = if params.draft then "true" else "false"
	end
	if params.wip ~= nil then
		q.wip = if params.wip then "yes" else "no"
	end

	local order_by = params.order_by or "updated"
	if order_by == "updated" then
		q.order_by = "updated_at"
	else
		q.order_by = order_by
	end
	q.sort = params.sort or "desc"

	M.request(host, "GET", api_path, { query = q }, function(data, meta, err)
		if err ~= nil then
			cb(nil, err)
			return
		end
		local headers = if meta ~= nil then meta.headers else {}
		cb({
			items = copy_array(data),
			page = params.page or 1,
			next_page = parse_opt_int(headers, "x-next-page"),
			prev_page = parse_opt_int(headers, "x-prev-page"),
			total = parse_opt_int(headers, "x-total"),
			total_pages = parse_opt_int(headers, "x-total-pages"),
		}, nil)
	end)
end

function M.get_mr(host: string, project_ref: string | number, iid: number, cb: (any?, string?) -> ())
	local path = "/projects/" .. project_segment(project_ref) .. "/merge_requests/" .. tostring(iid)
	M.request(host, "GET", path, { query = { include_rebase_in_progress = true } }, function(data, _meta, err)
		cb(data, err)
	end)
end

function M.get_project(host: string, project_ref: string | number, cb: ReadCallback, keep_going: (() -> boolean)?)
	M.request(host, "GET", "/projects/" .. project_segment(project_ref),
		if keep_going then { keep_going = keep_going } else nil, function(data, _meta, err, _status, failure)
		cb(data, err, failure)
	end)
end

local PROJECT_BINDING_ERROR = "Blocked project identity (TERN_GLAB_PIN_PROJECT / TERN_GLAB_PIN_PROJECT_ID)."
local bound_projects: { [ProjectIdentity]: { host: string, api_origin: string } } = setmetatable({}, { __mode = "k" })

local function valid_project_path(path: any): boolean
	if type(path) ~= "string" or not string.match(path, "^[A-Za-z0-9_.-]+/[A-Za-z0-9_./-]+$")
		or string.sub(path, -1) == "/" or string.find(path, "//", 1, true) then
		return false
	end
	for segment in string.gmatch(path, "[^/]+") do
		if segment == "." or segment == ".." then
			return false
		end
	end
	return true
end

local function valid_project_id(id: any): boolean
	return type(id) == "number" and id > 0 and id <= 9007199254740991 and id % 1 == 0
end

-- Resolve the pair on the trusted REST origin. A path-only pin must use
-- the allowed path as its REST ref, even when the expected ID is known.
-- The frozen record is useful to every read in one launch; matching fields
-- alone are not a capability to skip this lookup.
function M.resolve_project_identity(
	host: string,
	full_path: string?,
	project_id: number?,
	cb: (ProjectIdentity?, string?, AuthorizationFailure?) -> (),
	keep_going: (() -> boolean)?
)
	if (full_path ~= nil and not valid_project_path(full_path)) or (project_id ~= nil and not valid_project_id(project_id))
		or (full_path == nil and project_id == nil) then
		cb(nil, "project-identity-invalid")
		return
	end
	local pin_path, pin_id = auth.pin_project(), auth.pin_project_id()
	if not auth.is_project_allowed(full_path or pin_path, project_id or pin_id) then
		cb(nil, PROJECT_BINDING_ERROR, "authorization-failed")
		return
	end
	local profile, profile_err = auth.get_profile(host)
	if profile == nil then
		cb(nil, profile_err, "authorization-failed")
		return
	end
	local ref = if pin_path ~= nil and pin_id == nil then (full_path or pin_path) else (project_id or pin_id or full_path)
	M.get_project(host, ref :: string | number, function(data, err, failure)
		if err ~= nil then
			cb(nil, err, failure)
			return
		end
		if type(data) ~= "table" or not valid_project_id(data.id) or not valid_project_path(data.path_with_namespace)
			or (project_id ~= nil and data.id ~= project_id)
			or (full_path ~= nil and string.lower(data.path_with_namespace) ~= string.lower(full_path))
			or not auth.is_project_allowed(data.path_with_namespace, data.id) then
			cb(nil, PROJECT_BINDING_ERROR, "authorization-failed")
			return
		end
		local identity: ProjectIdentity = table.freeze({
			id = data.id,
			full_path = data.path_with_namespace,
			ref = ref :: string | number,
			default_branch = if type(data.default_branch) == "string" and data.default_branch ~= "" then data.default_branch else nil,
		})
		bound_projects[identity] = { host = profile.host, api_origin = profile.api_origin }
		cb(identity, nil)
	end, keep_going)
end

function M.profile_for_project(host: string, identity: any): (auth.TrustedProfile?, string?)
	local bound = if type(identity) == "table" then bound_projects[identity] else nil
	if bound == nil then
		return nil, PROJECT_BINDING_ERROR
	end
	local profile, err = auth.get_profile(host)
	if profile == nil then
		return nil, err
	end
	if bound.host ~= profile.host or bound.api_origin ~= profile.api_origin
		or not auth.is_project_allowed(identity.full_path, identity.id)
		or check_pin_for_api_path("/projects/" .. project_segment(identity.ref)) ~= nil then
		return nil, PROJECT_BINDING_ERROR
	end
	return profile, nil
end

function M.can_skip_pipeline(host: string, project_ref: string | number, cb: (boolean) -> ())
	M.request(host, "GET", "/projects/" .. project_segment(project_ref), nil, function(project)
		cb(type(project) == "table"
			and (project.only_allow_merge_if_pipeline_succeeds == false or project.allow_merge_on_skipped_pipeline == true))
	end)
end

function M.get_approvals(host: string, project_ref: string | number, iid: number, cb: (any?, string?) -> ())
	local path = "/projects/" .. project_segment(project_ref) .. "/merge_requests/" .. tostring(iid) .. "/approvals"
	M.request(host, "GET", path, nil, function(data, _meta, err)
		cb(data, err)
	end)
end

function M.get_discussions(host: string, project_ref: string | number, iid: number, cb: (any?, string?) -> ())
	local path = "/projects/" .. project_segment(project_ref) .. "/merge_requests/" .. tostring(iid) .. "/discussions"
	local acc: { any } = {}

	local function fetch_page(page: number)
		M.request(host, "GET", path, { query = { per_page = 100, page = page } }, function(data, meta, err)
			if err ~= nil then
				cb(nil, err)
				return
			end
			if type(data) == "table" then
				for i = 1, #data do
					table.insert(acc, data[i])
				end
			end
			local next_page = parse_opt_int(if meta ~= nil then meta.headers else nil, "x-next-page")
			if next_page ~= nil and page < MAX_PAGINATION_PAGES then
				fetch_page(next_page)
			else
				cb({ items = acc, has_more = (next_page ~= nil) }, nil)
			end
		end)
	end

	fetch_page(1)
end

function M.get_latest_diff_version(host: string, project_ref: string | number, iid: number, cb: (any?, string?) -> ())
	local base = "/projects/" .. project_segment(project_ref) .. "/merge_requests/" .. tostring(iid)
	M.request(host, "GET", base .. "/versions", { query = { per_page = 1 } }, function(versions, _meta, err)
		if err ~= nil then
			cb(nil, err)
			return
		end
		if type(versions) ~= "table" or #versions == 0 or type(versions[1]) ~= "table" or versions[1].id == nil then
			cb({
				version_id = nil,
				base_sha = nil,
				start_sha = nil,
				head_sha = nil,
				files = {},
				truncated = false,
				can_inline_comment = false,
			}, nil)
			return
		end

		local version_id = versions[1].id
		M.request(host, "GET", base .. "/versions/" .. tostring(version_id), nil, function(ver, _vmeta, verr)
			if verr ~= nil then
				cb(nil, verr)
				return
			end
			if type(ver) == "table" and type(ver.diffs) == "table" then
				local files = copy_array(ver.diffs)
				local has_shas = type(ver.base_commit_sha) == "string"
					and type(ver.start_commit_sha) == "string"
					and type(ver.head_commit_sha) == "string"
				cb({
					version_id = ver.id or version_id,
					base_sha = ver.base_commit_sha,
					start_sha = ver.start_commit_sha,
					head_sha = ver.head_commit_sha,
					files = files,
					truncated = false,
					can_inline_comment = has_shas,
				}, nil)
				return
			end

			-- Fallback once to /diffs when /versions/<id> omits diffs; inline comments disabled.
			M.request(host, "GET", base .. "/diffs", { query = { per_page = 100 } }, function(diffs, dmeta, derr)
				if derr ~= nil then
					cb(nil, derr)
					return
				end
				local next_page = parse_opt_int(if dmeta ~= nil then dmeta.headers else nil, "x-next-page")
				cb({
					version_id = version_id,
					base_sha = nil,
					start_sha = nil,
					head_sha = nil,
					files = copy_array(diffs),
					truncated = (next_page ~= nil),
					can_inline_comment = false,
					fallback_notice = "Loaded diffs without version SHAs; inline comments are disabled.",
				}, nil)
			end)
		end)
	end)
end

function M.get_commits(host: string, project_ref: string | number, iid: number, cb: (any?, string?) -> ())
	local path = "/projects/" .. project_segment(project_ref) .. "/merge_requests/" .. tostring(iid) .. "/commits"
	M.request(host, "GET", path, { query = { per_page = 100 } }, function(data, meta, err)
		if err ~= nil then
			cb(nil, err)
			return
		end
		local next_page = parse_opt_int(if meta ~= nil then meta.headers else nil, "x-next-page")
		cb({ items = copy_array(data), has_more = (next_page ~= nil) }, nil)
	end)
end

function M.get_pipelines(host: string, project_ref: string | number, iid: number, cb: (any?, string?) -> ())
	local path = "/projects/" .. project_segment(project_ref) .. "/merge_requests/" .. tostring(iid) .. "/pipelines"
	M.request(host, "GET", path, { query = { per_page = 20 } }, function(data, meta, err)
		if err ~= nil then
			cb(nil, err)
			return
		end
		local next_page = parse_opt_int(if meta ~= nil then meta.headers else nil, "x-next-page")
		cb({ items = copy_array(data), has_more = (next_page ~= nil) }, nil)
	end)
end

function M.get_pipeline_jobs(
	host: string,
	pipeline_project_id: number | string,
	pipeline_id: number,
	cb: (any?, string?) -> ()
)
	local path = "/projects/" .. project_segment(pipeline_project_id) .. "/pipelines/" .. tostring(pipeline_id) .. "/jobs"
	M.request(host, "GET", path, { query = { per_page = 100 } }, function(data, meta, err)
		if err ~= nil then
			cb(nil, err)
			return
		end
		local next_page = parse_opt_int(if meta ~= nil then meta.headers else nil, "x-next-page")
		cb({ items = copy_array(data), has_more = (next_page ~= nil) }, nil)
	end)
end

function M.get_job_trace(
	host: string,
	job_project_id: number | string,
	job_id: number,
	cb: (any?, string?) -> ()
)
	local path = "/projects/" .. project_segment(job_project_id) .. "/jobs/" .. tostring(job_id) .. "/trace"
	M.request(host, "GET", path, {
		raw_text = true,
		stream_tail_bytes = MAX_JOB_TRACE_BYTES,
		timeout_ms = 60000,
	}, function(data, _meta, err, status)
		if status == 404 then
			cb({ text = "", truncated = false, total_bytes = 0, not_found = true }, nil)
			return
		end
		cb(data, err)
	end)
end

function M.search_projects(host: string, q: string, cb: (any?, string?) -> ())
	M.request(host, "GET", "/projects", {
		query = {
			membership = true,
			simple = true,
			order_by = "last_activity_at",
			per_page = 15,
			search = if q ~= "" then q else nil,
		},
	}, function(data, _meta, err)
		if err ~= nil then
			cb(nil, err)
			return
		end
		cb(copy_array(data), nil)
	end)
end

function M.search_groups(host: string, q: string, cb: (any?, string?) -> ())
	M.request(host, "GET", "/groups", {
		query = {
			per_page = 10,
			search = if q ~= "" then q else nil,
		},
	}, function(data, _meta, err)
		if err ~= nil then
			cb(nil, err)
			return
		end
		cb(copy_array(data), nil)
	end)
end

function M.approve_mr(host: string, project_id: number, iid: number, reviewed_sha: string?, cb: (any?, string?) -> ())
	local path = "/projects/" .. tostring(project_id) .. "/merge_requests/" .. tostring(iid) .. "/approve"
	local body = if type(reviewed_sha) == "string" and reviewed_sha ~= "" then { sha = reviewed_sha } else {}
	M.request(host, "POST", path, { body = body }, function(data, _meta, err)
		cb(data, err)
	end)
end

function M.unapprove_mr(host: string, project_id: number, iid: number, cb: (any?, string?) -> ())
	local path = "/projects/" .. tostring(project_id) .. "/merge_requests/" .. tostring(iid) .. "/unapprove"
	M.request(host, "POST", path, nil, function(data, _meta, err)
		cb(data, err)
	end)
end

function M.rebase_mr(host: string, project_ref: string | number, iid: number, skip_ci: boolean, cb: (string?) -> ())
	local path = "/projects/" .. project_segment(project_ref) .. "/merge_requests/" .. tostring(iid) .. "/rebase"
	M.request(host, "PUT", path, { body = { skip_ci = skip_ci } }, function(_data, _meta, err)
		cb(err)
	end)
end

function M.merge_mr(
	host: string,
	project_id: number,
	iid: number,
	payload: {
		sha: string,
		squash: boolean,
		should_remove_source_branch: boolean,
		auto_merge: boolean?,
		merge_when_pipeline_succeeds: boolean?,
	},
	cb: (any?, string?, number?) -> ()
)
	local path = "/projects/" .. tostring(project_id) .. "/merge_requests/" .. tostring(iid) .. "/merge"
	local body: { [string]: any } = {
		sha = payload.sha,
		squash = payload.squash,
		should_remove_source_branch = payload.should_remove_source_branch,
	}
	if payload.auto_merge == true then
		body.auto_merge = true
	elseif payload.merge_when_pipeline_succeeds == true then
		body.merge_when_pipeline_succeeds = true
	end
	-- Never allow 401 retry or conflict retry on merge.
	M.request(host, "PUT", path, { body = body, allow_401_retry = false }, function(data, _meta, err, status)
		cb(data, err, status)
	end)
end

function M.update_mr(host: string, project_id: number, iid: number, fields: { [string]: any }, cb: (any?, string?) -> ())
	local path = "/projects/" .. tostring(project_id) .. "/merge_requests/" .. tostring(iid)
	M.request(host, "PUT", path, { body = fields }, function(data, _meta, err)
		cb(data, err)
	end)
end

function M.create_discussion(
	host: string,
	project_id: number,
	iid: number,
	body_text: string,
	position: {
		base_sha: string,
		start_sha: string,
		head_sha: string,
		old_path: string,
		new_path: string,
		kind: "add" | "del" | "ctx",
		old_line: number?,
		new_line: number?,
	}?,
	cb: (any?, string?) -> ()
)
	local path = "/projects/" .. tostring(project_id) .. "/merge_requests/" .. tostring(iid) .. "/discussions"
	local payload: { [string]: any } = { body = body_text }
	if position ~= nil then
		local pos: { [string]: any } = {
			position_type = "text",
			base_sha = position.base_sha,
			start_sha = position.start_sha,
			head_sha = position.head_sha,
			old_path = position.old_path,
			new_path = position.new_path,
		}
		if position.kind == "add" then
			pos.new_line = position.new_line
		elseif position.kind == "del" then
			pos.old_line = position.old_line
		else
			pos.old_line = position.old_line
			pos.new_line = position.new_line
		end
		payload.position = pos
	end
	M.request(host, "POST", path, { body = payload }, function(data, _meta, err)
		cb(data, err)
	end)
end

function M.reply_discussion(
	host: string,
	project_id: number,
	iid: number,
	discussion_id: string,
	body_text: string,
	cb: (any?, string?) -> ()
)
	local path = "/projects/"
		.. tostring(project_id)
		.. "/merge_requests/"
		.. tostring(iid)
		.. "/discussions/"
		.. url.encode_component(discussion_id)
		.. "/notes"
	M.request(host, "POST", path, { body = { body = body_text } }, function(data, _meta, err)
		cb(data, err)
	end)
end

function M.resolve_discussion(
	host: string,
	project_id: number,
	iid: number,
	discussion_id: string,
	resolved: boolean,
	cb: (any?, string?) -> ()
)
	local path = "/projects/"
		.. tostring(project_id)
		.. "/merge_requests/"
		.. tostring(iid)
		.. "/discussions/"
		.. url.encode_component(discussion_id)
	M.request(host, "PUT", path, { body = { resolved = resolved } }, function(data, _meta, err)
		cb(data, err)
	end)
end

function M.retry_job(host: string, job_project_id: number | string, job_id: number, cb: (any?, string?) -> ())
	local path = "/projects/" .. project_segment(job_project_id) .. "/jobs/" .. tostring(job_id) .. "/retry"
	M.request(host, "POST", path, nil, function(data, _meta, err)
		cb(data, err)
	end)
end

function M.cancel_job(host: string, job_project_id: number | string, job_id: number, cb: (any?, string?) -> ())
	local path = "/projects/" .. project_segment(job_project_id) .. "/jobs/" .. tostring(job_id) .. "/cancel"
	M.request(host, "POST", path, nil, function(data, _meta, err)
		cb(data, err)
	end)
end

function M.retry_pipeline(
	host: string,
	pipeline_project_id: number | string,
	pipeline_id: number,
	cb: (any?, string?) -> ()
)
	local path = "/projects/" .. project_segment(pipeline_project_id) .. "/pipelines/" .. tostring(pipeline_id) .. "/retry"
	M.request(host, "POST", path, nil, function(data, _meta, err)
		cb(data, err)
	end)
end

function M.list_project_pipelines(
	host: string,
	project_ref: string | number,
	params: {
		status: string?,
		ref: string?,
		source: string?,
		page: number?,
		per_page: number?,
	},
	cb: (any?, string?) -> ()
)
	local path = "/projects/" .. project_segment(project_ref) .. "/pipelines"
	local q: { [string]: any } = {
		order_by = "id",
		sort = "desc",
		page = params.page or 1,
		per_page = params.per_page or 25,
	}
	if type(params.status) == "string" and params.status ~= "" and params.status ~= "all" then
		q.status = params.status
	end
	if type(params.ref) == "string" and params.ref ~= "" then
		q.ref = params.ref
	end
	if type(params.source) == "string" and params.source ~= "" and params.source ~= "all" then
		q.source = params.source
	end
	M.request(host, "GET", path, { query = q }, function(data, meta, err)
		if err ~= nil then
			cb(nil, err)
			return
		end
		local headers = if meta ~= nil then meta.headers else {}
		cb({
			items = copy_array(data),
			page = params.page or 1,
			next_page = parse_opt_int(headers, "x-next-page"),
			prev_page = parse_opt_int(headers, "x-prev-page"),
			total = parse_opt_int(headers, "x-total"),
			total_pages = parse_opt_int(headers, "x-total-pages"),
		}, nil)
	end)
end

function M.get_pipeline(
	host: string,
	project_ref: string | number,
	pipeline_id: number,
	cb: (any?, string?) -> ()
)
	local path = "/projects/" .. project_segment(project_ref) .. "/pipelines/" .. tostring(pipeline_id)
	M.request(host, "GET", path, nil, function(data, _meta, err)
		cb(data, err)
	end)
end

function M.get_job(host: string, project_ref: string | number, job_id: number, cb: (any?, string?) -> ())
	local path = "/projects/" .. project_segment(project_ref) .. "/jobs/" .. tostring(job_id)
	M.request(host, "GET", path, nil, function(data, _meta, err)
		cb(data, err)
	end)
end

function M.cancel_pipeline(
	host: string,
	project_ref: string | number,
	pipeline_id: number,
	cb: (any?, string?) -> ()
)
	local path = "/projects/" .. project_segment(project_ref) .. "/pipelines/" .. tostring(pipeline_id) .. "/cancel"
	M.request(host, "POST", path, nil, function(data, _meta, err)
		cb(data, err)
	end)
end

function M.play_job(host: string, project_ref: string | number, job_id: number, cb: (any?, string?) -> ())
	local path = "/projects/" .. project_segment(project_ref) .. "/jobs/" .. tostring(job_id) .. "/play"
	M.request(host, "POST", path, nil, function(data, _meta, err)
		cb(data, err)
	end)
end

function M.create_pipeline(
	host: string,
	project_ref: string | number,
	ref_name: string,
	variables: { { key: string, value: string } }?,
	cb: (any?, string?) -> ()
)
	local path = "/projects/" .. project_segment(project_ref) .. "/pipeline"
	local body: { [string]: any } = { ref = ref_name }
	if variables ~= nil and #variables > 0 then
		body.variables = variables
	end
	M.request(host, "POST", path, { body = body, allow_401_retry = false }, function(data, _meta, err)
		cb(data, err)
	end)
end

function M.list_issues(
	host: string,
	context: { kind: string, path: string?, project_id: number? },
	params: {
		state: string?,
		scope: string?,
		search: string?,
		labels: string?,
		not_labels: string?,
		order_by: string?,
		sort: string?,
		page: number?,
		per_page: number?,
	},
	cb: (any?, string?) -> ()
)
	local api_path: string
	if context.kind == "project" then
		if context.project_id ~= nil then
			api_path = "/projects/" .. tostring(context.project_id) .. "/issues"
		elseif type(context.path) == "string" and context.path ~= "" then
			api_path = "/projects/" .. url.encode_component(context.path) .. "/issues"
		else
			cb(nil, "Project path is required.")
			return
		end
	elseif context.kind == "group" then
		if type(context.path) ~= "string" or context.path == "" then
			cb(nil, "Group path is required.")
			return
		end
		api_path = "/groups/" .. url.encode_component(context.path) .. "/issues"
	else
		api_path = "/issues"
	end

	local q: { [string]: any } = {
		state = params.state or "opened",
		scope = params.scope or "all",
		page = params.page or 1,
		per_page = params.per_page or 25,
	}
	if type(params.search) == "string" and params.search ~= "" then
		q.search = params.search
	end
	if type(params.labels) == "string" and params.labels ~= "" then
		q.labels = params.labels
	end
	if type(params.not_labels) == "string" and params.not_labels ~= "" then
		q["not[labels]"] = params.not_labels
	end
	local raw_order = params.order_by or "updated"
	q.order_by = ALLOWED_ORDER_BY[raw_order] or "updated_at"
	q.sort = if params.sort == "asc" then "asc" else "desc"

	M.request(host, "GET", api_path, { query = q }, function(data, meta, err)
		if err ~= nil then
			cb(nil, err)
			return
		end
		local headers = if meta ~= nil then meta.headers else {}
		cb({
			items = copy_array(data),
			page = params.page or 1,
			next_page = parse_opt_int(headers, "x-next-page"),
			prev_page = parse_opt_int(headers, "x-prev-page"),
			total = parse_opt_int(headers, "x-total"),
			total_pages = parse_opt_int(headers, "x-total-pages"),
		}, nil)
	end)
end

function M.list_labels(
	host: string,
	context: { kind: string, path: string?, project_id: number? },
	cb: (any?, string?) -> ()
)
	local api_path: string
	if context.kind == "project" then
		if type(context.project_id) == "number" then
			api_path = "/projects/" .. tostring(context.project_id) .. "/labels"
		elseif type(context.path) == "string" and context.path ~= "" then
			api_path = "/projects/" .. url.encode_component(context.path) .. "/labels"
		else
			cb({}, nil)
			return
		end
	elseif context.kind == "group" then
		if type(context.path) ~= "string" or context.path == "" then
			cb({}, nil)
			return
		end
		api_path = "/groups/" .. url.encode_component(context.path) .. "/labels"
	else
		-- GitLab has no non-admin global /labels endpoint.
		cb({}, nil)
		return
	end

	local names: { string } = {}
	local function fetch_page(page: number)
		M.request(host, "GET", api_path, { query = { per_page = 100, page = page } }, function(data, meta, err)
			if err ~= nil then
				cb(nil, err)
				return
			end
			if type(data) == "table" then
				for i = 1, #data do
					local item = data[i]
					if type(item) == "table" and type(item.name) == "string" and item.name ~= "" then
						table.insert(names, item.name)
					end
				end
			end
			local next_page = parse_opt_int(if meta ~= nil then meta.headers else nil, "x-next-page")
			if next_page ~= nil and next_page > page and page < MAX_PAGINATION_PAGES then
				fetch_page(next_page)
			else
				cb(names, nil)
			end
		end)
	end

	fetch_page(1)
end

local function scoped_issue_path(project_ref: ProjectRef, iid: number): (string?, ProjectIdentity?)
	if type(project_ref) == "table" then
		if bound_projects[project_ref] == nil then
			return nil, nil
		end
		return "/projects/" .. project_segment(project_ref.ref) .. "/issues/" .. tostring(iid), project_ref
	end
	return "/projects/" .. project_segment(project_ref) .. "/issues/" .. tostring(iid), nil
end

function M.get_issue(host: string, project_ref: ProjectRef, iid: number, cb: ReadCallback, keep_going: (() -> boolean)?)
	local path, project = scoped_issue_path(project_ref, iid)
	if path == nil then
		cb(nil, PROJECT_BINDING_ERROR, "authorization-failed")
		return
	end
	local opts = if keep_going or project then { keep_going = keep_going, bound_project = project } else nil
	M.request(host, "GET", path, opts, function(data, _meta, err, _status, failure)
		cb(data, err, failure)
	end)
end

function M.get_issue_discussions(host: string, project_ref: string | number, iid: number, cb: (any?, string?) -> ())
	local path = "/projects/" .. project_segment(project_ref) .. "/issues/" .. tostring(iid) .. "/discussions"
	local acc: { any } = {}

	local function fetch_page(page: number)
		M.request(host, "GET", path, { query = { per_page = 100, page = page } }, function(data, meta, err)
			if err ~= nil then
				cb(nil, err)
				return
			end
			if type(data) == "table" then
				for i = 1, #data do
					table.insert(acc, data[i])
				end
			end
			local next_page = parse_opt_int(if meta ~= nil then meta.headers else nil, "x-next-page")
			if next_page ~= nil and page < MAX_PAGINATION_PAGES then
				fetch_page(next_page)
			else
				cb({ items = acc, has_more = (next_page ~= nil) }, nil)
			end
		end)
	end

	fetch_page(1)
end

function M.create_issue(
	host: string,
	project_ref: string | number,
	fields: { title: string, description: string?, labels: string? },
	cb: (any?, string?) -> ()
)
	local path = "/projects/" .. project_segment(project_ref) .. "/issues"
	local body: { [string]: any } = {
		title = fields.title,
		description = fields.description or "",
	}
	if type(fields.labels) == "string" and fields.labels ~= "" then
		body.labels = fields.labels
	end
	M.request(host, "POST", path, { body = body, allow_401_retry = false }, function(data, _meta, err)
		cb(data, err)
	end)
end

function M.update_issue(
	host: string,
	project_ref: string | number,
	iid: number,
	fields: { [string]: any },
	cb: (any?, string?) -> ()
)
	local path = "/projects/" .. project_segment(project_ref) .. "/issues/" .. tostring(iid)
	M.request(host, "PUT", path, { body = fields }, function(data, _meta, err)
		cb(data, err)
	end)
end

function M.create_issue_discussion(
	host: string,
	project_ref: string | number,
	iid: number,
	body_text: string,
	cb: (any?, string?) -> ()
)
	local path = "/projects/" .. project_segment(project_ref) .. "/issues/" .. tostring(iid) .. "/discussions"
	M.request(host, "POST", path, { body = { body = body_text } }, function(data, _meta, err)
		cb(data, err)
	end)
end

local function page_number(raw: string?): number?
	local n = if raw ~= nil and string.match(raw, "^%d+$") then tonumber(raw) else nil
	return if n ~= nil and n <= 9007199254740991 then n else nil
end

local function link_page(href: string, origin: string, route: string): number?
	local target, query = string.match(href, "^([^?#]+)%?([^#]+)$")
	if target == nil or query == nil
		or (string.lower(target) ~= string.lower(route) and string.lower(target) ~= string.lower(origin .. route)) then
		return nil
	end
	local page = nil
	for _, param in string.split(query, "&") do
		local name, value = string.match(param, "^([^=]+)=(.+)$")
		if name == nil then
			return nil
		elseif name == "page" then
			if page ~= nil then
				return nil
			end
			page = page_number(value)
			if page == nil or page < 1 then
				return nil
			end
		end
	end
	return page
end

-- Use only validated offsets from Link; never follow the supplied URL.
-- A last link is evidence of unread pages, not permission to skip to it.
local function link_scan_pages(raw: string, origin: string, route: string): (number?, number?, boolean)
	if #raw > 8192 then
		return nil, nil, false
	end
	local next_page, last_page = nil, nil
	for _, link in string.split(raw, ",") do
		local href, rel = string.match(link, '^%s*<([^<>%s]+)>%s*;%s*rel%s*=%s*"([%a]+)"%s*$')
		if href == nil then
			href, rel = string.match(link, "^%s*<([^<>%s]+)>%s*;%s*rel%s*=%s*([%a]+)%s*$")
		end
		if href == nil or rel == nil then
			return nil, nil, false
		end
		rel = string.lower(rel)
		if rel == "next" or rel == "last" then
			local page = link_page(href, origin, route)
			if page == nil or (if rel == "next" then next_page ~= nil else last_page ~= nil) then
				return nil, nil, false
			end
			if rel == "next" then
				next_page = page
			else
				last_page = page
			end
		end
	end
	return next_page, last_page, true
end

local function next_scan_page(
	headers: { [string]: string },
	origin: string,
	route: string,
	page: number,
	record_count: number,
	previous_last: number?
): (number?, number?, boolean)
	local reported = headers["x-page"]
	if reported ~= nil and page_number(reported) ~= page then
		return nil, nil, false
	end
	local header = headers["x-next-page"]
	local next_page = nil
	if header ~= nil and header ~= "" then
		next_page = page_number(header)
		if next_page ~= page + 1 then
			return nil, nil, false
		end
	end

	local link, link_last = headers.link, nil
	if link ~= nil and link ~= "" then
		local next_link, last_link, valid = link_scan_pages(link, origin, route)
		if not valid or (next_link ~= nil and next_link ~= page + 1) or (header ~= nil and next_page ~= next_link) then
			return nil, nil, false
		end
		next_page, link_last = next_link, last_link
	end

	local raw_total = headers["x-total-pages"]
	local total = page_number(raw_total)
	if raw_total ~= nil and (total == nil or (link_last ~= nil and link_last ~= total)) then
		return nil, nil, false
	end
	local last_page = total or link_last or previous_last
	if last_page ~= nil then
		if (previous_last ~= nil and last_page < previous_last) or (last_page > page) ~= (next_page ~= nil)
			or (last_page < page and not (last_page == 0 and page == 1 and record_count == 0)) then
			return nil, nil, false
		end
	end
	return next_page, last_page, true
end

local function fetch_typed_scan(
	host: string,
	project_ref: ProjectRef,
	iid: number,
	relation: string,
	cb: ReadCallback,
	keep_going: (() -> boolean)?
)
	local path, project = scoped_issue_path(project_ref, iid)
	if path == nil then
		cb(nil, PROJECT_BINDING_ERROR, "authorization-failed")
		return
	end
	local api_path = path .. "/" .. relation
	local acc: { any } = {}
	local route = "/api/v4" .. api_path
	local function fetch_page(page: number, previous_last: number?)
		M.request(host, "GET", api_path, {
			query = { per_page = 100, page = page }, keep_going = keep_going, bound_project = project,
		}, function(data, meta, err, _status, failure)
			if err ~= nil or failure ~= nil then
				cb(nil, err, failure)
				return
			end
			if meta == nil or not M.is_record_array(data, 100) then
				cb(nil, "malformed-page")
				return
			end
			local next_page, last_page, valid = next_scan_page(meta.headers, meta.api_origin, route, page, #data, previous_last)
			if not valid or (#data == 0 and (page > 1 or next_page ~= nil)) then
				cb(nil, "malformed-pagination")
				return
			end
			for _, record in data do
				table.insert(acc, record)
			end
			if next_page == nil or page == MAX_PAGINATION_PAGES then
				cb({ complete = next_page == nil, exhausted = next_page ~= nil, items = acc }, nil)
			else
				fetch_page(next_page, last_page)
			end
		end)
	end
	fetch_page(1)
end

function M.closed_by(host: string, project_ref: ProjectRef, iid: number, cb: ReadCallback, keep_going: (() -> boolean)?)
	fetch_typed_scan(host, project_ref, iid, "closed_by", cb, keep_going)
end

function M.related_merge_requests(host: string, project_ref: ProjectRef, iid: number, cb: ReadCallback, keep_going: (() -> boolean)?)
	fetch_typed_scan(host, project_ref, iid, "related_merge_requests", cb, keep_going)
end

-- GraphQL-only: the only documented related-branches surface is the fixed
-- namespace/fullPath workItem query (with legacy widgets capability
-- fallback); there is no documented REST related_branches route.
function M.related_branches(
	host: string,
	project_ref: ProjectRef,
	iid: number,
	cb: ReadCallback,
	keep_going: (() -> boolean)?,
	issue_id: number?
)
	local graphql = require("./graphql")
	graphql.related_branches(host, project_ref, iid, cb, keep_going, issue_id)
end

function M.reply_issue_discussion(
	host: string,
	project_ref: string | number,
	iid: number,
	discussion_id: string,
	body_text: string,
	cb: (any?, string?) -> ()
)
	local path = "/projects/"
		.. project_segment(project_ref)
		.. "/issues/"
		.. tostring(iid)
		.. "/discussions/"
		.. url.encode_component(discussion_id)
		.. "/notes"
	M.request(host, "POST", path, { body = { body = body_text } }, function(data, _meta, err)
		cb(data, err)
	end)
end

return M
