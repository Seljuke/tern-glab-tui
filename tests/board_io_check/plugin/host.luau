--!strict
-- Real BoardIO, reducer, and GraphQL adapter over fake GitLab responses.
local board_io = require("./lib/board_io")
local fake_state = require("./lib/fake_state")

local HOST = "gitlab.mock.local"
local PROJECT_PATH = "alice/demo-repo"
local PROJECT_ID = 501
local PROJECT_API = "/projects/501"
local PINNED_PROJECT_API = "/projects/alice%2Fdemo-repo"
local GROUP_BOARDS_API = "/groups/alice/boards"
local GROUP = { id = 8, name = "Alice", web_url = "https://gitlab.mock.local/groups/alice" }
local GROUP_NAMESPACE = { id = 8, path = "alice", full_path = "alice", kind = "group" }

local fails = 0
local lines: { string } = {}

local function expect(name: string, cond: boolean, detail: string?)
	if cond then
		table.insert(lines, "PASS " .. name)
	else
		fails += 1
		table.insert(lines, "FAIL " .. name .. (if detail then (" — " .. detail) else ""))
	end
end

local function L(n: number): string
	return "gid://gitlab/Label/" .. tostring(n)
end

local function S(n: number, kind: string?): string
	return "gid://gitlab/WorkItems::Statuses::" .. (kind or "SystemDefined") .. "::Status/" .. tostring(n)
end

local function rest(): any
	return fake_state.rest
end

local function gq(): any
	return fake_state.gq
end

local function reset_fakes()
	fake_state.reset()
	board_io.reset_attempts()
end

local function response(data: any): any
	return function()
		return data
	end
end

local function pages(first: any, second: any): any
	return function(req: any)
		if req.opts.query.page == 1 then
			return first, "2"
		end
		return second, ""
	end
end

local function set_project_route(suffix: string, handler: any)
	rest().handlers[PROJECT_API .. suffix] = handler
	rest().handlers[PINNED_PROJECT_API .. suffix] = handler
end

local function set_project(namespace: any?)
	set_project_route("", response({
		id = PROJECT_ID,
		path_with_namespace = PROJECT_PATH,
		namespace = namespace or { id = 8, path = "alice", full_path = "alice", kind = "user" },
	}))
end

local function set_issue(data: any)
	data.id = data.id or PROJECT_ID * 1000 + data.iid
	data.project_id = PROJECT_ID
	set_project_route("/issues/" .. tostring(data.iid), response(data))
end

local function label_list(id: number, name: string): any
	-- The documented nested label can omit its ID.
	return { id = id, position = id, label = { name = name, color = "#428bca" } }
end

local function status_list(id: number, status_id: number, name: string): any
	return { id = id, position = id, status = { id = status_id, name = name } }
end

local function label_board(): any
	return { id = 1, name = "Project workflow", lists = {
		label_list(101, "backlog"),
		label_list(102, "ready"),
		label_list(103, "doing"),
		label_list(104, "done"),
		label_list(105, "in-review"),
	} }
end

local function set_boards(project_boards: any, group_boards: any?)
	set_project_route("/boards", response(project_boards))
	if group_boards ~= nil then
		rest().handlers[GROUP_BOARDS_API] = response(group_boards)
	end
end

local DEFAULT_LABELS = {
	{ id = 10, name = "backlog" },
	{ id = 11, name = "ready" },
	{ id = 20, name = "doing" },
	{ id = 30, name = "done" },
	{ id = 31, name = "in-review" },
	{ id = 99, name = "Fazendo" },
}

local function set_labels(first: any?, second: any?)
	local initial = first or DEFAULT_LABELS
	set_project_route("/labels", if second ~= nil then pages(initial, second) else response(initial))
	local names: { [string]: string } = {}
	for _, label in initial do
		names[L(label.id)] = label.name
	end
	if second ~= nil then
		for _, label in second do
			names[L(label.id)] = label.name
		end
	end
	rest().label_names = names
end

local function launch(iids: { number }, opts: any?): any
	local ctx: any = {
		host = HOST,
		project = PROJECT_PATH,
		project_id = PROJECT_ID,
		launch_id = "deadbeefcafef00d",
		iids = iids,
	}
	if opts ~= nil then
		for k, v in opts do
			ctx[k] = v
		end
	end
	return ctx
end

local function queue_update_ok(after_write: any?)
	table.insert(gq().queue, function(reply: any, call: any)
		local widget = call.input.labelsWidget
		if widget ~= nil then
			local iid = call.identity.iid
			local current = rest().handlers[PROJECT_API .. "/issues/" .. iid]()
			local removed: { [string]: boolean } = {}
			for _, gid in widget.removeLabelIds do
				removed[rest().label_names[gid]] = true
			end
			local retained: { string } = {}
			for _, name in current.labels do
				if not removed[name] then
					table.insert(retained, name)
				end
			end
			for _, gid in widget.addLabelIds do
				table.insert(retained, rest().label_names[gid])
			end
			current.labels = retained
		end
		if after_write ~= nil then
			after_write()
		end
		reply(200, { data = { workItemUpdate = { errors = {}, workItem = call.identity } } })
	end)
end

local function prepare(labels: any?, namespace: any?): any
	reset_fakes()
	set_project(namespace)
	set_boards({ label_board() })
	set_labels()
	local issue = { iid = 11, state = "opened", labels = labels or { "backlog" } }
	set_issue(issue)
	return issue
end

local function apply(ctx: any?, iid: number?, mailbox: any?, project_ref: (string | number)?): any
	local issue = iid or 11
	local r: any = nil
	board_io.apply_board_transition(HOST, project_ref or PROJECT_ID, issue, mailbox or { issue }, ctx or launch({ 11 }), function(outcome)
		r = outcome
	end)
	return r
end

local function outcome(name: string, r: any, reason: string, written: boolean)
	expect(name, r ~= nil and r.reason == reason and r.written == written, "got " .. tostring(r and r.reason))
end

local function no_post(name: string)
	expect(name, #gq().calls == 0, "POSTs=" .. tostring(#gq().calls))
end

local function sent_label_change(dest: number, predecessor: number): boolean
	local call = gq().calls[1]
	local widget = if call ~= nil then call.input.labelsWidget else nil
	return #gq().calls == 1 and widget ~= nil and call.input.id == "gid://gitlab/WorkItem/501011"
		and #widget.addLabelIds == 1 and widget.addLabelIds[1] == L(dest)
		and #widget.removeLabelIds == 1 and widget.removeLabelIds[1] == L(predecessor)
		and call.input.statusWidget == nil
end

local function group_requested(): boolean
	for _, call in rest().calls do
		if string.sub(call.path, 1, 8) == "/groups/" then
			return true
		end
	end
	return false
end

prepare({ "backlog", "unrelated" })
queue_update_ok()
outcome("nested label without ID writes", apply(), "ok", true)
expect("only verified destination and predecessor IDs are sent", sent_label_change(20, 10))
local unauthorized_rest_write = false
for _, call in rest().calls do
	unauthorized_rest_write = unauthorized_rest_write or call.method ~= "GET"
end
expect("no REST fallback writes", not unauthorized_rest_write)

prepare()
set_labels({ { id = 10, name = "backlog" } })
outcome("Doing list without verified label identity is rejected", apply(), "unverified-destination", false)
no_post("unverified Doing label does not write")

for _, name in { "Not Ready", "Ready for production" } do
	prepare({ name })
	set_labels(DEFAULT_LABELS, { { id = 55, name = name } })
	set_boards({ { id = 1, lists = { label_list(101, name), label_list(103, "doing") } } })
	outcome(name .. " is an unknown current position, not Ready", apply(), "current-unknown", false)
	no_post(name .. " is never removed")
end

prepare()
set_labels(DEFAULT_LABELS, { { id = 55, name = "Progress report" } })
set_boards({ { id = 1, lists = { label_list(101, "backlog"), label_list(103, "Progress report") } } })
outcome("Progress report is not an exact Doing alias", apply(), "no-destination", false)
no_post("a non-Doing list receives no mutation")

prepare({ "backlog", "Awaiting acceptance" })
set_labels(DEFAULT_LABELS, { { id = 55, name = "Awaiting acceptance" } })
local manual_board = label_board()
table.insert(manual_board.lists, label_list(106, "Awaiting acceptance"))
set_boards({ manual_board })
outcome("a manual column in the destination workflow blocks labelled Backlog", apply(), "current-unknown", false)
no_post("a manual workflow label is not overwritten")

local function review_view(): any
	return { id = 2, lists = { label_list(201, "ready"), label_list(205, "in-review") } }
end

local function ready_to_doing(): any
	return { id = 1, lists = { label_list(102, "ready"), label_list(103, "doing") } }
end

prepare({ "ready", "in-review", "unrelated" })
set_boards({ ready_to_doing(), review_view() })
outcome("applicable view sharing Ready vetoes a move from its In review column", apply(), "current-done-or-later", false)
no_post("an overlapping view without Doing protects the current later state")

local review_issue = prepare({ "ready", "unrelated" })
set_boards({ ready_to_doing(), review_view() })
gq().on_identity = function() table.insert(review_issue.labels, "in-review") end
outcome("an overlapping view is rechecked between the decision and mutation", apply(), "diverged", false)
no_post("an In review move made during the identity read cannot be overwritten")

review_issue = prepare({ "ready", "unrelated" })
set_boards({ ready_to_doing(), review_view() })
queue_update_ok(function()
	review_issue.labels = { "doing", "in-review", "unrelated" }
	set_boards({ { id = 1, lists = { label_list(103, "doing") } }, review_view() })
end)
outcome("Doing plus In review on a view sharing the pre-write Ready ID diverges", apply(), "diverged", true)
expect("a divergent acknowledgement does not retry or roll back the write",
	sent_label_change(20, 11) and table.find(review_issue.labels, "unrelated") ~= nil)

prepare({ "ready", "unrelated" })
set_boards({ { id = 1, lists = { label_list(103, "doing") } }, review_view() })
outcome("Ready membership only in another view is not predecessor evidence", apply(), "predecessor-unknown", false)
no_post("another view cannot authorize a move from an unknown position")

local outside_review = prepare({ "ready", "in-review", "unrelated" })
local filtered_view = review_view()
filtered_view.labels = { { id = 55, name = "team-other" } }
set_labels(DEFAULT_LABELS, { { id = 55, name = "team-other" } })
set_boards({ ready_to_doing(), filtered_view })
queue_update_ok()
outcome("a view outside the issue's board filters does not veto Ready", apply(), "ok", true)
expect("the filtered view's later label is preserved",
	sent_label_change(20, 11) and table.find(outside_review.labels, "in-review") ~= nil)

for _, filter in { "assignee", "milestone", "iteration", "weight" } do
	for _, absent in { false, true } do
		local current = prepare({ "ready", "in-review", "unrelated" })
		local view = review_view()
		view[filter] = if filter == "weight" then 3 else { id = 7 }
		if absent then
			if filter == "assignee" then
				current.assignees = {}
			else
				current[filter] = tern.json.null
			end
			queue_update_ok()
		end
		set_boards({ ready_to_doing(), view })
		if absent then
			outcome("known absent " .. filter .. " proves the review view is out of scope", apply(), "ok", true)
			expect("out-of-scope " .. filter .. " view leaves the later label untouched",
				sent_label_change(20, 11) and table.find(current.labels, "in-review") ~= nil)
		else
			outcome("missing " .. filter .. " cannot hide a linked In review membership", apply(), "current-done-or-later", false)
			no_post("unresolved " .. filter .. " scope cannot override In review")
		end
	end
end

prepare({ "ready", "unrelated" })
local unresolved_view = review_view()
unresolved_view.weight = 3
set_labels({ { id = 11, name = "ready" }, { id = 20, name = "doing" } })
set_boards({ ready_to_doing(), unresolved_view })
outcome("unresolved scope cannot hide an unverified position on a linked view", apply(), "current-unknown", false)
no_post("an overlapping view with unknown scope and membership is not safe to ignore")

local function ready_filtered_view(): any
	local view = review_view()
	view.labels = { { id = 11, name = "ready" } }
	return view
end

local losing_ready = prepare({ "ready", "unrelated" })
set_boards({ ready_to_doing(), ready_filtered_view() })
queue_update_ok(function() table.insert(losing_ready.labels, "in-review") end)
outcome("a Ready-filtered view still detects In review after Ready is removed", apply(), "diverged", true)
expect("losing only the removed filter label reports divergence after exactly one POST",
	sent_label_change(20, 11) and table.find(losing_ready.labels, "unrelated") ~= nil)

local losing_two_filters = prepare({ "ready", "unrelated" })
losing_two_filters.assignees = { { id = 7 } }
local assigned_view = ready_filtered_view()
assigned_view.assignee = { id = 7 }
set_boards({ ready_to_doing(), assigned_view })
queue_update_ok(function()
	table.insert(losing_two_filters.labels, "in-review")
	losing_two_filters.assignees = {}
end)
outcome("a second verified filter loss keeps the Ready-filtered view out of scope", apply(), "ok", true)
expect("the transition does not rewrite labels of a view with a different proven filter mismatch",
	sent_label_change(20, 11) and table.find(losing_two_filters.labels, "in-review") ~= nil)

local scope_changed = prepare({ "ready", "unrelated" })
set_labels(DEFAULT_LABELS, { { id = 55, name = "team-other" } })
set_boards({ ready_to_doing(), ready_filtered_view() })
gq().on_identity = function()
	local view = review_view()
	view.labels = { { id = 55, name = "team-other" } }
	set_boards({ ready_to_doing(), view })
end
queue_update_ok(function()
	table.insert(scope_changed.labels, "in-review")
	set_boards({ ready_to_doing(), ready_filtered_view() })
end)
outcome("only the immediately pre-write scope can retain a Ready-filtered view", apply(), "ok", true)
expect("a view no longer applicable at the write gate cannot borrow the initial scope",
	sent_label_change(20, 11) and table.find(scope_changed.labels, "in-review") ~= nil)

for _, scenario in {
	{ name = "unoccupied", assignees = {}, writable = true },
	{ name = "occupied", assignees = { { id = 7 } }, writable = false },
	{ name = "unknown", assignees = nil, writable = false },
} do
	local current = prepare({ "ready", "unrelated" })
	current.assignees = scenario.assignees
	local board = label_board()
	table.insert(board.lists, { id = 106, list_type = "assignee", assignee = { id = 7 } })
	set_boards({ board })
	if scenario.writable then
		queue_update_ok()
	end
	outcome(scenario.name .. " assignee list respects fresh issue membership",
		apply(), if scenario.writable then "ok" else "current-unknown", scenario.writable)
	if scenario.writable then
		expect("an unoccupied assignee list allows the verified ID-only update",
			sent_label_change(20, 11) and table.find(current.labels, "unrelated") ~= nil)
	else
		no_post(scenario.name .. " assignee list cannot authorize a mutation")
	end
end

prepare({})
outcome("an arbitrary board does not prove unlabelled backlog membership", apply(), "predecessor-unknown", false)
no_post("empty labels do not authorize moving on the only board")
prepare({})
set_boards({
	{ id = 1, lists = { label_list(101, "ready") } },
	{ id = 2, lists = { label_list(203, "doing") } },
})
outcome("another board's Ready list does not prove backlog on the destination", apply(), "predecessor-unknown", false)
no_post("empty labels never bridge across workflow boards")

prepare()
set_boards({ { id = 1, project = { id = 502 }, lists = label_board().lists } })
local foreign_board = apply()
expect("a board explicitly owned by a different project is ignored",
	foreign_board ~= nil and not foreign_board.written and #gq().calls == 0)

prepare()
set_boards({ { id = 1, lists = {
	label_list(101, "backlog"),
	{ id = 103, label = { name = "doing", id = 999 } },
} } })
outcome("Doing list identity must agree with the verified label", apply(), "unverified-destination", false)
no_post("a contradictory nested label ID does not write")

prepare()
local default_scope = label_board()
-- An unconfigured filter may arrive as JSON null, rather than omitted.
local json_null = tern.json.null
default_scope.group = json_null
default_scope.labels = json_null
default_scope.assignee = json_null
default_scope.milestone = json_null
default_scope.iteration = json_null
default_scope.weight = json_null
default_scope.lists[1].status = json_null
set_boards({ default_scope })
queue_update_ok()
outcome("null board filters do not exclude a verified project issue", apply(), "ok", true)
expect("null filter fields preserve an exact ID-only board move", sent_label_change(20, 10))

local function prepare_filtered_issue(): (any, any)
	local current = prepare({ "backlog", "team-platform", "unrelated" })
	current.milestone = { id = 6 }
	current.assignees = { { id = 7 } }
	current.iteration = { id = 8 }
	current.weight = 3
	set_labels(DEFAULT_LABELS, {
		{ id = 55, name = "team-platform" },
		{ id = 56, name = "team-other" },
		{ id = 57, name = "In Progress" },
	})
	local scoped = label_board()
	scoped.labels = { { id = 55, name = "team-platform" } }
	scoped.milestone = { id = 6 }
	scoped.assignee = { id = 7 }
	scoped.iteration = { id = 8 }
	scoped.weight = 3
	set_boards({ scoped })
	return current, scoped
end

local filtered_issue, filtered_board = prepare_filtered_issue()
set_boards({ filtered_board, {
	id = 2, labels = { { id = 56, name = "team-other" } },
	lists = { label_list(201, "backlog"), label_list(203, "In Progress") },
} })
queue_update_ok()
outcome("matching all configured filters excludes another workflow", apply(), "ok", true)
expect("only the applicable board writes; filtered and unrelated labels remain",
	sent_label_change(20, 10) and table.find(filtered_issue.labels, "team-platform") ~= nil
		and table.find(filtered_issue.labels, "unrelated") ~= nil)

for _, filter in { "labels", "milestone", "assignees", "iteration", "weight" } do
	filtered_issue = prepare_filtered_issue()
	filtered_issue[filter] = if filter == "weight" then 0 else {}
	local excluded = apply()
	expect("the issue must satisfy the board's " .. filter .. " filter",
		excluded ~= nil and not excluded.written and #gq().calls == 0)
end

filtered_issue, filtered_board = prepare_filtered_issue()
filtered_board.labels = { { id = 10, name = "backlog" } }
outcome("removing the required filter label would leave the board", apply(), "board-filter-conflict", false)
no_post("the board's scope label is never removed")

filtered_issue = prepare_filtered_issue()
gq().on_identity = function() filtered_issue.assignees = { { id = 70 } } end
outcome("the mutation rechecks changed issue filter membership", apply(), "diverged", false)
no_post("a newly out-of-scope issue is not overwritten")

filtered_issue, filtered_board = prepare_filtered_issue()
gq().on_identity = function()
	set_boards({ {
		id = 2, labels = filtered_board.labels, lists = filtered_board.lists,
	} })
end
outcome("the same label IDs on a different board are not the same target", apply(), "diverged", false)
no_post("changed workflow identity does not authorize a mutation")

prepare()
set_labels(DEFAULT_LABELS, { { id = 120, name = "doing" } })
outcome("label name is not unique across pages", apply(), "ambiguous-label", false)
no_post("duplicate label name does not write")

prepare()
set_boards({ { id = 1, lists = {
	label_list(101, "backlog"),
	label_list(103, "doing"),
	label_list(104, "in-progress"),
} } })
set_labels(DEFAULT_LABELS, { { id = 21, name = "in-progress" } })
outcome("distinct Doing destinations are ambiguous", apply(), "ambiguous-destination", false)
no_post("ambiguous destination does not write")

prepare(nil, GROUP_NAMESPACE)
fake_state.pin_path = PROJECT_PATH
set_boards({ label_board() }, { { id = 9, group = GROUP, lists = {
	label_list(901, "backlog"), label_list(903, "Fazendo"),
} } })
queue_update_ok()
outcome("pin keeps project label transition eligible", apply(), "ok", true)
expect("pinned transition writes the project label only", sent_label_change(20, 10))
expect("path pin resolves and reads the permitted project path only",
	not group_requested() and rest().calls[1].path == PINNED_PROJECT_API)

prepare(nil, GROUP_NAMESPACE)
fake_state.pin_id = PROJECT_ID
queue_update_ok()
outcome("numeric pin accepts the matching GraphQL Project GID", apply(nil, nil, nil, PROJECT_PATH), "ok", true)
expect("numeric pin resolves and reads the permitted numeric project only", sent_label_change(20, 10)
	and rest().calls[1].path == PROJECT_API and rest().calls[2].path == PROJECT_API .. "/labels" and not group_requested())

prepare(nil, GROUP_NAMESPACE)
fake_state.pin_id = PROJECT_ID
local forged_path = "foreign/another"
rest().handlers["/projects/foreign%2Fanother"] = response({ id = PROJECT_ID, path_with_namespace = forged_path })
outcome("a pinned ID cannot bind a caller-claimed foreign path", apply(launch({ 11 }, { project = forged_path }), nil, nil, forged_path),
	"project-mismatch", false)
expect("a forged numeric-pin pair never queries the foreign project or GraphQL",
	#rest().calls == 1 and rest().calls[1].path == PROJECT_API and gq().identity == nil and #gq().calls == 0)

prepare(nil, GROUP_NAMESPACE)
fake_state.pin_path = PROJECT_PATH
fake_state.pin_id = PROJECT_ID
queue_update_ok()
outcome("both project pins permit the exact bound project pair", apply(), "ok", true)
expect("dual pin never reads group boards", sent_label_change(20, 10) and not group_requested())

prepare(nil, GROUP_NAMESPACE)
fake_state.pin_path = PROJECT_PATH
fake_state.pin_id = PROJECT_ID
set_project_route("", response({ id = 502, path_with_namespace = PROJECT_PATH }))
outcome("both project pins reject a contradictory REST project pair", apply(), "project-mismatch", false)
expect("contradictory dual pin never reaches GraphQL", #rest().calls == 1 and gq().identity == nil and #gq().calls == 0)

prepare(nil, GROUP_NAMESPACE)
set_boards({}, { { id = 9, name = "Group workflow", group = GROUP } })
rest().handlers[GROUP_BOARDS_API .. "/9/lists"] = pages({ label_list(901, "backlog") }, { label_list(903, "Fazendo") })
queue_update_ok()
outcome("own-namespace group board does not need project_ids", apply(), "ok", true)
expect("paged group lists bind labels from the project", sent_label_change(99, 10))

prepare(nil, GROUP_NAMESPACE)
set_boards({ label_board() }, { { id = 9, group = GROUP, labels = { { id = 99, name = "Fazendo" } }, lists = {
	label_list(901, "backlog"), label_list(903, "Fazendo"),
} } })
queue_update_ok()
outcome("a group board whose configured label is absent is not an applicable competitor", apply(), "ok", true)
expect("the group filter leaves the project destination unique", sent_label_change(20, 10))

prepare(nil, GROUP_NAMESPACE)
set_boards({ label_board() }, { { id = 9, group = { id = 7, name = "Other" }, lists = {
	label_list(901, "backlog"), label_list(903, "Fazendo"),
} } })
queue_update_ok()
local skipped_group = apply()
outcome("board claiming another group does not block project board", skipped_group, "ok", true)
expect("unverified group has a skip reason", skipped_group ~= nil and skipped_group.group_skip_reason == "group-board-unverified")

prepare(nil, { id = 8, path = "alice", full_path = "other/alice", kind = "group" })
queue_update_ok()
outcome("mismatched namespace is not applicable", apply(), "ok", true)
expect("mismatched namespace is not queried", not group_requested())

for _, label in { "done", "in-review" } do
	prepare({ label })
	outcome(label .. " on the issue is not overwritten", apply(), "current-done-or-later", false)
	no_post(label .. " blocks the mutation")
end

for _, status in { 200, 403 } do
	prepare()
	table.insert(gq().queue, function(reply: any)
		reply(status, { data = { workItemUpdate = { errors = { "Denied" } } } })
	end)
	outcome("mutation error " .. tostring(status), apply(), "write-failed", false)
	expect("mutation error is not retried " .. tostring(status), #gq().calls == 1)
end

local function prepare_status()
	prepare({})
	set_boards({ { id = 1, lists = { status_list(101, 2, "Ready"), status_list(103, 3, "Doing") } } })
end

local function status_response(vars: any, current: any, statuses: any, legacy: boolean, cursor: string?): any
	local feature = { status = { id = current } }
	local item: any = {
		id = "gid://gitlab/WorkItem/501011",
		iid = vars.iid,
		state = "OPEN",
		project = { id = "gid://gitlab/Project/501", fullPath = vars.fullPath },
	}
	if legacy then
		item.widgets = { { status = feature.status } }
	else
		item.features = { status = feature }
	end
	return { data = { namespace = {
		workItem = item,
		statuses = { nodes = statuses, pageInfo = { hasNextPage = cursor ~= nil, endCursor = cursor } },
	} } }
end

prepare_status()
outcome("unsupported status read has an explicit reason", apply(), "status-read-unavailable", false)
no_post("unsupported status does not write")

prepare_status()
gq().on_status = function(_op: string, vars: any, reply: any)
	reply(200, status_response(vars, 2, { { id = S(3) } }, false))
end
outcome("numeric current status is not a GID", apply(), "status-read-unavailable", false)
no_post("numeric current status does not write")

prepare_status()
gq().on_status = function(_op: string, vars: any, reply: any)
	reply(200, status_response(vars, S(2), { { id = S(2) } }, false))
end
outcome("valid current status cannot synthesize the destination", apply(), "unverified-destination", false)
no_post("unverified destination status does not write")

prepare_status()
local status_reads = 0
gq().on_status = function(_op: string, vars: any, reply: any)
	status_reads += 1
	if status_reads == 1 then
		reply(200, status_response(vars, S(2), { { id = S(2) }, { id = S(3) } }, false))
	else
		reply(200, { errors = { { message = "Status not available" } } })
	end
end
outcome("status lost during the freshness read has an explicit reason", apply(), "status-read-unavailable", false)
no_post("losing the status during freshness blocks the POST")

prepare_status()
set_boards({ { id = 1, lists = {
	status_list(100, 1, "Backlog"), status_list(101, 2, "Ready"), status_list(103, 3, "Doing"),
} } })
local changed_status = S(1)
gq().on_identity = function() changed_status = S(2) end
gq().on_status = function(_op: string, vars: any, reply: any)
	reply(200, status_response(vars, changed_status, { { id = S(1) }, { id = S(2) }, { id = S(3) } }, false))
end
outcome("a different valid status predecessor is a changed position even with the same Doing target", apply(), "diverged", false)
no_post("the same status write payload cannot authorize a changed predecessor")

for _, legacy in { false, true } do
	prepare_status()
	local current = S(2)
	gq().on_status = function(op: string, vars: any, reply: any)
		if legacy and op == "workItemStatus" then
			reply(200, { errors = { { extensions = { code = "undefinedField", typeName = "WorkItemFeatures", fieldName = "status" } } } })
		elseif legacy then
			reply(200, status_response(vars, current, { { id = S(2) }, { id = S(3, "Custom") } }, true))
		elseif vars.after == nil then
			reply(200, status_response(vars, current, { { id = S(2) } }, false, "more-statuses"))
		else
			reply(200, status_response(vars, current, { { id = S(3, "Custom") } }, false))
		end
	end
	queue_update_ok(function() current = S(3, "Custom") end)
	local source = if legacy then "widgets" else "features with paged catalog"
	outcome(source .. " binds verified status IDs", apply(), "ok", true)
	local call = gq().calls[1]
	expect(source .. " updates only the verified status GID", #gq().calls == 1 and call.input.labelsWidget == nil
		and call.input.statusWidget ~= nil and call.input.statusWidget.status == S(3, "Custom"))
end

local issue: any
for _, labels in { { "done" }, { "doing", "done" }, { "doing", "Awaiting acceptance" } } do
	issue = prepare()
	local board = label_board()
	table.insert(board.lists, label_list(106, "Awaiting acceptance"))
	set_boards({ board })
	set_labels(DEFAULT_LABELS, { { id = 55, name = "Awaiting acceptance" } })
	queue_update_ok(function() issue.labels = labels end)
	outcome("acknowledged write diverges with " .. table.concat(labels, " + "), apply(), "diverged", true)
	expect("divergence has no rollback or retry for " .. table.concat(labels, " + "), #gq().calls == 1)
end

filtered_issue = prepare_filtered_issue()
queue_update_ok(function() filtered_issue.milestone = { id = 99 } end)
outcome("Doing after acknowledged write outside the board filter is divergent", apply(), "diverged", true)
expect("filter divergence has no rollback or retry", #gq().calls == 1)

prepare()
outcome("IID outside subset rejected", apply(nil, 99), "not-in-subset", false)
outcome("empty mailbox rejected", apply(nil, nil, {}), "mailbox-empty", false)
outcome("IID not in mailbox rejected", apply(nil, nil, { 12 }), "not-in-mailbox", false)
expect("rejected mailbox never reads or writes", #rest().calls == 0 and #gq().calls == 0)

prepare()
set_project_route("/boards", pages({ { id = 1, lists = {} } }, { { id = 2, name = "Project workflow" } }))
set_project_route("/boards/2/lists", pages({ label_list(201, "backlog") }, { label_list(203, "doing") }))
set_labels({ { id = 10, name = "backlog" } }, { { id = 20, name = "doing" } })
queue_update_ok()
outcome("all board, list, and label pages are used", apply(), "ok", true)
expect("later pages supply the only verified destination", sent_label_change(20, 10))

for _, cursor_kind in { "loop", "budget" } do
	prepare()
	set_boards({ { id = 1, name = "Project workflow" } })
	set_project_route("/boards/1/lists", function(req: any)
		local page = req.opts.query.page
		return if page == 1 then label_board().lists else {}, if cursor_kind == "loop" then "2" else tostring(page + 1)
	end)
	outcome("incomplete list page walk " .. cursor_kind, apply(), "read-incomplete", false)
	no_post("cannot write from partial list pages " .. cursor_kind)
end

prepare()
outcome("inactive launch blocks a mutation", apply(launch({ 11 }, { is_live = function() return false end })), "launch-not-live", false)
no_post("inactive launch does not POST")

prepare()
local live = true
gq().on_identity = function() live = false end
outcome("launch revoked during GraphQL identity read", apply(launch({ 11 }, { is_live = function() return live end })), "launch-not-live", false)
no_post("GraphQL identity callback cannot POST for revoked launch")

prepare()
gq().on_identity = function(identity: any) identity.id = "gid://gitlab/WorkItem/501012" end
outcome("changed WorkItem GID is rejected before mutation", apply(), "identity-mismatch", false)
no_post("same path and IID but different WorkItem identity does not POST")

prepare()
gq().on_identity = function(identity: any) identity.project.id = "gid://gitlab/Project/502" end
outcome("contradictory Project GID is rejected before mutation", apply(), "identity-mismatch", false)
no_post("matching project path with a different Project GID does not POST")

issue = prepare()
gq().on_identity = function() issue.labels = { "backlog", "done" } end
outcome("later column reached during identity read is not overwritten", apply(), "diverged", false)
no_post("post-identity freshness check blocks the transition")

issue = prepare()
queue_update_ok()
outcome("first launch attempts the transition", apply(), "ok", true)
issue.labels = { "backlog" }
outcome("same launch and IID cannot attempt again", apply(), "already-attempted", false)
queue_update_ok()
outcome("new launch can attempt the same selection", apply(launch({ 11 }, { launch_id = "deadbeefcafef00e" })), "ok", true)
expect("exactly one POST in each launch", #gq().calls == 2)

-- Exercise the actual host start acknowledgement, polling and teardown
-- with concrete mailbox files and observable GraphQL attempts.
local sdk = require("./lib/host_fixture_sdk")
local finish_take = require("./host_for_mailbox")
local origin_pane = 91
local mailbox_dir = tostring(tern.plugin.data) .. "/swarm"
tern.fs.mkdir(mailbox_dir, true)

local function prepare_host_launch(id: string, toast: any?)
	reset_fakes()
	set_project()
	set_boards({ label_board() }, {})
	for _, iid in { 11, 12, 13, 99 } do
		set_issue({ iid = iid, state = "opened", labels = { "backlog" } })
	end
	set_labels()
	finish_take({
		id = id,
		launch_id = id,
		origin_pane = origin_pane,
		host = HOST,
		project_path = PROJECT_PATH,
		project_id = PROJECT_ID,
		iids = { 11, 12, 13, 99 },
		swarm_eligible = { 11, 12, 13 },
		swarm_verify_only = { 99 },
		swarm_triaged = true,
		swarm_base = "origin/dev",
		swarm_default = "main",
		exec_mode = "swarm",
		omp_agent = true,
		closed = true,
	}, toast)
	return mailbox_dir .. "/" .. id .. ".mailbox.json"
end

local function acknowledge(id: string, pane: number, kind: string?)
	sdk.emit("message", { data = { type = kind or "agent_started", id = id, pane = pane } })
end

-- The draw file, wrong-pane acknowledgements, and ineligible iids
-- are not authority. Valid admitted requests survive ordinary polling.
local poll_id = "deadbeef0001"
local poll_path = prepare_host_launch(poll_id)
tern.fs.write(mailbox_dir .. "/" .. poll_id .. ".json", '{"ended":true,"nodes":[{"issues":[11],"stage":"implement"}]}')
tern.fs.write(poll_path, '{"v":1,"iids":[11]}')
acknowledge(poll_id, origin_pane + 1)
sdk.tick()
expect("host wrong-origin ack cannot start board work", #rest().calls == 0)
tern.fs.remove(poll_path)
acknowledge(poll_id, origin_pane)
sdk.tick()
expect("host ignores draw state without a mailbox", #rest().calls == 0)
tern.fs.write(poll_path, '{"v":1,"iids":[11,99],"terminal":true}')
sdk.tick()
expect("host rejects the entire mixed eligible/verify-only mailbox", #rest().calls == 0)
tern.fs.write(poll_path, '{"v":1,"iids":[11]}')
sdk.tick()
local polled = gq().calls[1]
expect("host poll attempts the fixed update for a confirmed iid",
	polled ~= nil and polled.op == "workItemUpdate"
		and polled.identity.project.fullPath == PROJECT_PATH and tonumber(polled.identity.iid) == 11)
local after_first = #rest().calls
tern.fs.write(poll_path, '{"iids":[11],"v":1}')
sdk.tick()
expect("host does not retry an iid after a failed update", #rest().calls == after_first and #gq().calls == 1)
sdk.emit("pane_exited", { pane = origin_pane })
local closed_detached = not sdk.has_timer()
tern.fs.write(poll_path, '{"v":1,"iids":[11,12]}')
sdk.tick()
expect("host detaches polling on origin close", closed_detached and #gq().calls == 1)

-- An exactly 4 KiB valid record may be consumed; the same valid prefix
-- with one extra byte must not pass even if a reader truncates it.
local size_id = "deadbeef0002"
local size_path = prepare_host_launch(size_id)
local raw = '{"v":1,"iids":[11]}'
local boundary = raw .. string.rep(" ", 4096 - #raw)
acknowledge(size_id, origin_pane)
tern.fs.write(size_path, boundary .. " ")
sdk.tick()
expect("host rejects a 4097-byte mailbox with a valid 4096-byte prefix", #rest().calls == 0)
tern.fs.write(size_path, '{"v":1,"iids":[11')
sdk.tick()
expect("host rejects incomplete mailbox JSON", #rest().calls == 0)
tern.fs.write(size_path, boundary)
sdk.tick()
expect("host accepts the exact 4 KiB boundary", #gq().calls == 1)
sdk.emit("pane_exited", { pane = origin_pane })

-- Terminal snapshots include the already-consumed set. Wait for an
-- asynchronous attempt before starting the next, then delete the snapshot.
local drain_id = "deadbeef0003"
local drain_path = prepare_host_launch(drain_id)
acknowledge(drain_id, origin_pane)
tern.fs.write(drain_path, '{"v":1,"iids":[11]}')
sdk.tick()
local release: any
table.insert(gq().queue, function(cb) release = cb end)
tern.fs.write(drain_path, '{"v":1,"iids":[11,12,13],"terminal":true}')
sdk.tick()
expect("host drains first pending terminal iid, not the consumed iid",
	#gq().calls == 2 and tonumber(gq().calls[2].identity.iid) == 12 and release ~= nil)
if release ~= nil then
	release(403, {})
end
sdk.tick()
expect("host drains remaining terminal iid before removing mailbox",
	#gq().calls == 3 and tonumber(gq().calls[3].identity.iid) == 13 and not tern.fs.exists(drain_path))
expect("host terminal drain detaches its timer", not sdk.has_timer())
sdk.emit("pane_exited", { pane = origin_pane })

local early_end_id = "deadbeef0010"
local early_end_path = prepare_host_launch(early_end_id)
acknowledge(early_end_id, origin_pane)
tern.fs.write(early_end_path, '{"v":1,"iids":[],"terminal":true}')
sdk.tick()
expect("host consumes a close-only terminal without network or retained timer",
	#rest().calls == 0 and #gq().calls == 0 and not sdk.has_timer() and not tern.fs.exists(early_end_path))
sdk.emit("pane_exited", { pane = origin_pane })

-- Authority may change after an acknowledgement or between terminal
-- entries. Resolving a different project must not bypass the launch pin.
local pin_id = "deadbeef0006"
local pin_path = prepare_host_launch(pin_id)
acknowledge(pin_id, origin_pane)
table.insert(gq().queue, function(reply)
	fake_state.pin_id = PROJECT_ID + 1
	reply(403, {})
end)
tern.fs.write(pin_path, '{"v":1,"iids":[11,12],"terminal":true}')
sdk.tick()
expect("host rechecks current pin before each pending terminal iid",
	#gq().calls == 1 and tonumber(gq().calls[1].identity.iid) == 11 and not tern.fs.exists(pin_path))
sdk.emit("pane_exited", { pane = origin_pane })

-- Closing during the last freshness read revokes the in-flight attempt
-- before it can send the GraphQL mutation or advance the drain.
local closing_id = "deadbeef0008"
local closing_path = prepare_host_launch(closing_id)
local reads = 0
set_project_route("/issues/11", function()
	reads += 1
	if reads == 2 then
		sdk.emit("pane_exited", { pane = origin_pane })
	end
	return { id = 501011, iid = 11, project_id = PROJECT_ID, state = "opened", labels = { "backlog" } }
end)
acknowledge(closing_id, origin_pane)
tern.fs.write(closing_path, '{"v":1,"iids":[11,12],"terminal":true}')
sdk.tick()
expect("host revokes the in-flight board operation on origin close",
	reads == 2 and #gq().calls == 0 and not sdk.has_timer())

-- A conflict is a no-write with origin feedback, not a silent arbitrary choice.
local ambiguity_id = "deadbeef0009"
local feedback: string?
local ambiguity_path = prepare_host_launch(ambiguity_id, function(_cx, _level, _title, detail)
	feedback = detail
end)
set_boards({ label_board(), { id = 2, lists = { label_list(201, "backlog"), label_list(203, "In Progress") } } })
set_labels(DEFAULT_LABELS, { { id = 21, name = "In Progress" } })
acknowledge(ambiguity_id, origin_pane)
tern.fs.write(ambiguity_path, raw)
sdk.tick()
expect("host reports ambiguous Doing destinations without a write",
	#gq().calls == 0 and feedback ~= nil and string.find(feedback, "#11", 1, true) ~= nil)
sdk.emit("pane_exited", { pane = origin_pane })

local outcomes_id = "deadbeef0013"
local per_issue_feedback: { string } = {}
local function record_feedback(_cx: any, _level: string, _title: string, detail: string)
	table.insert(per_issue_feedback, detail)
end
local outcomes_path = prepare_host_launch(outcomes_id, record_feedback)
set_project_route("/issues/11", function() return nil, "UNTRUSTED server error" end)
set_issue({ iid = 12, state = "opened", labels = { "UNTRUSTED label" } })
acknowledge(outcomes_id, origin_pane)
tern.fs.write(outcomes_path, '{"v":1,"iids":[11,12]}')
sdk.tick()
tern.fs.write(outcomes_path, '{"iids":[11,12],"v":1,"terminal":true}')
sdk.tick()
expect("host reports a read failure and a skipped predecessor to the origin once per issue without API text",
	#gq().calls == 0 and #per_issue_feedback == 2
		and string.find(per_issue_feedback[1], "#11", 1, true) ~= nil
		and string.find(per_issue_feedback[2], "#12", 1, true) ~= nil
		and not string.find(table.concat(per_issue_feedback), "UNTRUSTED", 1, true))
sdk.emit("pane_exited", { pane = origin_pane })

local unavailable_id = "deadbeef0014"
table.clear(per_issue_feedback)
local unavailable_path = prepare_host_launch(unavailable_id, record_feedback)
set_boards({ { id = 1, lists = { status_list(101, 2, "Ready"), status_list(103, 3, "Doing") } } })
acknowledge(unavailable_id, origin_pane)
tern.fs.write(unavailable_path, raw)
sdk.tick()
expect("host reports unavailable status mapping as a per-issue no-write",
	#gq().calls == 0 and #per_issue_feedback == 1
		and string.find(per_issue_feedback[1], "#11", 1, true) ~= nil
		and string.find(string.lower(per_issue_feedback[1]), "status", 1, true) ~= nil)
sdk.emit("pane_exited", { pane = origin_pane })

-- A failed launch never polls; TTL expiration also prevents late writes.
local failed_id = "deadbeef0004"
local failed_path = prepare_host_launch(failed_id)
acknowledge(failed_id, origin_pane, "agent_start_failed")
acknowledge(failed_id, origin_pane)
tern.fs.write(failed_path, raw)
sdk.tick()
expect("host never polls after agent start failed", #rest().calls == 0 and not sdk.has_timer())
sdk.emit("pane_exited", { pane = origin_pane })

local stale_id = "deadbeef0005"
local stale_path = prepare_host_launch(stale_id)
sdk.tick(300001)
acknowledge(stale_id, origin_pane)
tern.fs.write(stale_path, raw)
sdk.tick()
expect("host rejects an acknowledgement after the handoff expires", #rest().calls == 0 and not sdk.has_timer())
sdk.emit("pane_exited", { pane = origin_pane })

-- A real investigation may outlive the 5-minute take/start handshake.
local active_id = "deadbeef0011"
local active_path = prepare_host_launch(active_id)
acknowledge(active_id, origin_pane)
tern.fs.write(active_path, raw)
sdk.tick(300001)
tern.fs.write(active_path, '{"v":1,"iids":[11],"terminal":true}')
sdk.tick()
expect("host applies a first implement after five minutes exactly once and drains the terminal",
	#gq().calls == 1 and tonumber(gq().calls[1].identity.iid) == 11 and not sdk.has_timer() and not tern.fs.exists(active_path))
sdk.emit("pane_exited", { pane = origin_pane })

-- The bounded run lease starts at confirmation, not at the earlier take.
local expired_id = "deadbeef0012"
local expired_path = prepare_host_launch(expired_id)
sdk.tick(60000)
acknowledge(expired_id, origin_pane)
tern.fs.write(expired_path, raw)
sdk.tick(6 * 60 * 60 * 1000 - 1000)
expect("host permits a start just before the confirmed run lease ends", #gq().calls == 1)
local requests_before_expiry = #rest().calls
tern.fs.write(expired_path, '{"v":1,"iids":[11,12]}')
sdk.tick(1000)
expect("host expires before a new mailbox entry can write",
	#rest().calls == requests_before_expiry and #gq().calls == 1 and not sdk.has_timer())
sdk.emit("pane_exited", { pane = origin_pane })

local unload_id = "deadbeef0007"
local unload_path = prepare_host_launch(unload_id)
acknowledge(unload_id, origin_pane)
sdk.emit("unload")
local unload_detached = not sdk.has_timer()
tern.fs.write(unload_path, raw)
sdk.tick()
expect("host unload detaches its poller", unload_detached and #rest().calls == 0)

local report = tern.getenv("BOARD_IO_REPORT") or "/tmp/board-io-report"
tern.fs.mkdir(report, true)
tern.fs.write(report .. "/report.txt", table.concat(lines, "\n") .. "\n")
tern.fs.write(report .. "/done.txt", tostring(fails))

tern.block.define("check", {
	init = function(_cx, _args, _saved)
		return {}
	end,
	view = function(_state, _cx)
		return { main = { type = "box", children = {} } }
	end,
})
