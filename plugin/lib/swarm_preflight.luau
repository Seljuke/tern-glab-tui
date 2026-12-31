--!strict
-- Host-side preflight over injected accessors: issue identity plus complete
-- closing MR, related MR and structured branch evidence. The project
-- accessor is synchronous (the host resolves it once through trusted REST).
-- Issue accessors are synchronous for pure calls, or (iid, callback,
-- issue_id?) when preflight_project receives a completion callback.
-- Only the separate authorization-failed marker aborts the project scan;
-- transport error text never determines its scope.

local M = {}

export type Accessors = {
	get_project: any,
	get_issue: any,
	closed_by: any,
	related_merge_requests: any,
	related_branches: any,
}

export type Result = {
	kind: "eligible" | "verifyOnly" | "existingWork" | "held",
	reason: string,
	iid: number?,
}

export type Excluded = {
	kind: "existingWork" | "held",
	reason: string,
	iid: number,
}

export type Selection = {
	eligible: { number },
	verify_only: { number },
	admitted: { number },
	excluded: { Excluded },
}

local MAX_ISSUES = 24
local SCAN_CONCURRENCY = 6

type AuthorizationFailure = "authorization-failed"

local function positive_int(value: any): boolean
	return type(value) == "number" and value > 0 and value <= 9007199254740991 and value == math.floor(value)
end

local function read_sync(fn: any, arg: any): (any, AuthorizationFailure?)
	if type(fn) ~= "function" then
		return nil, nil
	end
	local ok, data, _, failure = pcall(fn, arg)
	if not ok then
		return nil, nil
	end
	return data, if failure == "authorization-failed" then failure else nil
end

local function scan_records(data: any, malformed: string): ({ any }?, string?)
	if type(data) ~= "table" or (data.exhausted ~= nil and type(data.exhausted) ~= "boolean") then
		return nil, malformed
	end
	if data.exhausted == true or data.complete == false then
		return nil, "scan-incomplete"
	end
	if data.complete ~= true or (data.supported ~= nil and data.supported ~= true) or type(data.items) ~= "table" then
		return nil, malformed
	end
	local items = data.items
	local count = 0
	for index, item in items do
		if not positive_int(index) or index > #items or type(item) ~= "table" then
			return nil, malformed
		end
		count += 1
	end
	if count ~= #items then
		return nil, malformed
	end
	return items, nil
end

local function held(reason: string, iid: number?): Result
	return { kind = "held", reason = reason, iid = iid }
end

local function valid_issue(issue: any, iid: number, project_id: number): string?
	if type(issue) ~= "table" then
		return "get-issue-failed"
	end
	if not positive_int(issue.id) or not positive_int(issue.iid) or issue.iid ~= iid or issue.project_id ~= project_id then
		return "issue-identity-mismatch"
	end
	if issue.state ~= "opened" and issue.state ~= "closed" then
		return "issue-state-unrecognized"
	end
	return nil
end

local function valid_mr(mr: any): boolean
	return positive_int(mr.id) and positive_int(mr.iid) and positive_int(mr.target_project_id)
		and type(mr.target_branch) == "string" and mr.target_branch ~= ""
		and (mr.state == "opened" or mr.state == "closed" or mr.state == "merged")
		and (mr.merged == nil or mr.merged == (mr.state == "merged"))
end

local function consistent_mr_iid(by_project: { [number]: { [number]: number } }, mr: any): boolean
	local ids = by_project[mr.target_project_id]
	if ids == nil then
		ids = {}
		by_project[mr.target_project_id] = ids
	end
	local previous = ids[mr.iid]
	if previous ~= nil and previous ~= mr.id then
		return false
	end
	ids[mr.iid] = mr.id
	return true
end

local function classify_evidence(
	iid: number,
	issue_state: string,
	project: any,
	closed_by: { any },
	related: { any },
	branches: { any }
): Result
	local closing: { [number]: any } = {}
	local by_project: { [number]: { [number]: number } } = {}
	local merged_dev, merged_elsewhere = false, false
	for _, mr in closed_by do
		if not valid_mr(mr) or closing[mr.id] ~= nil then
			return held("closed-by-scan-malformed", iid)
		end
		if not consistent_mr_iid(by_project, mr) then
			return held("conflicting-signals", iid)
		end
		closing[mr.id] = mr
		if mr.state == "merged" then
			if mr.target_project_id == project.id and mr.target_branch == project.dev_branch then
				merged_dev = true
			else
				merged_elsewhere = true
			end
		end
	end

	local live, unconfirmed_merge = false, false
	local seen: { [number]: boolean } = {}
	for _, mr in related do
		if not valid_mr(mr) or seen[mr.id] then
			return held("related-mr-scan-malformed", iid)
		end
		if not consistent_mr_iid(by_project, mr) then
			return held("conflicting-signals", iid)
		end
		seen[mr.id] = true
		local matches = closing[mr.id]
		if matches ~= nil and (matches.iid ~= mr.iid or matches.target_project_id ~= mr.target_project_id
			or matches.target_branch ~= mr.target_branch or matches.state ~= mr.state) then
			return held("conflicting-signals", iid)
		end
		live = live or mr.state == "opened"
		unconfirmed_merge = unconfirmed_merge or (mr.state == "merged" and matches == nil)
	end

	for _, branch in branches do
		if type(branch.name) ~= "string" or branch.name == "" or branch.confirmed ~= true then
			return held("related-branch-scan-malformed", iid)
		end
		live = true
	end

	if (live and (merged_dev or merged_elsewhere)) or (merged_dev and merged_elsewhere) then
		return held("conflicting-signals", iid)
	end
	-- Related MRs can merely mention the issue, even before it was
	-- created. With no closing link, investigate an open issue on DEV;
	-- any confirmed live MR or branch below still excludes it.
	if unconfirmed_merge and (issue_state ~= "opened" or #closed_by > 0) then
		return held("merged-without-closing-proof", iid)
	end
	for _, mr in closed_by do
		if mr.state == "opened" and not seen[mr.id] then
			return held("unconfirmed-open-mr", iid)
		end
	end
	if merged_dev then
		return { kind = "verifyOnly", reason = "merged-into-dev", iid = iid }
	end
	if live then
		return { kind = "existingWork", reason = "live-relation", iid = iid }
	end
	if merged_elsewhere then
		return held("merged-off-dev", iid)
	end
	return { kind = "eligible", reason = "no-live-links", iid = iid }
end

local function scan_issue(
	accessors: Accessors,
	iid: number,
	project: any,
	asynchronous: boolean,
	expired: () -> boolean,
	on_result: (Result?, AuthorizationFailure?) -> ()
)
	local function receive(fn: any, cb: (any) -> (), issue_id: number?)
		if expired() then
			on_result(held("cancelled-or-deadline", iid))
			return
		end
		local function received(data: any, _err: string?, failure: AuthorizationFailure?)
			if failure == "authorization-failed" then
				on_result(nil, failure)
			elseif expired() then
				on_result(held("cancelled-or-deadline", iid))
			else
				cb(data)
			end
		end
		if asynchronous and type(fn) == "function" then
			fn(iid, received, issue_id)
		else
			local data, failure = read_sync(fn, iid)
			received(data, nil, failure)
		end
	end

	receive(accessors.get_issue, function(issue)
		local issue_err = valid_issue(issue, iid, project.id)
		if issue_err ~= nil then
			on_result(held(issue_err, iid))
			return
		end
		receive(accessors.closed_by, function(closing)
			local closed_by, closed_err = scan_records(closing, "closed-by-scan-malformed")
			if closed_by == nil then
				on_result(held(closed_err :: string, iid))
				return
			end
			receive(accessors.related_merge_requests, function(merge_requests)
				local related, related_err = scan_records(merge_requests, "related-mr-scan-malformed")
				if related == nil then
					on_result(held(related_err :: string, iid))
					return
				end
				receive(accessors.related_branches, function(related_branches)
					local branches, branch_err = scan_records(related_branches, "related-branch-scan-malformed")
					if branches == nil then
						on_result(held(branch_err :: string, iid))
						return
					end
					on_result(classify_evidence(iid, issue.state, project, closed_by, related, branches))
				end, issue.id)
			end)
		end)
	end)
end

local function unwrap(fixture: any): (Accessors?, number?, any)
	if type(fixture) ~= "table" then
		return nil, nil, nil
	end
	local accessors = if type(fixture.accessors) == "table" then fixture.accessors else fixture
	local iid = if type(fixture.iid) == "number" then fixture.iid
		elseif type(fixture.issue_iid) == "number" then fixture.issue_iid else nil
	return accessors, iid, fixture
end

local function fetch_project(accessors: Accessors, project_id: any): any
	local project = read_sync(accessors.get_project, project_id)
	if type(project) ~= "table" or not positive_int(project.id) or (project_id ~= nil and project.id ~= project_id)
		or type(project.default_branch) ~= "string" or project.default_branch == ""
		or type(project.dev_branch) ~= "string" or project.dev_branch == "" then
		return nil
	end
	return project
end

function M.classify_issue(fixture: any): Result
	local accessors, iid, raw = unwrap(fixture)
	if accessors == nil or iid == nil or not positive_int(iid) then
		return held("accessor-missing", iid)
	end
	local project = fetch_project(accessors, raw.project_id)
	if project == nil then
		return held("project-read-failed", iid)
	end
	local result: Result
	scan_issue(accessors, iid, project, false, function() return false end, function(value, failure)
		result = value or held(failure :: string, iid)
	end)
	return result
end

local function selection(results: { Result }): Selection
	local eligible: { number } = {}
	local verify_only: { number } = {}
	local admitted: { number } = {}
	local excluded: { Excluded } = {}
	for _, r in results do
		local iid = r.iid :: number
		if r.kind == "eligible" then
			table.insert(eligible, iid)
			table.insert(admitted, iid)
		elseif r.kind == "verifyOnly" then
			table.insert(verify_only, iid)
			table.insert(admitted, iid)
		else
			table.insert(excluded, { iid = iid, kind = r.kind, reason = r.reason })
		end
	end
	return { eligible = eligible, verify_only = verify_only, admitted = admitted, excluded = excluded }
end

-- Async callers receive a finish-on-deadline callback. Settling freezes
-- proven results and holds only unfinished issues, including queued ones.
function M.preflight_project(fixture: any, done: ((any) -> ())?): any
	local accessors, _, raw = unwrap(fixture)
	local iids: { number } = {}
	local seen: { [number]: boolean } = {}
	if type(raw) == "table" and type(raw.issue_iids) == "table" then
		for _, iid in ipairs(raw.issue_iids) do
			if positive_int(iid) and not seen[iid] then
				table.insert(iids, iid)
				seen[iid] = true
				if #iids == MAX_ISSUES then
					break
				end
			end
		end
	end
	table.sort(iids)

	local settled, pumping = false, false
	local active, next_index = 0, 1
	local results: { Result } = {}
	local reply: any = nil
	local function expired(): boolean
		return settled or (raw.cancelled ~= nil and raw.cancelled())
			or (raw.deadline_ms ~= nil and raw.now_ms() >= raw.deadline_ms)
	end
	local function finish(failure: AuthorizationFailure?)
		if settled then
			return
		end
		settled = true
		if failure ~= nil then
			table.clear(results)
			reply = { ok = false, global_error = failure, results = results }
		else
			for i, iid in iids do
				if results[i] == nil then
					results[i] = held("cancelled-or-deadline", iid)
				end
			end
			reply = { ok = true, results = results, selection = selection(results) }
		end
		if done ~= nil then
			done(reply)
		end
	end

	if accessors ~= nil and expired() then
		finish()
		return if done ~= nil then finish else reply
	end
	local project = if accessors ~= nil then fetch_project(accessors, raw.project_id) else nil
	if project == nil or accessors == nil then
		reply = { ok = false, global_error = "project-read-failed", results = results }
		if done ~= nil then
			done(reply)
			return nil
		end
		return reply
	end

	local function pump()
		if settled or pumping then
			return
		end
		pumping = true
		while not expired() and active < SCAN_CONCURRENCY and next_index <= #iids do
			local index = next_index
			next_index += 1
			active += 1
			scan_issue(accessors, iids[index], project, done ~= nil, expired, function(result, failure)
				if settled then
					return
				end
				if failure ~= nil then
					finish(failure)
					return
				end
				results[index] = result :: Result
				active -= 1
				pump()
			end)
		end
		pumping = false
		if expired() or (active == 0 and next_index > #iids) then
			finish()
		end
	end
	pump()
	return if done ~= nil then finish else reply
end

local EXCLUSION_REASONS: { [string]: string } = {
	["get-issue-failed"] = "issue read failed",
	["issue-identity-mismatch"] = "issue identity did not match",
	["issue-state-unrecognized"] = "issue state was not recognized",
	["closed-by-scan-malformed"] = "closing MR evidence unavailable",
	["related-mr-scan-malformed"] = "related MR evidence unavailable",
	["related-branch-scan-malformed"] = "branch evidence unavailable",
	["conflicting-signals"] = "conflicting evidence",
	["merged-off-dev"] = "merged outside this project's dev",
	["merged-without-closing-proof"] = "related merge has no closing proof",
	["unconfirmed-open-mr"] = "open closing MR was not corroborated",
	["scan-incomplete"] = "scan incomplete",
	["cancelled-or-deadline"] = "scan deadline reached",
	["live-relation"] = "confirmed existing work",
}

function M.exclusion_summary(excluded: { Excluded }, reason_first: boolean?): string
	local by_reason: { [string]: { string } } = {}
	local reasons: { string } = {}
	for _, r in excluded do
		local kind = if r.kind == "held" then "held" else "existing work"
		local label = EXCLUSION_REASONS[r.reason] or "evidence unavailable"
		local reason = if reason_first then label else kind .. " (" .. label .. ")"
		local group = by_reason[reason]
		if group == nil then
			group = {}
			by_reason[reason] = group
			table.insert(reasons, reason)
		end
		table.insert(group, "#" .. tostring(r.iid))
	end
	for i, reason in reasons do
		local ids = table.concat(by_reason[reason], ", ")
		reasons[i] = if reason_first then reason .. ": " .. ids else ids .. ": " .. reason
	end
	return table.concat(reasons, "; ")
end

return M
