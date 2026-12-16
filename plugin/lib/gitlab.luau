--!strict
-- GitLab REST API v4 client over tern.fetch with trusted-host enforcement,
-- bounded 401 rotation replay, atomic diff version snapshots, and 512 KiB streaming job trace tail.

local auth = require("./auth")
local url = require("./url")

local M = {}

local MAX_PAGINATION_PAGES = 5
local MAX_JOB_TRACE_BYTES = 524288 -- 512 KiB rolling tail for streaming job traces

export type ServerVersion = {
	major: number,
	minor: number,
	raw: string,
	supports_auto_merge: boolean,
}

export type RequestOpts = {
	query: { [string]: any }?,
	body: any?,
	raw_text: boolean?,
	timeout_ms: number?,
	allow_401_retry: boolean?,
	stream_tail_bytes: number?,
}

export type Meta = {
	status: number,
	headers: { [string]: string },
}

local version_cache: { [string]: ServerVersion } = {}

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
	cb: (any?, Meta?, string?, number?) -> ()
)
	local o: RequestOpts = opts or {}
	local called = false
	local function done(data: any?, meta: Meta?, err: string?, status: number?)
		if called then
			return
		end
		called = true
		cb(data, meta, err, status)
	end

	local profile, perr = auth.get_profile(host)
	if profile == nil then
		done(nil, nil, perr, 0)
		return
	end

	local pin_err = check_pin_for_api_path(api_path)
	if pin_err ~= nil then
		done(nil, nil, pin_err, 0)
		return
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
			if r.error ~= nil or r.status == 0 then
				local msg = if r.timed_out then "Request timed out." else tostring(r.error or "Network error")
				done(nil, nil, msg, 0)
				return
			end

			local meta: Meta = {
				status = r.status,
				headers = r.headers or {},
			}

			if r.status == 401 and not is_retry then
				auth.invalidate_if_gen(profile.host, tok_info.gen)
				auth.resolve_token(profile.host, true, function(new_tok, _terr)
					local can_replay = (upper_method == "GET" or o.allow_401_retry == true)
					if can_replay and new_tok ~= nil and new_tok.token ~= tok_info.token then
						execute(new_tok, true)
					else
						local msg = extract_error_message(r.body, r.status)
						done(nil, meta, "Authentication failed (401): " .. msg, 401)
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
			done(nil, nil, terr or "Authentication unavailable.", 0)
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

	local scope = params.scope or "all"
	if scope == "review_requested" then
		if type(params.username) ~= "string" or params.username == "" then
			cb(nil, "Waiting for current user profile before filtering review requests.")
			return
		end
		q.scope = "all"
		q.reviewer_username = params.username
	else
		q.scope = scope
	end

	if type(params.search) == "string" and params.search ~= "" then
		q.search = params.search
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
	local order_by = params.order_by or "updated"
	q.order_by = if order_by == "updated" then "updated_at" else order_by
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

function M.get_issue(host: string, project_ref: string | number, iid: number, cb: (any?, string?) -> ())
	local path = "/projects/" .. project_segment(project_ref) .. "/issues/" .. tostring(iid)
	M.request(host, "GET", path, nil, function(data, _meta, err)
		cb(data, err)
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
