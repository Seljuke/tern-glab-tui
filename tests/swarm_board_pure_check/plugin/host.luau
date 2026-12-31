--!strict
-- Pure swarm_board reducer fixtures (no network, no tern calls in lib).
-- Position is derived from the fresh host read (fresh.labels / fresh.status_gid),
-- never from a fixture-assumed position.

local swarm_board = require("./lib/swarm_board")

local function report_dir(): string
	local env = tern.getenv("SWARM_BOARD_PURE_REPORT")
	if type(env) == "string" and env ~= "" and string.sub(env, 1, 1) == "/" then
		return env
	end
	return "/tmp/swarm-board-pure-report"
end

local REPORT = report_dir()
local fails = 0
local lines: { string } = {}

local function ok(name: string, cond: boolean, detail: string?)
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

local function lst(id: string, name: string, role: string, kind: string, label_id: string?, status_gid: string?): any
	local o: { [string]: any } = { id = id, name = name, role = role, kind = kind }
	if label_id ~= nil then
		o.label_id = label_id
	end
	if status_gid ~= nil then
		o.status_gid = status_gid
	end
	return o
end

local function board(id: number, scope: string, workflow_id: string, lists: { any }, applicable: boolean?): any
	return { id = id, scope = scope, workflow_id = workflow_id, lists = lists, applicable = applicable ~= false }
end

local function input(pin_active: boolean, project_boards: { any }, group_boards: { any }, fresh: any): any
	return {
		pin_active = pin_active,
		project_boards = project_boards,
		group_boards = group_boards,
		fresh = fresh,
	}
end

local function fresh(labels: { string }, opts: any?): any
	local members: { [string]: boolean } = {}
	for _, gid in labels do
		members[gid] = true
	end
	local o: { [string]: any } = { labels = members, state = "opened" }
	if opts ~= nil then
		if opts.status_gid ~= nil then
			o.status_gid = opts.status_gid
		end
		if opts.state ~= nil then
			o.state = opts.state
		end
		if opts.unlabelled_backlog ~= nil then
			o.unlabelled_backlog = opts.unlabelled_backlog
		end
	end
	return o
end

local function is_write(r: any): boolean
	return type(r) == "table" and r.action == "write" and type(r.write) == "table"
end

local function is_skip(r: any): boolean
	return type(r) == "table" and r.action == "skip" and type(r.reason) == "string"
end

local function desc(r: any): string
	if type(r) ~= "table" then
		return tostring(r)
	end
	return tostring(r.action) .. "/" .. tostring(r.reason)
end

local function has(list: any, v: string): boolean
	if type(list) ~= "table" then
		return false
	end
	for _, x in list do
		if x == v then
			return true
		end
	end
	return false
end

-- Exact set equality (order-insensitive, duplicates rejected by length).
local function set_eq(list: any, expected: { string }): boolean
	if type(list) ~= "table" or #list ~= #expected then
		return false
	end
	for _, v in expected do
		if not has(list, v) then
			return false
		end
	end
	return true
end

local a_boards = {
	board(1, "project", "wf1", {
		lst("b1", "Backlog", "backlog", "label", L(10), nil),
		lst("d1", "Doing", "doing", "label", L(20), nil),
		lst("x1", "Done", "done", "label", L(30), nil),
	}),
}

-- (a) Ready -> Doing, scoped IDs, unrelated labels preserved (exact sets)
local ready_boards = {
	board(1, "project", "wf1", {
		lst("b1", "Backlog", "backlog", "label", L(10), nil),
		lst("r1", "Ready", "ready", "label", L(11), nil),
		lst("d1", "Doing", "doing", "label", L(20), nil),
		lst("x1", "Done", "done", "label", L(30), nil),
	}),
}
local ready = swarm_board.decide(input(false, ready_boards, {}, fresh({ L(11), L(42), L(43) })))
ok("a ready->doing write", is_write(ready), "got " .. desc(ready))
ok("a add exactly dest", is_write(ready) and set_eq(ready.write.addLabelIds, { L(20) }))
ok("a remove exactly predecessor", is_write(ready) and set_eq(ready.write.removeLabelIds, { L(11) }))
ok("a no status write", is_write(ready) and ready.write.status == nil)
ok("a reason ok", is_write(ready) and ready.reason == "ok")

-- backlog predecessor also works, unrelated untouched
local a = swarm_board.decide(input(false, a_boards, {}, fresh({ L(10), L(99) })))
ok("backlog->doing write", is_write(a), "got " .. desc(a))
ok("backlog add/remove exact", is_write(a) and set_eq(a.write.addLabelIds, { L(20) }) and set_eq(a.write.removeLabelIds, { L(10) }))

-- (b) already Doing => skip no-mutation
local already = swarm_board.decide(input(false, a_boards, {}, fresh({ L(20), L(99) })))
ok("b already doing skip", is_skip(already) and already.reason == "already-destination", "got " .. desc(already))
local already_pred = swarm_board.decide(input(false, a_boards, {}, fresh({ L(10), L(20) })))
ok("b doing plus an old predecessor is not a verified destination", is_skip(already_pred) and already_pred.reason == "predecessor-conflict", "got " .. desc(already_pred))
local already_done = swarm_board.decide(input(false, a_boards, {}, fresh({ L(20), L(30) })))
ok("b doing plus Done is later state, not a verified destination", is_skip(already_done) and already_done.reason == "current-done-or-later", "got " .. desc(already_done))

-- (c) Done / review / manual-later (via fresh membership) => skip
local done = swarm_board.decide(input(false, a_boards, {}, fresh({ L(30) })))
ok("c Done present skip", is_skip(done) and done.reason == "current-done-or-later", "got " .. desc(done))
local review_boards = {
	board(1, "project", "wf1", {
		lst("b1", "Backlog", "backlog", "label", L(10), nil),
		lst("rv1", "In Review", "review", "label", L(31), nil),
		lst("d1", "Doing", "doing", "label", L(20), nil),
	}),
}
local review = swarm_board.decide(input(false, review_boards, {}, fresh({ L(31) })))
ok("c review present skip", is_skip(review) and review.reason == "current-done-or-later", "got " .. desc(review))
local manual_boards = {
	board(1, "project", "wf1", {
		lst("b1", "Backlog", "backlog", "label", L(10), nil),
		lst("m1", "Manual later", "manual_later", "label", L(32), nil),
		lst("d1", "Doing", "doing", "label", L(20), nil),
	}),
}
local manual = swarm_board.decide(input(false, manual_boards, {}, fresh({ L(32) })))
ok("c manual-later present skip", is_skip(manual) and manual.reason == "current-done-or-later", "got " .. desc(manual))
local unknown_boards = {
	board(1, "project", "wf1", {
		lst("b1", "Backlog", "backlog", "label", L(10), nil),
		lst("m1", "Awaiting acceptance", "unknown", "label", L(32), nil),
		lst("d1", "Doing", "doing", "label", L(20), nil),
	}),
}
for _, known in { L(10), L(20) } do
	local unknown = swarm_board.decide(input(false, unknown_boards, {}, fresh({ known, L(32) })))
	ok("unknown workflow membership blocks backlog or Doing " .. known,
		is_skip(unknown) and unknown.reason == "current-unknown", "got " .. desc(unknown))
end
local unrelated_workflow = board(2, "project", "inventory", {
	lst("m2", "Done", "done", "label", L(32), nil),
})
local unrelated = swarm_board.decide(input(false, { a_boards[1], unrelated_workflow }, {}, fresh({ L(10), L(32) })))
ok("an unrelated workflow's label is preserved, not interpreted as this workflow's Done",
	is_write(unrelated) and set_eq(unrelated.write.removeLabelIds, { L(10) }), "got " .. desc(unrelated))

local review_view = board(2, "project", "review-view", {
	lst("r2", "Ready", "ready", "label", L(11), nil),
	lst("v2", "In Review", "review", "label", L(31), nil),
})
local overlapping = swarm_board.decide(input(false, { ready_boards[1], review_view }, {}, fresh({ L(11), L(31) })))
ok("an applicable view sharing the verified Ready position can veto a later state",
	is_skip(overlapping) and overlapping.reason == "current-done-or-later", "got " .. desc(overlapping))

local after_write = input(false, {
	board(1, "project", "wf1", { lst("d1", "Doing", "doing", "label", L(20), nil) }), review_view,
}, {}, fresh({ L(20), L(31) }))
after_write.previous_transition = { destination = L(20), workflow_id = "wf1", predecessor = L(11) }
local overlapped_after = swarm_board.decide(after_write)
ok("the former Ready position keeps a later view relevant for post-write verification",
	is_skip(overlapped_after) and overlapped_after.reason == "current-done-or-later", "got " .. desc(overlapped_after))

local pending_scope = table.clone(review_view)
pending_scope.applicable = nil
local unknown_scope = swarm_board.decide(input(false, { ready_boards[1], pending_scope }, {}, fresh({ L(11), L(31) })))
ok("unverified scope does not hide later membership on an overlapping view",
	is_skip(unknown_scope) and unknown_scope.reason == "current-done-or-later", "got " .. desc(unknown_scope))

local retained_scope = table.clone(review_view)
retained_scope.applicable = false
retained_scope.retained_for_conflicts = true
local retained_input = input(false, { after_write.project_boards[1], retained_scope }, {}, fresh({ L(20), L(31) }))
retained_input.previous_transition = after_write.previous_transition
local retained = swarm_board.decide(retained_input)
ok("a verified pre-write view remains a conflict check after losing just the removed filter",
	is_skip(retained) and retained.reason == "current-done-or-later", "got " .. desc(retained))
local status_beyond = swarm_board.decide(input(false, {
	board(1, "project", "wf1", {
		lst("b1", "Backlog", "backlog", "status", nil, S(1)),
		lst("d1", "Doing", "doing", "status", nil, S(3)),
		lst("x1", "Done", "done", "status", nil, S(9)),
	}),
}, {}, fresh({}, { status_gid = S(9) })))
ok("c status beyond doing skip", is_skip(status_beyond) and status_beyond.reason == "current-done-or-later", "got " .. desc(status_beyond))

-- (d) closed issue => skip
local closed = swarm_board.decide(input(false, a_boards, {}, fresh({ L(10) }, { state = "closed" })))
ok("d closed skip", is_skip(closed) and closed.reason == "issue-closed", "got " .. desc(closed))
local opened = swarm_board.decide(input(false, a_boards, {}, fresh({ L(10) }, { state = "opened" })))
ok("d opened writes", is_write(opened), "got " .. desc(opened))

-- (e) same label GID across two workflows => ambiguous; same workflow => single write
local wf2 = {
	board(2, "project", "wf2", {
		lst("b2", "Backlog", "backlog", "label", L(10), nil),
		lst("d2", "Doing", "doing", "label", L(20), nil),
	}),
}
local cross_input = input(false, { a_boards[1], wf2[1] }, {}, fresh({ L(10) }))
local cross = swarm_board.decide(cross_input)
ok("e same gid different workflows ambiguous", is_skip(cross) and cross.reason == "ambiguous-destination", "got " .. desc(cross))
local same_wf = {
	board(2, "project", "wf1", {
		lst("b2", "Backlog", "backlog", "label", L(10), nil),
		lst("d2", "Doing", "doing", "label", L(20), nil),
	}),
}
local same = swarm_board.decide(input(false, { a_boards[1], same_wf[1] }, {}, fresh({ L(10) })))
ok("e same gid same workflow single write", is_write(same) and set_eq(same.write.addLabelIds, { L(20) }) and set_eq(same.write.removeLabelIds, { L(10) }), "got " .. desc(same))

-- two distinct Doing destinations => skip (different GIDs)
local two = swarm_board.decide(input(false, {
	board(1, "project", "wf1", {
		lst("b1", "Backlog", "backlog", "label", L(10), nil),
		lst("d1", "Doing", "doing", "label", L(20), nil),
		lst("d2", "In Progress", "doing", "label", L(21), nil),
	}),
}, {}, fresh({ L(10) })))
ok("two distinct doing skip", is_skip(two) and two.reason == "ambiguous-destination", "got " .. desc(two))

-- (f) status-backed: verified fresh.status_gid predecessor => write; unverified/mismatched => skip
local s_boards = {
	board(1, "project", "wf1", {
		lst("b1", "Backlog", "backlog", "status", nil, S(1)),
		lst("r1", "Ready", "ready", "status", nil, S(2)),
		lst("d1", "Fazendo", "doing", "status", nil, S(3)),
	}),
}
local s_ok = swarm_board.decide(input(false, s_boards, {}, fresh({}, { status_gid = S(2) })))
ok("f status verified predecessor writes", is_write(s_ok) and s_ok.write.status == S(3) and s_ok.write.addLabelIds == nil and s_ok.write.removeLabelIds == nil, "got " .. desc(s_ok))
local s_bad = swarm_board.decide(input(false, s_boards, {}, fresh({}, { status_gid = "123" })))
ok("f status unverified fresh gid skip", is_skip(s_bad) and s_bad.reason == "unverified-destination", "got " .. desc(s_bad))
local s_mismatch = swarm_board.decide(input(false, s_boards, {}, fresh({}, { status_gid = S(9) })))
ok("f status mismatched fresh gid skip", is_skip(s_mismatch) and s_mismatch.reason == "predecessor-unknown", "got " .. desc(s_mismatch))
local s_already = swarm_board.decide(input(false, s_boards, {}, fresh({}, { status_gid = S(3) })))
ok("f status already doing skip", is_skip(s_already) and s_already.reason == "already-destination", "got " .. desc(s_already))

-- status destination without verified ID => skip
local e = swarm_board.decide(input(false, {
	board(1, "project", "wf1", {
		lst("b1", "Backlog", "backlog", "status", nil, S(1)),
		lst("d1", "Doing", "doing", "status", nil, "123"),
	}),
}, {}, fresh({}, { status_gid = S(1) })))
ok("status dest unverified id skip", is_skip(e) and e.reason == "unverified-destination", "got " .. desc(e))
local e2 = swarm_board.decide(input(false, {
	board(1, "project", "wf1", {
		lst("b1", "Backlog", "backlog", "status", nil, S(1)),
		lst("d1", "Doing", "doing", "status", nil, nil),
	}),
}, {}, fresh({}, { status_gid = S(1) })))
ok("status dest missing id skip", is_skip(e2) and e2.reason == "unverified-destination", "got " .. desc(e2))

-- label destination with unverified label id => skip
local bad_label_dest = swarm_board.decide(input(false, {
	board(1, "project", "wf1", {
		lst("b1", "Backlog", "backlog", "label", L(10), nil),
		lst("d1", "Doing", "doing", "label", "20", nil),
	}),
}, {}, fresh({ L(10) })))
ok("label dest unverified id skip", is_skip(bad_label_dest) and bad_label_dest.reason == "unverified-destination", "got " .. desc(bad_label_dest))

-- predecessor membership: label not in fresh.labels => no write
local not_member = swarm_board.decide(input(false, a_boards, {}, fresh({ L(99) })))
ok("predecessor not in fresh labels skip", is_skip(not_member) and not_member.reason == "predecessor-unknown", "got " .. desc(not_member))
-- multiple predecessor states => skip
local multi_pred = swarm_board.decide(input(false, ready_boards, {}, fresh({ L(10), L(11) })))
ok("multiple predecessors skip", is_skip(multi_pred) and multi_pred.reason == "predecessor-conflict", "got " .. desc(multi_pred))

-- (g) A global claim does not establish backlog on the target workflow.
local f = swarm_board.decide(input(false, a_boards, {}, fresh({}, { unlabelled_backlog = true })))
ok("g unscoped unlabelled backlog claim cannot authorize a move", is_skip(f) and f.reason == "predecessor-unknown", "got " .. desc(f))
local f_no = swarm_board.decide(input(false, a_boards, {}, fresh({})))
ok("g empty fresh without backlog attestation skip", is_skip(f_no) and f_no.reason == "predecessor-unknown", "got " .. desc(f_no))
local f_status = swarm_board.decide(input(false, s_boards, {}, fresh({}, { unlabelled_backlog = true })))
ok("g unlabelled backlog with status dest skip", is_skip(f_status) and f_status.reason == "predecessor-unknown", "got " .. desc(f_status))

-- unrelated labels intact (exact remove set)
local g = swarm_board.decide(input(false, a_boards, {}, fresh({ L(10), L(42), L(43) })))
ok("unrelated labels untouched", is_write(g) and set_eq(g.write.removeLabelIds, { L(10) }))

-- pin active => group board ignored; unpinned applicable group board used
local c_group = {
	board(2, "group", "wf1", {
		lst("b1", "Backlog", "backlog", "label", L(10), nil),
		lst("d1", "Doing", "doing", "label", L(20), nil),
	}, true),
}
local c_project = {
	board(1, "project", "wf1", {
		lst("b1", "Backlog", "backlog", "label", L(10), nil),
	}),
}
local c = swarm_board.decide(input(true, c_project, c_group, fresh({ L(10) })))
ok("pin active ignores group board", is_skip(c) and c.reason == "no-destination", "got " .. desc(c))
local c2 = swarm_board.decide(input(false, c_project, c_group, fresh({ L(10) })))
ok("unpinned applicable group board used", is_write(c2) and set_eq(c2.write.addLabelIds, { L(20) }) and set_eq(c2.write.removeLabelIds, { L(10) }), "got " .. desc(c2))

-- inapplicable group board ignored even unpinned
local inapplicable = swarm_board.decide(input(false, {
	board(1, "project", "wf1", {
		lst("b1", "Backlog", "backlog", "label", L(10), nil),
	}),
}, {
	board(2, "group", "wf1", {
		lst("d1", "Doing", "doing", "label", L(20), nil),
	}, false),
}, fresh({ L(10) })))
ok("inapplicable group board ignored", is_skip(inapplicable) and inapplicable.reason == "no-destination", "got " .. desc(inapplicable))

local out_of_scope = swarm_board.decide(input(false, {
	board(1, "project", "wf1", a_boards[1].lists, false),
}, {}, fresh({ L(10) })))
ok("a project board with unproven applicability cannot authorize a move",
	is_skip(out_of_scope) and out_of_scope.reason == "no-destination", "got " .. desc(out_of_scope))

-- predecessor only on another board's list (not destination board) => no write
local other_board = swarm_board.decide(input(false, {
	board(1, "project", "wf1", {
		lst("b1", "Backlog", "backlog", "label", L(11), nil),
		lst("d1", "Doing", "doing", "label", L(20), nil),
	}),
}, {}, fresh({ L(10) })))
ok("predecessor not on dest board skip", is_skip(other_board) and other_board.reason == "predecessor-unknown", "got " .. desc(other_board))

-- label dest with only status predecessor => no write
local kind_mismatch = swarm_board.decide(input(false, a_boards, {}, fresh({}, { status_gid = S(1) })))
ok("label dest status-only fresh skip", is_skip(kind_mismatch) and kind_mismatch.reason == "predecessor-unknown", "got " .. desc(kind_mismatch))

-- mixed label + status distinct candidates => ambiguous
local mixed = swarm_board.decide(input(false, {
	board(1, "project", "wf1", {
		lst("b1", "Backlog", "backlog", "label", L(10), nil),
		lst("d1", "Doing", "doing", "label", L(20), nil),
		lst("d2", "Doing", "doing", "status", nil, S(3)),
	}),
}, {}, fresh({ L(10) })))
ok("mixed label+status ambiguous skip", is_skip(mixed) and mixed.reason == "ambiguous-destination", "got " .. desc(mixed))

-- no input / malformed => skip, never crash
local bad = swarm_board.decide(nil)
ok("nil input skip", is_skip(bad))
local empty = swarm_board.decide({})
ok("empty input skip", is_skip(empty))

-- output carries IDs/enum only
ok("ready reason ok token", is_write(ready) and ready.reason == "ok")
ok("write has no text fields", is_write(ready) and ready.write.name == nil and ready.write.url == nil and ready.write.title == nil)

pcall(function()
	tern.fs.mkdir(REPORT, true)
end)
pcall(function()
	tern.fs.write(REPORT .. "/report.txt", table.concat(lines, "\n") .. "\n")
end)
pcall(function()
	tern.fs.write(REPORT .. "/done.txt", tostring(fails))
end)

tern.block.define("check", {
	init = function(_cx, _args, _saved)
		return {}
	end,
	view = function(_state, _cx)
		return { main = { type = "box", children = {} } }
	end,
})
