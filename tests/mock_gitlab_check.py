#!/usr/bin/env python3
"""Task 2 check: GitLab accessors + fixed GraphQL adapter via loopback mock.

Boots tests/mock_gitlab.py, loads a sandboxed Tern plugin whose host drives
plugin/lib/gitlab.luau + plugin/lib/graphql.luau against the mock, and asserts
OBSERVABLE outcomes only (payloads, mutation request bodies, pin refusal with
zero fetch hits, numeric pin binding, capability fallback, fullPath mismatch,
workItemUpdate error reported with no retry). No live GitLab.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.request
from http.server import ThreadingHTTPServer
from threading import Thread
from urllib.parse import parse_qs, urlsplit

from mock_gitlab import MockState, make_handler

HOST_LUAU = r"""--!strict
local gitlab = require("./lib/gitlab")
local graphql = require("./lib/graphql")

local REPORT = tern.getenv("MOCK_GITLAB_REPORT")
local HOST = "gitlab.mock.local"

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

local pending = 0
local function finish()
	pcall(function()
		tern.fs.mkdir(REPORT, true)
	end)
	pcall(function()
		tern.fs.write(REPORT .. "/report.txt", table.concat(lines, "\n") .. "\n")
	end)
	pcall(function()
		tern.fs.write(REPORT .. "/done.txt", tostring(fails))
	end)
end

-- Async completion counter: each test registers one pending unit; the last
-- callback writes the report. Because tern.fetch is async, callbacks fire
-- after host init; we use a countdown driven by the callbacks themselves.
local function begin()
	pending += 1
end
local function done_one()
	pending -= 1
	if pending <= 0 then
		finish()
	end
end

-- 1. closed_by: paginated typed scan (2 pages -> 2 items, complete, not exhausted).
begin()
gitlab.closed_by(HOST, "alice/demo-repo", 11, function(data, err)
	local good = err == nil and type(data) == "table" and data.complete == true
		and data.exhausted == false and type(data.items) == "table" and #data.items == 2
		and data.items[1].iid == 101 and data.items[1].state == "merged"
		and data.items[2].iid == 103 and data.items[2].state == "merged"
	ok("closed_by paginated typed scan", good, "err=" .. tostring(err))
	done_one()
end)

-- 2. closed_by numeric project_ref resolves (501/156 -> empty typed scan).
begin()
gitlab.closed_by(HOST, 501, 156, function(data, err)
	local good = err == nil and type(data) == "table" and data.complete == true
		and data.exhausted == false and type(data.items) == "table" and #data.items == 0
	ok("closed_by empty typed scan", good, "err=" .. tostring(err))
	done_one()
end)

-- 3. related_merge_requests: paginated typed scan (2 pages -> 2 items).
begin()
gitlab.related_merge_requests(HOST, "alice/demo-repo", 156, function(data, err)
	local good = err == nil and type(data) == "table" and data.complete == true
		and data.exhausted == false and type(data.items) == "table" and #data.items == 2
		and data.items[1].iid == 101 and data.items[2].iid == 102
	ok("related_merge_requests paginated typed scan", good, "err=" .. tostring(err))
	done_one()
end)

-- 4. related_branches: GraphQL paginated typed scan, items confirmed.
begin()
gitlab.related_branches(HOST, "alice/demo-repo", 11, function(data, err)
	local good = err == nil and type(data) == "table" and data.complete == true
		and data.exhausted == false and type(data.items) == "table" and #data.items == 2
		and data.items[1].name == "feat/streaming-trace" and data.items[1].confirmed == true
		and data.items[2].name == "fix/streaming-followup" and data.items[2].confirmed == true
	ok("related_branches graphql paginated typed scan", good, "err=" .. tostring(err))
	done_one()
end)

-- 5. related_branches: unknown op guard — graphql_query rejects generic names.
begin()
graphql.graphql_query(HOST, "evilQuery" :: any, {}, function(data, err)
	ok("graphql_query rejects unknown op", err ~= nil and data == nil, "err=" .. tostring(err))
	done_one()
end)

-- 6. workItemUpdate: sealed context, payload error reported, exactly one attempt.
-- Caller supplies ONLY identity (fullPath/iid/project_id) and a widget; the
-- adapter derives the WorkItem GID from a fresh identity read, never from
-- a caller-supplied GID. Canonical GIDs: gid://gitlab/WorkItem/<id>,
-- gid://gitlab/Label/<id>.
begin()
graphql.graphql_query(HOST, "workItemUpdate", {
	fullPath = "alice/demo-repo",
	iid = 11,
	project_id = 501,
	widget = {
		kind = "labels",
		addLabelIds = { "gid://gitlab/Label/1" },
		removeLabelIds = {},
	},
}, function(data, err)
	ok("workItemUpdate error reported", err ~= nil and data == nil, "err=" .. tostring(err))
	done_one()
end)

-- 7. Unknown project (no fixture for 502/11) surfaces an error, not success.
begin()
gitlab.closed_by(HOST, "other/platform-api", 11, function(data, err)
	ok("closed_by unknown project errors", err ~= nil, "err=" .. tostring(err))
	done_one()
end)

local function marker_absent(name: string): boolean
	local read_ok, body = pcall(tern.fs.read, REPORT .. "/" .. name)
	return not read_ok or body == nil
end

for _, case in {
	{ iid = 901, name = "REST follows Link-only pagination", complete = true },
	{ iid = 902, name = "REST refuses a repeated next page", complete = false },
	{ iid = 903, name = "REST object is not an empty relation", complete = false },
	{ iid = 904, name = "REST refuses conflicting Link and X-Next-Page", complete = false },
	{ iid = 905, name = "REST refuses a foreign next Link", complete = false },
	{ iid = 906, name = "REST cancellation prevents following pages", complete = false, marker = "rest.cancel" },
	{ iid = 907, name = "REST null is not a relation record", complete = false },
	{ iid = 908, name = "REST rejects a disappeared advertised page", complete = false },
	{ iid = 909, name = "REST rejects a missing next page despite additional reported pages", complete = false },
	{ iid = 910, name = "REST stops at the finite page budget", complete = false, exhausted = true },
	{ iid = 917, name = "REST rejects a shrinking total while pages remain unread", complete = false },
	{ iid = 918, name = "REST remembers the advertised total when metadata disappears", complete = false },
	{ iid = 919, name = "REST Link last cannot hide an unread page", complete = false },
	{ iid = 920, name = "REST nested arrays are not relation records", complete = false },
} do
	begin()
	gitlab.closed_by(HOST, "alice/demo-repo", case.iid, function(data, err)
		local complete = err == nil and type(data) == "table" and data.complete == true
		local good = complete == case.complete
			and (not case.complete or (#data.items == 2 and data.items[2].iid == 402))
			and (not case.exhausted or (data ~= nil and data.exhausted == true))
		ok(case.name, good, "err=" .. tostring(err))
		done_one()
	end, if case.marker then function() return marker_absent(case.marker) end else nil)
end

for _, case in {
	{ iid = 901, name = "GraphQL object is not an empty connection" },
	{ iid = 902, name = "GraphQL refuses a repeated cursor" },
	{ iid = 906, name = "GraphQL cancellation prevents following pages", marker = "graphql.cancel" },
	{ iid = 907, name = "GraphQL null is not a branch record" },
	{ iid = 908, name = "GraphQL rejects a disappeared advertised page" },
	{ iid = 11, name = "GraphQL branch evidence must match the REST issue identity", issue_id = 5011100 },
	{ iid = 910, name = "GraphQL stops at the finite page budget", exhausted = true },
	{ iid = 917, name = "GraphQL rejects a repeated terminal cursor" },
} do
	begin()
	gitlab.related_branches(HOST, "alice/demo-repo", case.iid, function(data, err)
		local complete = err == nil and type(data) == "table" and data.complete == true
		ok(case.name, not complete and (not case.exhausted or (data ~= nil and data.exhausted == true)), "err=" .. tostring(err))
		done_one()
	end, if case.marker then function() return marker_absent(case.marker) end else nil, case.issue_id)
end

begin()
gitlab.related_branches(HOST, "alice/demo-repo", nil :: any, function(data, err)
	ok("GraphQL refuses a missing IID before a request", data == nil and err == "graphql: invalid-identity", "err=" .. tostring(err))
	done_one()
end)

for _, case in {
	{ read = gitlab.get_issue, iid = 911, name = "REST issue 401 is a terminal authorization failure", global = true },
	{ read = gitlab.closed_by, iid = 912, name = "REST relation page 401 is a terminal authorization failure", global = true },
	{ read = gitlab.related_branches, iid = 913, name = "GraphQL relation page 401 is a terminal authorization failure", global = true },
	{ read = gitlab.related_merge_requests, iid = 914, name = "REST issue-local 403 is not a host-wide failure" },
	{ read = gitlab.related_branches, iid = 915, name = "GraphQL issue-local 403 is not a host-wide failure" },
	{ read = gitlab.related_branches, iid = 916, name = "GraphQL error text cannot claim a host-wide failure" },
} do
	begin()
	case.read(HOST, "alice/demo-repo", case.iid, function(data, err, failure)
		ok(case.name, data == nil and err ~= nil and failure == (if case.global then "authorization-failed" else nil),
			"err=" .. tostring(err) .. " scope=" .. tostring(failure))
		done_one()
	end)
end

tern.block.define("check", {
	init = function(_cx, _args, _saved)
		return {}
	end,
	view = function(_state, _cx)
		return { main = { type = "box", children = {} } }
	end,
})
"""

LEGACY_HOST_LUAU = r"""--!strict
local gitlab = require("./lib/gitlab")
local REPORT = tern.getenv("MOCK_GITLAB_REPORT")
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
local pending = 1
local function done_one()
	pending -= 1
	if pending <= 0 then
		pcall(function() tern.fs.mkdir(REPORT, true) end)
		pcall(function() tern.fs.write(REPORT .. "/report.txt", table.concat(lines, "\n") .. "\n") end)
		pcall(function() tern.fs.write(REPORT .. "/done.txt", tostring(fails)) end)
	end
end
gitlab.related_branches("gitlab.mock.local", 501, 11, function(data, err)
	local good = err == nil and type(data) == "table" and data.complete == true
		and type(data.items) == "table" and #data.items == 2
		and data.items[1].name == "feat/streaming-trace" and data.items[1].confirmed == true
		and data.items[2].name == "fix/streaming-followup" and data.items[2].confirmed == true
	ok("related_branches legacy widgets fallback", good, "err=" .. tostring(err))
	done_one()
end)
tern.block.define("check", {
	init = function(_cx, _args, _saved) return {} end,
	view = function(_state, _cx) return { main = { type = "box", children = {} } } end,
})
"""

NUMERIC_PIN_HOST_LUAU = r"""--!strict
local gitlab = require("./lib/gitlab")
local graphql = require("./lib/graphql")
local REPORT = tern.getenv("MOCK_GITLAB_REPORT")
local HOST = "gitlab.mock.local"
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
local pending = 4
local function done_one()
	pending -= 1
	if pending <= 0 then
		pcall(function() tern.fs.mkdir(REPORT, true) end)
		pcall(function() tern.fs.write(REPORT .. "/report.txt", table.concat(lines, "\n") .. "\n") end)
		pcall(function() tern.fs.write(REPORT .. "/done.txt", tostring(fails)) end)
	end
end

-- The numeric pin is 501. Use the actual issue IDs (in particular, #11
-- is 50111, not 501011) behind the mock's WorkItem GIDs.
for _, case in {
	{ iid = 158, id = 501158, branches = {} },
	{ iid = 11, id = 50111, branches = { "feat/streaming-trace", "fix/streaming-followup" } },
} do
	local name = "numeric pin reads related branches for work item " .. tostring(case.id)
	gitlab.get_issue(HOST, 501, case.iid, function(issue, issue_err)
		if issue_err ~= nil or type(issue) ~= "table" or issue.id ~= case.id then
			ok(name, false, "unexpected REST identity; err=" .. tostring(issue_err))
			done_one()
			return
		end
		gitlab.related_branches(HOST, 501, case.iid, function(data, err)
			local good = err == nil and type(data) == "table" and data.complete == true
				and data.exhausted == false and type(data.items) == "table" and #data.items == #case.branches
			if good then
				for i, branch in case.branches do
					good = good and data.items[i].name == branch and data.items[i].confirmed == true
				end
			end
			ok(name, good, "err=" .. tostring(err))
			done_one()
		end)
	end)
end

-- A matching claimed ID must not authorize a caller-supplied foreign path.
graphql.graphql_query(HOST, "relatedBranches", {
	fullPath = "other/platform-api",
	iid = 21,
	project_id = 501,
}, function(data, err)
	ok("numeric pin rejects a caller-supplied foreign path", data == nil and err ~= nil, "err=" .. tostring(err))
	done_one()
end)

-- A foreign fullPath must also fail before any workItemUpdate POST.
graphql.graphql_query(HOST, "workItemUpdate", {
	fullPath = "other/platform-api",
	iid = 21,
	project_id = 501,
	widget = {
		kind = "labels",
		addLabelIds = { "gid://gitlab/Label/1" },
		removeLabelIds = {},
	},
}, function(data, err)
	ok("foreign pin binding refused", err ~= nil and data == nil, "err=" .. tostring(err))
	done_one()
end)
tern.block.define("check", {
	init = function(_cx, _args, _saved) return {} end,
	view = function(_state, _cx) return { main = { type = "box", children = {} } } end,
})
"""

PAIR_PIN_HOST_LUAU = r"""--!strict
local gitlab = require("./lib/gitlab")
local graphql = require("./lib/graphql")
local REPORT = tern.getenv("MOCK_GITLAB_REPORT")
local CASE = tern.getenv("MOCK_PIN_CASE")
local HOST = "gitlab.mock.local"
local path_only = CASE == "path-only"
local full_path = if CASE == "contradictory-pins" then "other/platform-api" else "alice/demo-repo"
local pending = if path_only then 6 else 2
local fails = 0
local lines: { string } = {}
local function report(name: string, pass: boolean, err: any)
	table.insert(lines, (if pass then "PASS " else "FAIL ") .. name .. " — " .. tostring(err))
	if not pass then fails += 1 end
	pending -= 1
	if pending == 0 then
		tern.fs.write(REPORT .. "/report.txt", table.concat(lines, "\n") .. "\n")
		tern.fs.write(REPORT .. "/done.txt", tostring(fails))
	end
end

graphql.graphql_query(HOST, "relatedBranches", {
	fullPath = full_path, iid = 21, project_id = if path_only then 502 else 501,
}, function(data, err)
	report(CASE .. " rejects unbound related branch query", data == nil and err ~= nil, err)
end)

if path_only then
	gitlab.get_issue(HOST, 501, 11, function(data, err, failure)
		report("direct numeric REST pin refusal is host-wide", data == nil and err ~= nil and failure == "authorization-failed", err)
	end)
	gitlab.related_branches(HOST, { full_path = full_path, id = 501, ref = full_path } :: any, 159, function(data, err)
		report("a client-supplied pair is not a bound project", data == nil and err ~= nil, err)
	end)
	graphql.graphql_query(HOST, "workItemUpdate", {
		fullPath = full_path, iid = 159, project_id = 501,
		widget = { kind = "labels", addLabelIds = { "gid://gitlab/Label/1" } },
	}, function(data, err)
		report("path-only mutation refuses identity without its Project GID", data == nil and err == "workItemUpdate: identity-mismatch", err)
	end)
	local function scan(project, err)
		if project == nil then
			report("path-only bound project allows scan reads", false, err)
			report("bound project refuses changed origin", false, err)
			return
		end
		gitlab.related_branches("unconfigured.mock.local", project, 11, function(data, bind_err, failure)
			report("bound project refuses changed origin as host-wide",
				data == nil and bind_err ~= nil and failure == "authorization-failed", bind_err)
		end)
		gitlab.get_issue(HOST, project, 11, function(issue, issue_err)
			if issue == nil then
				report("path-only bound project allows scan reads", false, issue_err)
				return
			end
			gitlab.related_branches(HOST, project, 11, function(first, first_err)
				gitlab.related_branches(HOST, project, 158, function(second, second_err)
					report("path-only bound project allows both issue scans",
						first_err == nil and second_err == nil and first ~= nil and first.complete == true
							and #first.items == 2 and second ~= nil and second.complete == true and #second.items == 0,
						first_err or second_err)
				end, nil, 501158)
			end, nil, issue.id)
		end)
	end
	gitlab.resolve_project_identity(HOST, full_path, 501, scan)
else
	graphql.graphql_query(HOST, "workItemUpdate", {
		fullPath = full_path, iid = 21, project_id = 501,
		widget = { kind = "labels", addLabelIds = { "gid://gitlab/Label/1" } },
	}, function(data, err)
		report(CASE .. " rejects an unbound write", data == nil and err ~= nil, err)
	end)
end

tern.block.define("check", {
	init = function(_cx, _args, _saved) return {} end,
	view = function(_state, _cx) return { main = { type = "box", children = {} } } end,
})
"""

WINDOW_LUAU = "--!strict\n-- No window routes for mock check.\n"

PLUGIN_TOML = """schema = 1
id = "mock-gitlab-check"
name = "MockGitlabCheck"
version = "0.0.1"
host = "plugin/host.luau"
window = "plugin/window.luau"

[[blocks]]
id = "check"
title = "MockGitlabCheck"
icon = "sparkle"
"""


def _mock_handler(state: MockState, report: str):
    class Handler(make_handler(state)):
        rest_looped = False
        wrong_project_id = False

        def _handle_graphql(self, body):
            query = str(body.get("query", "")) if isinstance(body, dict) else ""
            variables = (body.get("variables") or {}) if isinstance(body, dict) else {}
            iid = variables.get("iid")
            planted_gid = "gid://gitlab/WorkItem/505001"
            if "workItemIdentity" in query and iid == "159":
                self._send_json(200, {"data": {"namespace": {"workItem": {
                    "id": planted_gid, "iid": "159", "project": {"fullPath": "alice/demo-repo"},
                }}}})
                return
            if "workItemUpdate" in query and (variables.get("input") or {}).get("id") == planted_gid:
                self._send_json(200, {"data": {"workItemUpdate": {"errors": [], "workItem": {
                    "id": planted_gid, "iid": "159", "project": {"fullPath": "alice/demo-repo"},
                }}}})
                return
            if "relatedBranches" not in query or iid not in ("901", "902", "906", "907", "908", "910", "913", "915", "916", "917"):
                super()._handle_graphql(body)
                return
            after = variables.get("after")
            error_body = {"errors": [{"message": "401 authorization-failed"}]}
            if iid == "913" and after:
                self._send_json(401, error_body)
                return
            if iid in ("915", "916"):
                self._send_json(403 if iid == "915" else 200, error_body)
                return
            if iid == "906" and not after:
                with open(os.path.join(report, "graphql.cancel"), "w") as marker:
                    marker.write("cancelled")
            nodes = {
                "901": {}, "902": [{"name": "live"}], "906": [{"name": "live"}],
                "907": [None], "908": [] if after else [{"name": "live"}],
                "910": [{"name": f"branch-{after or 'first'}"}], "913": [{"name": "live"}],
                "917": [{"name": "second" if after else "first"}],
            }[iid]
            has_next = iid in ("902", "910") or (iid in ("906", "908", "913", "917") and not after)
            cursor = (after or "") + "p" if iid == "910" else "cursor"
            wi = {
                "id": f"gid://gitlab/WorkItem/{iid}",
                "iid": iid,
                "project": {"id": "gid://gitlab/Project/501", "fullPath": "alice/demo-repo"},
                "features": {"development": {"relatedBranches": {
                    "nodes": nodes,
                    "pageInfo": {"hasNextPage": has_next, "endCursor": cursor if has_next or iid == "917" else None},
                }}},
            }
            self._send_json(200, {"data": {"namespace": {"workItem": wi}}})

        def _send_json(self, status, payload, extra_headers=None):
            parsed = urlsplit(self.path)
            case = re.fullmatch(r"/api/v4/projects/[^/]+/issues/(90[1-9]|91[027-9]|920)/closed_by", parsed.path)
            if re.fullmatch(r"/api/v4/projects/[^/]+/issues/911", parsed.path):
                status, payload = 401, {"message": "token rejected"}
            if re.fullmatch(r"/api/v4/projects/[^/]+/issues/914/related_merge_requests", parsed.path):
                status, payload = 403, {"message": "401 authorization-failed"}
            if type(self).wrong_project_id and parsed.path == "/api/v4/projects/501" and status == 200:
                payload = {**payload, "id": 502}
            if case:
                iid = case[1]
                page = parse_qs(parsed.query).get("page", ["1"])[0]
                status, payload, extra_headers = 200, [], {}
                if iid == "901" or (page == "1" and iid not in ("903", "907")):
                    payload = [{"iid": 401 if page == "1" else 402, "state": "closed"}]
                if page == "1" and iid in ("901", "904", "905"):
                    authority = self.headers["Host"] if iid != "905" else "127.0.0.1:1"
                    next_url = f"http://{authority}{parsed.path}?per_page=100&page=2"
                    extra_headers["Link"] = f'<{next_url}>; rel="next"'
                if iid == "902" and not type(self).rest_looped:
                    type(self).rest_looped = True
                    extra_headers["X-Next-Page"] = "1"
                if iid == "903":
                    payload = {}
                if iid == "904" and page == "1":
                    extra_headers["X-Next-Page"] = ""
                if iid == "906" and page == "1":
                    with open(os.path.join(report, "rest.cancel"), "w") as marker:
                        marker.write("cancelled")
                    extra_headers["X-Next-Page"] = "2"
                if iid == "907":
                    payload = [None]
                if iid == "908" and page == "1":
                    extra_headers["X-Next-Page"] = "2"
                if iid == "909":
                    extra_headers["X-Total-Pages"] = "2"
                if iid == "910":
                    payload = [{"iid": 400 + int(page), "state": "closed"}]
                    extra_headers["X-Next-Page"] = str(int(page) + 1)
                if iid == "912":
                    if page == "1":
                        extra_headers["X-Next-Page"] = "2"
                    else:
                        status, payload = 401, {"message": "token revoked during scan"}
                if iid in ("917", "918"):
                    payload = [{"iid": 400 + int(page), "state": "closed"}]
                    if page == "1":
                        extra_headers.update({"X-Total-Pages": "3", "X-Next-Page": "2"})
                    elif iid == "917":
                        extra_headers.update({"X-Total-Pages": "2", "X-Next-Page": ""})
                if iid == "919":
                    extra_headers["Link"] = f'<http://{self.headers["Host"]}{parsed.path}?page=3>; rel="last"'
                if iid == "920":
                    payload = [[]]
            super()._send_json(status, payload, extra_headers)

    return Handler


def _http(method: str, url: str, body: dict | None = None) -> dict:
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(
        url, data=data, method=method, headers={"Content-Type": "application/json"}
    )
    with urllib.request.urlopen(req, timeout=10) as resp:
        return json.loads(resp.read().decode())


def _wait(path: str, timeout_s: float = 20.0) -> bool:
    deadline = time.time() + timeout_s
    while time.time() < deadline:
        if os.path.exists(path):
            return True
        time.sleep(0.1)
    return False


def _check_project_bindings(repo, sandbox, plugin_root, env, tern, origin, handler):
    cases = (
        ("numeric-pin", NUMERIC_PIN_HOST_LUAU, None, "501"),
        ("path-only", PAIR_PIN_HOST_LUAU, "alice/demo-repo", None),
        ("contradictory-pins", PAIR_PIN_HOST_LUAU, "other/platform-api", "501"),
        ("wrong-rest-id", PAIR_PIN_HOST_LUAU, None, "501"),
    )
    failures = []
    for name, source, pin_path, pin_id in cases:
        report = os.path.join(sandbox, name)
        ctl = os.path.join(sandbox, "binding.sock")
        pidfile = os.path.join(report, "tern.pid")
        os.makedirs(report, exist_ok=True)
        if os.path.exists(ctl):
            os.unlink(ctl)
        with open(os.path.join(plugin_root, "plugin/host.luau"), "w") as f:
            f.write(source)
        _http("POST", f"{origin}/__reset_requests", {})
        case_env = {**env, "MOCK_GITLAB_REPORT": report, "MOCK_PIN_CASE": name}
        for key, value in (("TERN_GLAB_PIN_PROJECT", pin_path), ("TERN_GLAB_PIN_PROJECT_ID", pin_id)):
            if value is None:
                case_env.pop(key, None)
            else:
                case_env[key] = value
        handler.wrong_project_id = name == "wrong-rest-id"

        def ctl_run(*args, timeout=15):
            return subprocess.run(
                [tern, "ctl", "--control", ctl, *args], capture_output=True, text=True, timeout=timeout,
            )

        with open(os.path.join(report, "tern.log"), "wb") as out:
            proc = subprocess.Popen(
                [sys.executable, os.path.join(repo, "tests/launch_detached.py"), pidfile, tern,
                 "serve", "--control", ctl, "--out", os.path.join(report, "shots"), os.path.join(sandbox, "demo")],
                env=case_env, stdin=subprocess.DEVNULL, stdout=out, stderr=subprocess.STDOUT, start_new_session=True,
            )
            try:
                for _ in range(200):
                    if ctl_run("ready").returncode == 0:
                        break
                    time.sleep(0.1)
                else:
                    raise AssertionError(f"{name}: tern not ready")
                ctl_run("plugins", "load", plugin_root)
                ctl_run("plugins", "run", "plugin.mock-gitlab-check.open", timeout=20)
                done = os.path.join(report, "done.txt")
                assert _wait(done, 25), f"{name}: no done.txt"
                with open(os.path.join(report, "report.txt")) as f:
                    print(f.read(), end="")
                with open(done) as f:
                    if int(f.read()) != 0:
                        failures.append(f"{name}: accessor results failed")
                reqs = _http("GET", f"{origin}/__requests")
                gql = [r.get("body") or {} for r in reqs if r["path"] == "/api/graphql"]
                if name in ("contradictory-pins", "wrong-rest-id"):
                    if gql:
                        failures.append(f"{name}: unbound pair reached GraphQL")
                elif name == "numeric-pin":
                    if any(r.get("variables", {}).get("fullPath") != "alice/demo-repo" for r in gql):
                        failures.append("numeric-pin: foreign branch or write request reached GraphQL")
                else:
                    api = [r["path"] for r in reqs if r["path"].startswith("/api/v4/projects/")]
                    # The rejected raw ID claim and mutation each resolve
                    # independently. Both admitted scans share one read.
                    if api.count("/api/v4/projects/alice%2Fdemo-repo") != 3 or any("/projects/501" in p for p in api):
                        failures.append(f"path-only: admitted scans did not reuse one permitted project read: {api}")
                    if any("workItemUpdate" in (r.get("query") or "") for r in gql):
                        failures.append("path-only: mutation without a Project GID reached GraphQL")
                    queried = sorted(r.get("variables", {}).get("iid", "") for r in gql)
                    if queried != ["11", "11", "158", "159"]:
                        failures.append(f"path-only: unexpected GraphQL issue reads: {queried}")
            finally:
                try:
                    ctl_run("quit", timeout=5)
                    proc.wait(timeout=5)
                except (OSError, subprocess.TimeoutExpired):
                    proc.kill()
                    proc.wait()
    assert not failures, "\n".join(failures)
    print("mock_gitlab_check: project-pair binding and permitted request counts PASS")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--tern", default=os.environ.get("TERN_BIN", "tern"))
    args = parser.parse_args()

    repo = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    sandbox = tempfile.mkdtemp(prefix="mock-gitlab-check.")
    report = os.path.join(sandbox, "report")
    plugin_root = os.path.join(sandbox, "plugin-root")
    os.makedirs(os.path.join(plugin_root, "plugin/lib"), exist_ok=True)
    os.makedirs(os.path.join(sandbox, "cfg/plugins"), exist_ok=True)
    os.makedirs(report, exist_ok=True)

    for name in ("gitlab.luau", "graphql.luau", "auth.luau", "url.luau", "git_argv.luau"):
        src = os.path.join(repo, "plugin/lib", name)
        if not os.path.exists(src):
            print(f"mock_gitlab_check: missing {src}", file=sys.stderr)
            shutil.rmtree(sandbox, ignore_errors=True)
            return 1
        shutil.copy(src, os.path.join(plugin_root, "plugin/lib", name))
    with open(os.path.join(plugin_root, "plugin/host.luau"), "w") as f:
        f.write(HOST_LUAU)
    with open(os.path.join(plugin_root, "plugin/window.luau"), "w") as f:
        f.write(WINDOW_LUAU)
    with open(os.path.join(plugin_root, "plugin.toml"), "w") as f:
        f.write(PLUGIN_TOML)
    with open(os.path.join(sandbox, "cfg/plugins/mock-gitlab-check.path"), "w") as f:
        f.write(plugin_root + "\n")

    token_file = os.path.join(sandbox, "token")
    with open(token_file, "w") as f:
        f.write("mock-token-v1\n")
    handler = _mock_handler(MockState("mock-token-v1", token_file), report)
    server = ThreadingHTTPServer(("127.0.0.1", 0), handler)
    mock = Thread(target=server.serve_forever)
    mock.start()
    try:
        origin = f"http://127.0.0.1:{server.server_port}"

        # workItemUpdate error injected for scenario A.
        _http("POST", f"{origin}/__set_workitem_error", {"error": "Label not found"})

        ctl = os.path.join(sandbox, "ctl.sock")
        pid_file = os.path.join(sandbox, "tern.pid")
        out = open(os.path.join(sandbox, "out"), "wb")
        env = dict(os.environ)
        env.update(
            {
                "HOME": os.path.join(sandbox, "home"),
                "TMPDIR": os.path.join(sandbox, "tmp"),
                "XDG_CONFIG_HOME": os.path.join(sandbox, "xdg-config"),
                "XDG_CACHE_HOME": os.path.join(sandbox, "xdg-cache"),
                "XDG_DATA_HOME": os.path.join(sandbox, "xdg-data"),
                "XDG_STATE_HOME": os.path.join(sandbox, "xdg-state"),
                "XDG_RUNTIME_DIR": os.path.join(sandbox, "xdg-runtime"),
                "TERN_CONFIG_DIR": os.path.join(sandbox, "cfg"),
                "TERN_DAEMON_SOCKET": os.path.join(sandbox, "d.sock"),
                "STENCIL_LOG_DIR": os.path.join(sandbox, "logs"),
                "STENCIL_LOG": "info",
                "MOCK_GITLAB_REPORT": report,
                "TERN_GLAB_MOCK_HOST": "gitlab.mock.local",
                "TERN_GLAB_MOCK_ORIGIN": origin,
                "TERN_GLAB_MOCK_TOKEN": "mock-token-v1",
                "TERN_GLAB_MOCK_TOKEN_FILE": token_file,
            }
        )
        for d in (
            "home",
            "tmp",
            "xdg-config",
            "xdg-cache",
            "xdg-data",
            "xdg-state",
            "xdg-runtime",
            "logs",
            "demo",
        ):
            os.makedirs(os.path.join(sandbox, d), exist_ok=True)
        proc = subprocess.Popen(
            [
                sys.executable,
                os.path.join(repo, "tests/launch_detached.py"),
                pid_file,
                args.tern,
                "serve",
                "--control",
                ctl,
                "--out",
                os.path.join(sandbox, "shots"),
                os.path.join(sandbox, "demo"),
            ],
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=out,
            stderr=subprocess.STDOUT,
            start_new_session=True,
        )

        def ctl_run(*a, timeout=15):
            return subprocess.run(
                [args.tern, "ctl", "--control", ctl, *a],
                capture_output=True,
                text=True,
                timeout=timeout,
            )

        try:
            ready = False
            for _ in range(200):
                if ctl_run("ready").returncode == 0:
                    ready = True
                    break
                time.sleep(0.1)
            if not ready:
                print("mock_gitlab_check: tern not ready", file=sys.stderr)
                return 1
            ctl_run("plugins", "load", plugin_root)
            ctl_run("plugins", "run", "plugin.mock-gitlab-check.open", timeout=20)
            if not _wait(os.path.join(report, "done.txt"), 25):
                print("mock_gitlab_check: no done.txt", file=sys.stderr)
                return 1
            with open(os.path.join(report, "report.txt")) as f:
                print(f.read(), end="")
            fails = int(open(os.path.join(report, "done.txt")).read().strip() or "1")
            if fails != 0 and os.environ.get("MOCK_KEEP_SANDBOX"):
                try:
                    reqs_dbg = _http("GET", f"{origin}/__requests")
                    for r in reqs_dbg:
                        print("REQ", r["method"], r["path"], "body=", json.dumps(r.get("body"))[:300])
                except Exception as e:
                    print("debug reqs failed", e)
            if fails != 0:
                return 1

            # Observable side effects, independent of the Luau report:
            reqs = _http("GET", f"{origin}/__requests")
            for iid, expected in ((902, 1), (904, 1), (905, 1), (906, 1), (910, 5), (912, 2)):
                hits = [r for r in reqs if r["path"].endswith(f"/issues/{iid}/closed_by")]
                assert len(hits) == expected, f"REST #{iid} followed an untrusted or cancelled page: {hits}"
            for iid, expected in (("902", 2), ("906", 1), ("910", 5), ("913", 2), ("915", 1), ("916", 1), ("917", 2), ("nil", 0)):
                hits = [
                    r for r in reqs if r["path"] == "/api/graphql"
                    and (r.get("body") or {}).get("variables", {}).get("iid") == iid
                ]
                assert len(hits) == expected, f"GraphQL #{iid} followed a repeated or cancelled page: {hits}"
            api_hits = [
                r for r in reqs
                if r["path"].startswith("/api/v4") and r["path"] != "/api/v4/version"
            ]
            assert any(
                r["method"] == "GET"
                and r["path"].endswith("/issues/11/closed_by")
                for r in reqs
            ), "closed_by REST path not hit"
            assert any(
                r["method"] == "GET"
                and r["path"].endswith("/issues/156/closed_by")
                for r in reqs
            ), "numeric closed_by REST path not hit"
            assert any(
                r["method"] == "GET"
                and r["path"].endswith("/issues/156/related_merge_requests")
                for r in reqs
            ), "related_merge_requests REST path not hit"
            assert not any(
                r["path"].endswith("/issues/11/related_branches") for r in reqs
            ), "invented REST related_branches route must not be probed"
            assert any(
                r["method"] == "POST" and r["path"] == "/api/graphql" for r in reqs
            ), "GraphQL fallback not hit"
            # workItemUpdate: exactly one attempt (no retry).
            gq_posts = [r for r in reqs if r["path"] == "/api/graphql"]
            wi_posts = [
                r
                for r in gq_posts
                if isinstance(r.get("body"), dict)
                and "workItemUpdate" in str(r["body"].get("query", ""))
            ]
            assert len(wi_posts) == 1, f"expected 1 workItemUpdate attempt, got {len(wi_posts)}"
            body = wi_posts[0]["body"]
            inp = (body.get("variables") or {}).get("input") or {}
            # Whitelisted outgoing input only: no internal metadata leak.
            assert set(inp) <= {"id", "labelsWidget", "statusWidget"}, f"input leaked fields: {sorted(inp)}"
            assert inp.get("id") == "gid://gitlab/WorkItem/50111", f"bad workItemUpdate id: {inp}"
            assert (inp.get("labelsWidget") or {}).get("addLabelIds") == [
                "gid://gitlab/Label/1"
            ], f"bad labelsWidget: {inp}"
            # Identity read (namespace workItem, no relatedBranches) precedes the mutation.
            idx_read = next(
                (i for i, r in enumerate(reqs)
                 if r["path"] == "/api/graphql"
                 and "workItemIdentity" in str((r.get("body") or {}).get("query", ""))),
                None,
            )
            idx_write = next(
                (i for i, r in enumerate(reqs)
                 if r["path"] == "/api/graphql"
                 and "workItemUpdate" in str((r.get("body") or {}).get("query", ""))),
                None,
            )
            assert idx_read is not None and idx_write is not None and idx_read < idx_write, (
                f"identity read must precede mutation (read={idx_read} write={idx_write})"
            )
            print("mock_gitlab_check: request-shape assertions PASS")

            # Quit the first tern instance before scenario B: it must not
            # hot-reload the overwritten host with unpinned env.
            try:
                ctl_run("quit", timeout=5)
            except Exception:
                pass
            try:
                with open(pid_file) as f:
                    os.kill(int(f.read().strip()), 9)
            except Exception:
                pass
            proc.poll()

            # --- Scenario B: pin refusal with zero fetch hits ---
            # Set pin to other/platform-api (path) and numeric 502, restart plugin
            # in a fresh report dir with a pin-specific host that only attempts
            # GraphQL for alice/demo-repo; pin check must fire before any network.
            report2 = os.path.join(sandbox, "report-pin")
            os.makedirs(report2, exist_ok=True)
            pin_host = '''--!strict
local graphql = require("./lib/graphql")
local REPORT = tern.getenv("MOCK_GITLAB_REPORT")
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
local pending = 2
local function done_one()
	pending -= 1
	if pending <= 0 then
		pcall(function() tern.fs.mkdir(REPORT, true) end)
		pcall(function() tern.fs.write(REPORT .. "/report.txt", table.concat(lines, "\\n") .. "\\n") end)
		pcall(function() tern.fs.write(REPORT .. "/done.txt", tostring(fails)) end)
	end
end
-- Pin is other/platform-api + 502; requesting alice/demo-repo must be refused
-- with a pin error and zero network hits (asserted by the Python driver).
graphql.graphql_query("gitlab.mock.local", "relatedBranches", {
	fullPath = "alice/demo-repo",
	iid = 11,
	project_id = 501,
}, function(data, err)
	ok("pin refuses path", err ~= nil and string.find(tostring(err), "PIN") ~= nil, "err=" .. tostring(err))
	done_one()
end)
-- workItemUpdate for a non-pinned project must also be refused pre-network.
graphql.graphql_query("gitlab.mock.local", "workItemUpdate", {
	fullPath = "alice/demo-repo",
	iid = 11,
	project_id = 501,
	widget = {
		kind = "labels",
		addLabelIds = { "gid://gitlab/Label/1" },
		removeLabelIds = {},
	},
}, function(data, err)
	ok("pin refuses workItemUpdate", err ~= nil and data == nil, "err=" .. tostring(err))
	done_one()
end)
tern.block.define("check", {
	init = function(_cx, _args, _saved) return {} end,
	view = function(_state, _cx) return { main = { type = "box", children = {} } } end,
})
'''
            with open(os.path.join(plugin_root, "plugin/host.luau"), "w") as f:
                f.write(pin_host)
            _http("POST", f"{origin}/__set_graphql_fullpath", {"fullPath": "other/platform-api"})
            # Reset AFTER scenario A completes; scenario A's assertions already ran.
            # (Control requests themselves are not recorded as API hits.)
            _http("POST", f"{origin}/__reset_requests", {})
            env2 = dict(env)
            env2.update(
                {
                    "MOCK_GITLAB_REPORT": report2,
                    "TERN_GLAB_PIN_PROJECT": "other/platform-api",
                    "TERN_GLAB_PIN_PROJECT_ID": "502",
                }
            )
            ctl2 = os.path.join(sandbox, "ctl2.sock")
            pid2 = os.path.join(sandbox, "tern2.pid")
            out2 = open(os.path.join(sandbox, "out2"), "wb")
            proc2 = subprocess.Popen(
                [
                    sys.executable,
                    os.path.join(repo, "tests/launch_detached.py"),
                    pid2,
                    args.tern,
                    "serve",
                    "--control",
                    ctl2,
                    "--out",
                    os.path.join(sandbox, "shots2"),
                    os.path.join(sandbox, "demo"),
                ],
                env=env2,
                stdin=subprocess.DEVNULL,
                stdout=out2,
                stderr=subprocess.STDOUT,
                start_new_session=True,
            )

            def ctl2_run(*a, timeout=15):
                return subprocess.run(
                    [args.tern, "ctl", "--control", ctl2, *a],
                    capture_output=True,
                    text=True,
                    timeout=timeout,
                )

            try:
                ready2 = False
                for _ in range(200):
                    if ctl2_run("ready").returncode == 0:
                        ready2 = True
                        break
                    time.sleep(0.1)
                assert ready2, "pin scenario: tern not ready"
                ctl2_run("plugins", "load", plugin_root)
                ctl2_run("plugins", "run", "plugin.mock-gitlab-check.open", timeout=20)
                assert _wait(os.path.join(report2, "done.txt"), 25), "pin scenario: no done.txt"
                with open(os.path.join(report2, "report.txt")) as f:
                    print(f.read(), end="")
                assert int(open(os.path.join(report2, "done.txt")).read().strip() or "1") == 0, "pin scenario failed"
                reqs2 = _http("GET", f"{origin}/__requests")
                api_hits2 = [r for r in reqs2 if r["path"].startswith("/api")]
                assert api_hits2 == [], f"pin scenario leaked {len(api_hits2)} API hits: {api_hits2}"
                print("mock_gitlab_check: pin-refusal zero-hit assertions PASS")

                # --- Scenario C: fullPath mismatch -> failure (no silent success) ---
                report3 = os.path.join(sandbox, "report-mismatch")
                os.makedirs(report3, exist_ok=True)
                mismatch_host = '''--!strict
local graphql = require("./lib/graphql")
local REPORT = tern.getenv("MOCK_GITLAB_REPORT")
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
local pending = 1
local function done_one()
	pending -= 1
	if pending <= 0 then
		pcall(function() tern.fs.mkdir(REPORT, true) end)
		pcall(function() tern.fs.write(REPORT .. "/report.txt", table.concat(lines, "\\n") .. "\\n") end)
		pcall(function() tern.fs.write(REPORT .. "/done.txt", tostring(fails)) end)
	end
end
graphql.graphql_query("gitlab.mock.local", "relatedBranches", {
	fullPath = "alice/demo-repo",
	iid = 11,
}, function(data, err)
	ok("fullPath mismatch fails", err ~= nil and data == nil, "err=" .. tostring(err))
	done_one()
end)
tern.block.define("check", {
	init = function(_cx, _args, _saved) return {} end,
	view = function(_state, _cx) return { main = { type = "box", children = {} } } end,
})
'''
                with open(os.path.join(plugin_root, "plugin/host.luau"), "w") as f:
                    f.write(mismatch_host)
                _http("POST", f"{origin}/__set_graphql_fullpath", {"fullPath": "other/platform-api"})
                _http("POST", f"{origin}/__reset_requests", {})
                env3 = dict(env)
                env3.update({"MOCK_GITLAB_REPORT": report3})
                ctl3 = os.path.join(sandbox, "ctl3.sock")
                pid3 = os.path.join(sandbox, "tern3.pid")
                out3 = open(os.path.join(sandbox, "out3"), "wb")
                proc3 = subprocess.Popen(
                    [
                        sys.executable,
                        os.path.join(repo, "tests/launch_detached.py"),
                        pid3,
                        args.tern,
                        "serve",
                        "--control",
                        ctl3,
                        "--out",
                        os.path.join(sandbox, "shots3"),
                        os.path.join(sandbox, "demo"),
                    ],
                    env=env3,
                    stdin=subprocess.DEVNULL,
                    stdout=out3,
                    stderr=subprocess.STDOUT,
                    start_new_session=True,
                )

                def ctl3_run(*a, timeout=15):
                    return subprocess.run(
                        [args.tern, "ctl", "--control", ctl3, *a],
                        capture_output=True,
                        text=True,
                        timeout=timeout,
                    )

                try:
                    ready3 = False
                    for _ in range(200):
                        if ctl3_run("ready").returncode == 0:
                            ready3 = True
                            break
                        time.sleep(0.1)
                    assert ready3, "mismatch scenario: tern not ready"
                    ctl3_run("plugins", "load", plugin_root)
                    ctl3_run("plugins", "run", "plugin.mock-gitlab-check.open", timeout=20)
                    assert _wait(os.path.join(report3, "done.txt"), 25), "mismatch scenario: no done.txt"
                    with open(os.path.join(report3, "report.txt")) as f:
                        print(f.read(), end="")
                    assert int(open(os.path.join(report3, "done.txt")).read().strip() or "1") == 0, "mismatch scenario failed"
                    reqs3 = _http("GET", f"{origin}/__requests")
                    assert any(
                        r["method"] == "POST" and r["path"] == "/api/graphql" for r in reqs3
                    ), "mismatch scenario never reached GraphQL"
                    print("mock_gitlab_check: fullPath-mismatch assertions PASS")
                finally:
                    try:
                        ctl3_run("quit", timeout=5)
                    except Exception:
                        pass
                    try:
                        with open(pid3) as f:
                            os.kill(int(f.read().strip()), 9)
                    except Exception:
                        pass
                    proc3.poll()

                # --- Scenario D: numeric pin, features unsupported -> legacy widgets fallback ---
                report4 = os.path.join(sandbox, "report-legacy")
                os.makedirs(report4, exist_ok=True)
                legacy_host = LEGACY_HOST_LUAU
                with open(os.path.join(plugin_root, "plugin/host.luau"), "w") as f:
                    f.write(legacy_host)
                _http("POST", f"{origin}/__set_graphql_fullpath", {"fullPath": None})
                _http("POST", f"{origin}/__set_features_unsupported", {"unsupported": False})
                _http("POST", f"{origin}/__set_features_error", {"mode": "undefinedField"})
                _http("POST", f"{origin}/__reset_requests", {})
                env4 = dict(env)
                env4.update({"MOCK_GITLAB_REPORT": report4, "TERN_GLAB_PIN_PROJECT_ID": "501"})
                ctl4 = os.path.join(sandbox, "ctl4.sock")
                pid4 = os.path.join(sandbox, "tern4.pid")
                out4 = open(os.path.join(sandbox, "out4"), "wb")
                proc4 = subprocess.Popen(
                    [
                        sys.executable,
                        os.path.join(repo, "tests/launch_detached.py"),
                        pid4,
                        args.tern,
                        "serve",
                        "--control",
                        ctl4,
                        "--out",
                        os.path.join(sandbox, "shots4"),
                        os.path.join(sandbox, "demo"),
                    ],
                    env=env4,
                    stdin=subprocess.DEVNULL,
                    stdout=out4,
                    stderr=subprocess.STDOUT,
                    start_new_session=True,
                )

                def ctl4_run(*a, timeout=15):
                    return subprocess.run(
                        [args.tern, "ctl", "--control", ctl4, *a],
                        capture_output=True,
                        text=True,
                        timeout=timeout,
                    )

                try:
                    ready4 = False
                    for _ in range(200):
                        if ctl4_run("ready").returncode == 0:
                            ready4 = True
                            break
                        time.sleep(0.1)
                    assert ready4, "legacy scenario: tern not ready"
                    ctl4_run("plugins", "load", plugin_root)
                    ctl4_run("plugins", "run", "plugin.mock-gitlab-check.open", timeout=20)
                    assert _wait(os.path.join(report4, "done.txt"), 25), "legacy scenario: no done.txt"
                    with open(os.path.join(report4, "report.txt")) as f:
                        print(f.read(), end="")
                    if int(open(os.path.join(report4, "done.txt")).read().strip() or "1") != 0:
                        try:
                            for r in _http("GET", f"{origin}/__requests"):
                                print("REQ4", r["method"], r["path"], "body=", json.dumps(r.get("body"))[:400])
                        except Exception as e:
                            print("debug reqs4 failed", e)
                    assert int(open(os.path.join(report4, "done.txt")).read().strip() or "1") == 0, "legacy scenario failed"
                    reqs4 = _http("GET", f"{origin}/__requests")
                    gq4 = [r for r in reqs4 if r["path"] == "/api/graphql"]
                    # features probe (1) + legacy chain (2 pages, paginated).
                    assert len(gq4) == 3, f"expected 3 GraphQL requests (features probe + 2 legacy pages), got {len(gq4)}"
                    assert "widgets" not in str(gq4[0].get("body") or {}), "first request must use features document"
                    assert "widgets" in str(gq4[1].get("body") or {}), "second request must use legacy widgets document"
                    assert "widgets" in str(gq4[2].get("body") or {}), "third request must use legacy widgets document"
                    print("mock_gitlab_check: legacy-widgets assertions PASS")
                finally:
                    try:
                        ctl4_run("quit", timeout=5)
                    except Exception:
                        pass
                    try:
                        with open(pid4) as f:
                            os.kill(int(f.read().strip()), 9)
                    except Exception:
                        pass
                    proc4.poll()

                # --- Scenario F: undefinedField top-level error -> legacy succeeds ---
                report6 = os.path.join(sandbox, "report-capability")
                os.makedirs(report6, exist_ok=True)
                with open(os.path.join(plugin_root, "plugin/host.luau"), "w") as f:
                    f.write(LEGACY_HOST_LUAU)
                _http("POST", f"{origin}/__set_features_unsupported", {"unsupported": False})
                _http("POST", f"{origin}/__set_features_error", {"mode": "undefinedField"})
                _http("POST", f"{origin}/__reset_requests", {})
                env6 = dict(env)
                env6.update({"MOCK_GITLAB_REPORT": report6})
                ctl6 = os.path.join(sandbox, "ctl6.sock")
                pid6 = os.path.join(sandbox, "tern6.pid")
                out6 = open(os.path.join(sandbox, "out6"), "wb")
                proc6 = subprocess.Popen(
                    [
                        sys.executable,
                        os.path.join(repo, "tests/launch_detached.py"),
                        pid6,
                        args.tern,
                        "serve",
                        "--control",
                        ctl6,
                        "--out",
                        os.path.join(sandbox, "shots6"),
                        os.path.join(sandbox, "demo"),
                    ],
                    env=env6,
                    stdin=subprocess.DEVNULL,
                    stdout=out6,
                    stderr=subprocess.STDOUT,
                    start_new_session=True,
                )

                def ctl6_run(*a, timeout=15):
                    return subprocess.run(
                        [args.tern, "ctl", "--control", ctl6, *a],
                        capture_output=True,
                        text=True,
                        timeout=timeout,
                    )

                try:
                    ready6 = False
                    for _ in range(200):
                        if ctl6_run("ready").returncode == 0:
                            ready6 = True
                            break
                        time.sleep(0.1)
                    assert ready6, "capability scenario: tern not ready"
                    ctl6_run("plugins", "load", plugin_root)
                    ctl6_run("plugins", "run", "plugin.mock-gitlab-check.open", timeout=20)
                    assert _wait(os.path.join(report6, "done.txt"), 25), "capability scenario: no done.txt"
                    with open(os.path.join(report6, "report.txt")) as f:
                        print(f.read(), end="")
                    assert int(open(os.path.join(report6, "done.txt")).read().strip() or "1") == 0, "capability scenario failed"
                    reqs6 = _http("GET", f"{origin}/__requests")
                    gq6 = [r for r in reqs6 if r["path"] == "/api/graphql"]
                    assert len(gq6) == 3, f"expected features probe + 2 legacy pages, got {len(gq6)}"
                    assert "widgets" in str(gq6[1].get("body") or {}), "legacy must follow undefinedField"
                    print("mock_gitlab_check: undefinedField legacy assertions PASS")
                finally:
                    try:
                        ctl6_run("quit", timeout=5)
                    except Exception:
                        pass
                    try:
                        with open(pid6) as f:
                            os.kill(int(f.read().strip()), 9)
                    except Exception:
                        pass
                    proc6.poll()

                # --- Scenario G: auth top-level error -> no legacy attempt ---
                report7 = os.path.join(sandbox, "report-auth-error")
                os.makedirs(report7, exist_ok=True)
                auth_err_host = '''--!strict
local gitlab = require("./lib/gitlab")
local REPORT = tern.getenv("MOCK_GITLAB_REPORT")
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
local pending = 1
local function done_one()
	pending -= 1
	if pending <= 0 then
		pcall(function() tern.fs.mkdir(REPORT, true) end)
		pcall(function() tern.fs.write(REPORT .. "/report.txt", table.concat(lines, "\\n") .. "\\n") end)
		pcall(function() tern.fs.write(REPORT .. "/done.txt", tostring(fails)) end)
	end
end
gitlab.related_branches("gitlab.mock.local", "alice/demo-repo", 11, function(data, err)
	ok("auth error surfaces bounded", err ~= nil and data == nil, "err=" .. tostring(err))
	done_one()
end)
tern.block.define("check", {
	init = function(_cx, _args, _saved) return {} end,
	view = function(_state, _cx) return { main = { type = "box", children = {} } } end,
})
'''
                with open(os.path.join(plugin_root, "plugin/host.luau"), "w") as f:
                    f.write(auth_err_host)
                _http("POST", f"{origin}/__set_features_error", {"mode": "auth"})
                _http("POST", f"{origin}/__reset_requests", {})
                env7 = dict(env)
                env7.update({"MOCK_GITLAB_REPORT": report7})
                ctl7 = os.path.join(sandbox, "ctl7.sock")
                pid7 = os.path.join(sandbox, "tern7.pid")
                out7 = open(os.path.join(sandbox, "out7"), "wb")
                proc7 = subprocess.Popen(
                    [
                        sys.executable,
                        os.path.join(repo, "tests/launch_detached.py"),
                        pid7,
                        args.tern,
                        "serve",
                        "--control",
                        ctl7,
                        "--out",
                        os.path.join(sandbox, "shots7"),
                        os.path.join(sandbox, "demo"),
                    ],
                    env=env7,
                    stdin=subprocess.DEVNULL,
                    stdout=out7,
                    stderr=subprocess.STDOUT,
                    start_new_session=True,
                )

                def ctl7_run(*a, timeout=15):
                    return subprocess.run(
                        [args.tern, "ctl", "--control", ctl7, *a],
                        capture_output=True,
                        text=True,
                        timeout=timeout,
                    )

                try:
                    ready7 = False
                    for _ in range(200):
                        if ctl7_run("ready").returncode == 0:
                            ready7 = True
                            break
                        time.sleep(0.1)
                    assert ready7, "auth-error scenario: tern not ready"
                    ctl7_run("plugins", "load", plugin_root)
                    ctl7_run("plugins", "run", "plugin.mock-gitlab-check.open", timeout=20)
                    assert _wait(os.path.join(report7, "done.txt"), 25), "auth-error scenario: no done.txt"
                    with open(os.path.join(report7, "report.txt")) as f:
                        print(f.read(), end="")
                    assert int(open(os.path.join(report7, "done.txt")).read().strip() or "1") == 0, "auth-error scenario failed"
                    reqs7 = _http("GET", f"{origin}/__requests")
                    gq7 = [r for r in reqs7 if r["path"] == "/api/graphql"]
                    assert len(gq7) == 1, f"expected exactly 1 GraphQL request (no legacy on auth error), got {len(gq7)}"
                    assert "widgets" not in str(gq7[0].get("body") or {}), "auth error must not trigger legacy document"
                    print("mock_gitlab_check: auth-error no-legacy assertions PASS")
                finally:
                    try:
                        ctl7_run("quit", timeout=5)
                    except Exception:
                        pass
                    try:
                        with open(pid7) as f:
                            os.kill(int(f.read().strip()), 9)
                    except Exception:
                        pass
                    proc7.poll()
                _http("POST", f"{origin}/__set_features_error", {"mode": None})

                _http("POST", f"{origin}/__set_features_unsupported", {"unsupported": False})
                _http("POST", f"{origin}/__set_workitem_error", {"error": None})
                _http("POST", f"{origin}/__set_graphql_fullpath", {"fullPath": None})
                _check_project_bindings(repo, sandbox, plugin_root, env, args.tern, origin, handler)
            finally:
                try:
                    ctl2_run("quit", timeout=5)
                except Exception:
                    pass
                try:
                    with open(pid2) as f:
                        os.kill(int(f.read().strip()), 9)
                except Exception:
                    pass
                proc2.poll()
            return 0
        finally:
            try:
                ctl_run("quit", timeout=5)
            except Exception:
                pass
            try:
                with open(pid_file) as f:
                    os.kill(int(f.read().strip()), 9)
            except Exception:
                pass
                proc.poll()
    finally:
        server.shutdown()
        mock.join()
        server.server_close()
        if os.environ.get("MOCK_KEEP_SANDBOX"):
            print("SANDBOX", sandbox)
        else:
            shutil.rmtree(sandbox, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
