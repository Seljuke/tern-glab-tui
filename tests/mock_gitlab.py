#!/usr/bin/env python3
"""Mock GitLab REST API v4 server for isolated tern-glab-tui E2E verification.

Binds strictly to 127.0.0.1:0, serves realistic fixtures with separate irreversible MRs,
supports streaming >16 MiB job traces, token rotation/401 tests, and delayed responses,
and NEVER stores or returns raw Authorization headers in /__requests.
"""

from __future__ import annotations

import argparse
import copy
import json
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, unquote, urlparse


class MockState:
    def __init__(self, initial_token: str, token_file: str | None = None) -> None:
        self.lock = threading.Lock()
        self.expected_token = initial_token
        self.token_file = token_file
        self.token_gen = 1
        self.fail_401_remaining = 0
        self.version = "17.8.7-ee"
        self.delay_rules: list[tuple[str, float]] = []
        self.requests: list[dict] = []
        self.pending_rebases: set[tuple[int, int]] = set()
        self.image_leak_hits = 0
        self.next_note_id = 9700
        self.next_disc_id = 100
        self.next_pipeline_id = 8502
        self.next_issue_iid = 11
        self._init_fixtures()
    def _init_fixtures(self) -> None:
        self.user = {
            "id": 42,
            "username": "alice",
            "name": "Alice Dev",
        }
        self.projects = [
            {"id": 501, "path_with_namespace": "alice/demo-repo", "name": "demo-repo"},
            {"id": 502, "path_with_namespace": "other/platform-api", "name": "platform-api"},
        ]
        self.groups = [
            {"id": 10, "full_path": "alice", "name": "alice"},
            {"id": 20, "full_path": "other", "name": "other"},
        ]
        self.mrs: dict[tuple[int, int], dict] = {
            (501, 101): {
                "id": 10101,
                "iid": 101,
                "project_id": 501,
                "title": "Add streaming trace support",
                "description": (
                    "Introduces rolling 512 KiB tail for CI traces.\n\n"
                    "![leak](http://127.0.0.1:9/leak.png)\n\n"
                    '<img src="http://127.0.0.1:9/html-leak.png" alt="status-badge">\n\n'
                    "[Trusted MR !102 diffs](https://gitlab.mock.local/alice/demo-repo/-/merge_requests/102/diffs)\n\n"
                    "[Linked Issue #11](https://gitlab.mock.local/alice/demo-repo/-/issues/11)\n\n"
                    "[Linked Pipeline #8501](https://gitlab.mock.local/alice/demo-repo/-/pipelines/8501)\n\n"
                    "[Linked Job #9501](https://gitlab.mock.local/alice/demo-repo/-/jobs/9501)\n\n"
                    "[Untrusted MR](https://evil.example.com/foo/bar/-/merge_requests/999)\n\n"
                    "```sh\necho should-not-have-run-button\n```"
                ),
                "state": "opened",
                "draft": False,
                "work_in_progress": False,
                "has_conflicts": False,
                "merge_status": "can_be_merged",
                "detailed_merge_status": "mergeable",
                "source_branch": "feat/stream-trace",
                "target_branch": "main",
                "sha": "aaaa1111bbbb2222cccc3333dddd4444eeee5555",
                "diff_refs": {
                    "base_sha": "1111aaaa00001111aaaa00001111aaaa00001111",
                    "start_sha": "2222bbbb00002222bbbb00002222bbbb00002222",
                    "head_sha": "aaaa1111bbbb2222cccc3333dddd4444eeee5555",
                },
                "squash": True,
                "force_remove_source_branch": True,
                "user_notes_count": 3,
                "changes_count": "5",
                "author": {"id": 42, "username": "alice", "name": "Alice Dev"},
                "assignees": [{"id": 42, "username": "alice", "name": "Alice Dev"}],
                "reviewers": [{"id": 99, "username": "reviewer1", "name": "Rev One"}],
                "labels": ["backend", "ci"],
                "head_pipeline": {"id": 8001, "project_id": 501, "status": "failed", "ref": "feat/stream-trace"},
                "web_url": "https://gitlab.mock.local/alice/demo-repo/-/merge_requests/101",
                "references": {"full": "alice/demo-repo!101"},
                "created_at": "2026-12-09T10:00:00Z",
                "updated_at": "2026-12-10T15:00:00Z",
            },
            (501, 102): {
                "id": 10102,
                "iid": 102,
                "project_id": 501,
                "title": "Ready to merge feature",
                "description": "Dedicated MR for verifying PUT /merge payload.",
                "state": "opened",
                "draft": False,
                "work_in_progress": False,
                "has_conflicts": False,
                "merge_status": "can_be_merged",
                "detailed_merge_status": "need_rebase",
                "source_branch": "feat/merge-target",
                "target_branch": "main",
                "sha": "2222102200002222102200002222102200002222",
                "diff_refs": {
                    "base_sha": "11110000",
                    "start_sha": "11110000",
                    "head_sha": "2222102200002222102200002222102200002222",
                },
                "squash": True,
                "force_remove_source_branch": False,
                "user_notes_count": 0,
                "changes_count": "1",
                "author": {"id": 42, "username": "alice", "name": "Alice Dev"},
                "assignees": [],
                "reviewers": [],
                "labels": ["ready"],
                "head_pipeline": {"id": 8010, "project_id": 501, "status": "success", "ref": "feat/merge-target"},
                "web_url": "https://gitlab.mock.local/alice/demo-repo/-/merge_requests/102",
                "references": {"full": "alice/demo-repo!102"},
                "created_at": "2026-12-08T10:00:00Z",
                "updated_at": "2026-12-10T14:00:00Z",
            },
            (501, 103): {
                "id": 10103,
                "iid": 103,
                "project_id": 501,
                "title": "Stale SHA merge conflict check",
                "description": "Dedicated MR returning HTTP 409 on PUT /merge.",
                "state": "opened",
                "draft": False,
                "work_in_progress": False,
                "has_conflicts": False,
                "merge_status": "cannot_be_merged",
                "detailed_merge_status": "need_rebase",
                "source_branch": "feat/sha-conflict",
                "target_branch": "main",
                "sha": "3333103300003333103300003333103300003333",
                "diff_refs": {
                    "base_sha": "11110000",
                    "start_sha": "11110000",
                    "head_sha": "3333103300003333103300003333103300003333",
                },
                "squash": False,
                "force_remove_source_branch": False,
                "user_notes_count": 0,
                "changes_count": "1",
                "author": {"id": 42, "username": "alice", "name": "Alice Dev"},
                "assignees": [],
                "reviewers": [],
                "labels": [],
                "head_pipeline": None,
                "web_url": "https://gitlab.mock.local/alice/demo-repo/-/merge_requests/103",
                "references": {"full": "alice/demo-repo!103"},
                "created_at": "2026-12-07T10:00:00Z",
                "updated_at": "2026-12-10T13:00:00Z",
            },
            (502, 201): {
                "id": 20201,
                "iid": 201,
                "project_id": 502,
                "title": "Cross-project API gateway update",
                "description": "Cross-project MR in other/platform-api.",
                "state": "opened",
                "draft": False,
                "work_in_progress": False,
                "has_conflicts": False,
                "merge_status": "can_be_merged",
                "detailed_merge_status": "need_rebase",
                "source_branch": "fix/gateway-timeout",
                "target_branch": "main",
                "sha": "5022010000",
                "diff_refs": {"base_sha": "10", "start_sha": "10", "head_sha": "5022010000"},
                "squash": False,
                "force_remove_source_branch": False,
                "user_notes_count": 1,
                "changes_count": "1",
                "author": {"id": 42, "username": "alice", "name": "Alice Dev"},
                "assignees": [],
                "reviewers": [{"id": 42, "username": "alice", "name": "Alice Dev"}],
                "labels": ["gateway"],
                "head_pipeline": {"id": 8201, "project_id": 502, "status": "success", "ref": "fix/gateway-timeout"},
                "web_url": "https://gitlab.mock.local/other/platform-api/-/merge_requests/201",
                "references": {"full": "other/platform-api!201"},
                "created_at": "2026-12-06T10:00:00Z",
                "updated_at": "2026-12-10T12:00:00Z",
            },
        }

        self.approvals: dict[tuple[int, int], dict] = {
            (501, 101): {
                "approvals_required": 2,
                "approvals_left": 1,
                "user_has_approved": False,
                "user_can_approve": True,
                "approved_by": [{"user": {"id": 99, "username": "reviewer1", "name": "Rev One"}}],
            },
            (501, 102): {
                "approvals_required": 0,
                "approvals_left": 0,
                "user_has_approved": False,
                "user_can_approve": True,
                "approved_by": [],
            },
            (501, 103): {
                "approvals_required": 0,
                "approvals_left": 0,
                "user_has_approved": False,
                "user_can_approve": True,
                "approved_by": [],
            },
            (502, 201): {
                "approvals_required": 1,
                "approvals_left": 1,
                "user_has_approved": False,
                "user_can_approve": True,
                "approved_by": [],
            },
        }

        self.discussions: dict[tuple[int, int], list[dict]] = {
            (501, 101): [
                {
                    "id": "disc_general_1",
                    "individual_note": False,
                    "notes": [
                        {
                            "id": 9001,
                            "type": "DiscussionNote",
                            "body": "Looks good overall, please verify edge cases.",
                            "author": {"id": 99, "username": "reviewer1", "name": "Rev One"},
                            "created_at": "2026-12-10T11:00:00Z",
                            "system": False,
                            "resolvable": True,
                            "resolved": False,
                        }
                    ],
                },
                {
                    "id": "disc_inline_1",
                    "individual_note": False,
                    "notes": [
                        {
                            "id": 9002,
                            "type": "DiffNote",
                            "body": "Check port validation on line 4.",
                            "author": {"id": 99, "username": "reviewer1", "name": "Rev One"},
                            "created_at": "2026-12-10T12:00:00Z",
                            "system": False,
                            "resolvable": True,
                            "resolved": False,
                            "position": {
                                "position_type": "text",
                                "old_path": "src/app.lua",
                                "new_path": "src/app.lua",
                                "new_line": 4,
                            },
                        }
                    ],
                },
                {
                    "id": "disc_sys_1",
                    "individual_note": True,
                    "notes": [
                        {
                            "id": 9003,
                            "type": None,
                            "body": "assigned to @alice",
                            "author": {"id": 42, "username": "alice", "name": "Alice Dev"},
                            "created_at": "2026-12-10T10:30:00Z",
                            "system": True,
                            "resolvable": False,
                            "resolved": False,
                        }
                    ],
                },
                {
                    "id": "disc_bot_1",
                    "individual_note": True,
                    "notes": [
                        {
                            "id": 9004,
                            "type": None,
                            "body": (
                                '<h3><a href="https://gitlab.mock.local/alice/demo-repo/-/merge_requests/101">'
                                '<img src="http://127.0.0.1:9/retrigger.svg?v=2" alt="Retrigger" />'
                                "</a>Confidence Score: 5/5</h3>\n\n"
                                "[![Build](http://127.0.0.1:9/badge.svg)]"
                                "(https://gitlab.mock.local/alice/demo-repo/-/pipelines/8501)All checks passed."
                            ),
                            "author": {"id": 100, "username": "greptile_bot", "name": "Greptile Bot"},
                            "created_at": "2026-12-10T13:00:00Z",
                            "system": False,
                            "resolvable": False,
                            "resolved": False,
                        }
                    ],
                },
                {
                    "id": "disc_sys_2",
                    "individual_note": True,
                    "notes": [
                        {
                            "id": 9005,
                            "type": None,
                            "body": (
                                "added 2 commits\n\n"
                                "<ul><li>aaaa1111...bbbb2222 - 1 commit from branch <code>main</code></li>"
                                "<li>cccc3333 - feat: add tail cap</li></ul>\n\n"
                                "[Compare with previous version](/alice/demo-repo/-/merge_requests/101/diffs?diff_id=9001)"
                            ),
                            "author": {"id": 42, "username": "alice", "name": "Alice Dev"},
                            "created_at": "2026-12-10T14:00:00Z",
                            "system": True,
                            "resolvable": False,
                            "resolved": False,
                        }
                    ],
                },
            ],
            (501, 102): [],
            (501, 103): [],
            (502, 201): [],
        }

        self.diff_version_101 = {
            "id": 9001,
            "base_commit_sha": "1111aaaa00001111aaaa00001111aaaa00001111",
            "start_commit_sha": "2222bbbb00002222bbbb00002222bbbb00002222",
            "head_commit_sha": "aaaa1111bbbb2222cccc3333dddd4444eeee5555",
            "diffs": [
                {
                    "old_path": "src/app.lua",
                    "new_path": "src/app.lua",
                    "new_file": False,
                    "renamed_file": False,
                    "deleted_file": False,
                    "diff": (
                        "--- a/src/app.lua\n"
                        "+++ b/src/app.lua\n"
                        "@@ -1,5 +1,6 @@ local function start(cfg)\n"
                        " local host = cfg.host\n"
                        "-local port = 80\n"
                        "+local port = cfg.port or 443\n"
                        "+local tls = true\n"
                        " return serve(host, port)\n"
                        "@@ -20,3 +21,4 @@ local function banner()\n"
                        " local hdr = 'info'\n"
                        "--- old separator line\n"
                        "+++ new separator line\n"
                        "+return hdr\n"
                    ),
                },
                {
                    "old_path": "src/added.lua",
                    "new_path": "src/added.lua",
                    "new_file": True,
                    "renamed_file": False,
                    "deleted_file": False,
                    "diff": "@@ -0,0 +1,3 @@\n+local M = {}\n+M.version = 1\n+return M\n",
                },
                {
                    "old_path": "src/old.lua",
                    "new_path": "src/new.lua",
                    "new_file": False,
                    "renamed_file": True,
                    "deleted_file": False,
                    "diff": "@@ -1,2 +1,2 @@\n-return 'old'\n+return 'new'\n",
                },
                {
                    "old_path": "src/removed.lua",
                    "new_path": "src/removed.lua",
                    "new_file": False,
                    "renamed_file": False,
                    "deleted_file": True,
                    "diff": "@@ -1,2 +0,0 @@\n-local dead = true\n-return dead\n",
                },
                {
                    "old_path": "assets/logo.bin",
                    "new_path": "assets/logo.bin",
                    "new_file": False,
                    "renamed_file": False,
                    "deleted_file": False,
                    "diff": "Binary files a/assets/logo.bin and b/assets/logo.bin differ\n",
                },
            ],
        }

        self.commits_101 = [
            {
                "id": "c0ffee01aaaa1111bbbb2222cccc3333dddd4444",
                "short_id": "c0ffee01",
                "title": "Add streaming tail buffer",
                "message": "Add streaming tail buffer\n\nKeeps last 512 KiB without hitting buffered body limit.",
                "author_name": "Alice Dev",
                "committed_date": "2026-12-10T14:50:00Z",
            },
            {
                "id": "c0ffee02aaaa1111bbbb2222cccc3333dddd4444",
                "short_id": "c0ffee02",
                "title": "Handle UTF-8 boundary on truncation",
                "message": "Handle UTF-8 boundary on truncation\n\nAvoids partial UTF-8 bytes at head of clipped trace.",
                "author_name": "Alice Dev",
                "committed_date": "2026-12-10T14:20:00Z",
            },
        ]

        self.pipelines_101 = [
            {
                "id": 8001,
                "project_id": 501,
                "status": "failed",
                "ref": "feat/stream-trace",
                "created_at": "2026-12-10T14:55:00Z",
            },
            {
                "id": 8002,
                "project_id": 777,
                "status": "running",
                "ref": "fork/stream-trace",
                "created_at": "2026-12-10T14:30:00Z",
            },
        ]

        self.jobs: dict[tuple[int, int], list[dict]] = {
            (501, 8001): [
                {
                    "id": 9101,
                    "stage": "test",
                    "name": "unit-tests",
                    "status": "failed",
                    "duration": 72,
                    "pipeline": {"id": 8001, "project_id": 501},
                },
                {
                    "id": 9102,
                    "stage": "build",
                    "name": "build-bin",
                    "status": "running",
                    "duration": 15,
                    "pipeline": {"id": 8001, "project_id": 501},
                },
            ],
            (777, 8002): [
                {
                    "id": 9201,
                    "stage": "test",
                    "name": "fork-lint",
                    "status": "success",
                    "duration": 18,
                    "pipeline": {"id": 8002, "project_id": 777},
                },
                {
                    "id": 9202,
                    "stage": "test",
                    "name": "fork-huge-trace",
                    "status": "failed",
                    "duration": 140,
                    "pipeline": {"id": 8002, "project_id": 777},
                },
            ],
            (501, 8501): [
                {
                    "id": 9501,
                    "stage": "deploy",
                    "name": "deploy-staging",
                    "status": "manual",
                    "duration": None,
                    "pipeline": {"id": 8501, "project_id": 501},
                },
                {
                    "id": 9502,
                    "stage": "test",
                    "name": "smoke",
                    "status": "success",
                    "duration": 25,
                    "pipeline": {"id": 8501, "project_id": 501},
                },
            ],
            (501, 8502): [],
        }

        self.project_pipelines: dict[tuple[int, int], dict] = {
            (501, 8501): {
                "id": 8501,
                "project_id": 501,
                "ref": "main",
                "status": "manual",
                "source": "push",
                "sha": "deadbeef11112222333344445555666677778888",
                "duration": 42,
                "user": copy.deepcopy(self.user),
                "web_url": "https://gitlab.mock.local/alice/demo-repo/-/pipelines/8501",
                "created_at": "2026-12-10T15:10:00Z",
                "updated_at": "2026-12-10T15:12:00Z",
            },
            (501, 8502): {
                "id": 8502,
                "project_id": 501,
                "ref": "release/v1",
                "status": "running",
                "source": "web",
                "sha": "cafe123400001111222233334444555566667777",
                "duration": 18,
                "user": copy.deepcopy(self.user),
                "web_url": "https://gitlab.mock.local/alice/demo-repo/-/pipelines/8502",
                "created_at": "2026-12-10T14:50:00Z",
                "updated_at": "2026-12-10T14:55:00Z",
            },
        }

        self.issues: dict[tuple[int, int], dict] = {
            (501, 11): {
                "id": 50111,
                "iid": 11,
                "project_id": 501,
                "title": "Track streaming tail memory ceiling",
                "description": (
                    "Investigate rolling buffer behavior.\n\n"
                    "![issue-leak](http://127.0.0.1:9/issue-leak.png)\n\n"
                    "```sh\necho issue-should-not-have-run\n```"
                ),
                "state": "opened",
                "labels": ["bug", "ci"],
                "author": copy.deepcopy(self.user),
                "assignees": [copy.deepcopy(self.user)],
                "milestone": {"id": 1, "title": "v0.2.0"},
                "user_notes_count": 1,
                "web_url": "https://gitlab.mock.local/alice/demo-repo/-/issues/11",
                "references": {"full": "alice/demo-repo#11"},
                "created_at": "2026-12-09T09:00:00Z",
                "updated_at": "2026-12-10T15:30:00Z",
            },
            (502, 21): {
                "id": 50221,
                "iid": 21,
                "project_id": 502,
                "title": "Platform API rate limit investigation",
                "description": "Cross-project issue in other/platform-api.",
                "state": "opened",
                "labels": ["api"],
                "author": copy.deepcopy(self.user),
                "assignees": [],
                "milestone": None,
                "user_notes_count": 0,
                "web_url": "https://gitlab.mock.local/other/platform-api/-/issues/21",
                "references": {"full": "other/platform-api#21"},
                "created_at": "2026-12-08T09:00:00Z",
                "updated_at": "2026-12-10T11:00:00Z",
            },
        }

        self.issue_discussions: dict[tuple[int, int], list[dict]] = {
            (501, 11): [
                {
                    "id": "iss_disc_1",
                    "individual_note": False,
                    "notes": [
                        {
                            "id": 9601,
                            "type": "DiscussionNote",
                            "body": "Reproduced on large CI job log.",
                            "author": {"id": 99, "username": "reviewer1", "name": "Rev One"},
                            "created_at": "2026-12-10T15:35:00Z",
                            "system": False,
                            "resolvable": False,
                            "resolved": False,
                        }
                    ],
                },
                {
                    "id": "iss_sys_1",
                    "individual_note": True,
                    "notes": [
                        {
                            "id": 9602,
                            "type": None,
                            "body": "added ~bug label",
                            "author": copy.deepcopy(self.user),
                            "created_at": "2026-12-10T15:32:00Z",
                            "system": True,
                            "resolvable": False,
                            "resolved": False,
                        }
                    ],
                },
            ],
            (502, 21): [],
        }
    def resolve_project_id(self, seg: str) -> int | None:
        decoded = unquote(seg)
        if decoded.isdigit():
            return int(decoded)
        for p in self.projects:
            if p["path_with_namespace"].lower() == decoded.lower():
                return p["id"]
        return None


def make_handler(state: MockState):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt: str, *args) -> None:
            return

        def _send_json(self, status: int, payload, extra_headers: dict[str, str] | None = None) -> None:
            raw = json.dumps(payload).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            if extra_headers:
                for k, v in extra_headers.items():
                    self.send_header(k, v)
            self.end_headers()
            self.wfile.write(raw)

        def _send_text(self, status: int, text: str) -> None:
            raw = text.encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "text/plain; charset=utf-8")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        def _read_json_body(self):
            clen = int(self.headers.get("Content-Length", "0") or "0")
            if clen <= 0:
                return None
            raw = self.rfile.read(clen)
            try:
                return json.loads(raw.decode("utf-8"))
            except Exception:
                return raw.decode("utf-8", errors="replace")

        def _handle_control(self, method: str, path: str) -> bool:
            if path == "/__requests" and method == "GET":
                with state.lock:
                    data = copy.deepcopy(state.requests)
                self._send_json(200, data)
                return True
            if path == "/__reset_requests" and method == "POST":
                with state.lock:
                    state.requests.clear()
                self._send_json(200, {"ok": True})
                return True
            if path == "/__rotate_token" and method == "POST":
                body = self._read_json_body() or {}
                new_tok = body.get("token", "")
                with state.lock:
                    state.expected_token = new_tok
                    state.token_gen += 1
                    if state.token_file and body.get("write_file", True):
                        with open(state.token_file, "w", encoding="utf-8") as f:
                            f.write(new_tok + "\n")
                    gen = state.token_gen
                self._send_json(200, {"ok": True, "token_gen": gen})
                return True
            if path == "/__fail_401_once" and method == "POST":
                body = self._read_json_body() or {}
                with state.lock:
                    state.fail_401_remaining = int(body.get("count", 1))
                self._send_json(200, {"ok": True})
                return True
            if path == "/__set_version" and method == "POST":
                body = self._read_json_body() or {}
                with state.lock:
                    state.version = str(body.get("version", "17.8.7-ee"))
                self._send_json(200, {"ok": True, "version": state.version})
                return True
            if path == "/__delay_once" and method == "POST":
                body = self._read_json_body() or {}
                with state.lock:
                    state.delay_rules.append((str(body.get("path_contains", "")), float(body.get("ms", 500)) / 1000.0))
                self._send_json(200, {"ok": True})
                return True
            if path == "/__stats" and method == "GET":
                with state.lock:
                    self._send_json(
                        200,
                        {
                            "requests": len(state.requests),
                            "image_leak_hits": state.image_leak_hits,
                            "token_gen": state.token_gen,
                        },
                    )
                return True
            if path.endswith(".png") or path.endswith(".svg"):
                with state.lock:
                    state.image_leak_hits += 1
                self._send_text(200, "leaked")
                return True
            return False

        def _dispatch(self, method: str) -> None:
            parsed = urlparse(self.path)
            path = parsed.path
            query = {k: v[0] if len(v) == 1 else v for k, v in parse_qs(parsed.query).items()}

            if self._handle_control(method, path):
                return

            body = self._read_json_body() if method in ("POST", "PUT", "PATCH") else None

            # Apply optional one-shot delay outside lock.
            delay_s = 0.0
            with state.lock:
                for idx, (needle, secs) in enumerate(state.delay_rules):
                    if needle in path:
                        delay_s = secs
                        state.delay_rules.pop(idx)
                        break
            if delay_s > 0:
                time.sleep(delay_s)

            # Check auth and record sanitized request metadata (NEVER store Authorization header).
            auth_hdr = self.headers.get("Authorization", "")
            with state.lock:
                expected = "Bearer " + state.expected_token
                force_401 = False
                if state.fail_401_remaining > 0:
                    state.fail_401_remaining -= 1
                    force_401 = True
                auth_ok = (auth_hdr == expected) and (not force_401)
                state.requests.append(
                    {
                        "method": method,
                        "path": path,
                        "query": query,
                        "body": body,
                        "auth_ok": auth_ok,
                        "token_gen": state.token_gen,
                    }
                )
            if not auth_ok:
                self._send_json(401, {"message": "401 Unauthorized"})
                return

            if not path.startswith("/api/v4"):
                self._send_json(404, {"message": "Not Found"})
                return

            rel = path[len("/api/v4") :]

            if method == "GET" and rel == "/user":
                self._send_json(200, state.user)
                return
            if method == "GET" and rel == "/version":
                with state.lock:
                    v = state.version
                self._send_json(200, {"version": v, "revision": "mockrev"})
                return
            if method == "GET" and rel == "/projects":
                q = str(query.get("search", "")).lower()
                items = [p for p in state.projects if q in p["path_with_namespace"].lower()]
                self._send_json(200, items)
                return
            if method == "GET" and rel == "/groups":
                q = str(query.get("search", "")).lower()
                items = [g for g in state.groups if q in g["full_path"].lower()]
                self._send_json(200, items)
                return

            # Global MR list: intentionally omits x-total to verify Prev/Next pagination fallback.
            if method == "GET" and rel == "/merge_requests":
                page = int(query.get("page", "1") or "1")
                with state.lock:
                    all_mrs = list(state.mrs.values())
                filtered = self._filter_mrs(all_mrs, query)
                if page == 1:
                    items = filtered[:2]
                    hdrs = {"x-next-page": "2", "x-prev-page": ""}
                else:
                    items = filtered[2:]
                    hdrs = {"x-next-page": "", "x-prev-page": "1"}
                self._send_json(200, items, hdrs)
                return

            # Global Issues list: intentionally omits x-total to verify Prev/Next pagination fallback.
            if method == "GET" and rel == "/issues":
                with state.lock:
                    all_issues = [copy.deepcopy(it) for it in state.issues.values()]
                filtered = self._filter_issues(all_issues, query)
                self._send_json(200, filtered, {"x-next-page": "", "x-prev-page": ""})
                return

            parts = [p for p in rel.split("/") if p]

            # Group MR list: /groups/<enc>/merge_requests
            if len(parts) == 3 and parts[0] == "groups" and parts[2] == "merge_requests" and method == "GET":
                grp = unquote(parts[1]).lower()
                with state.lock:
                    all_mrs = [
                        m for m in state.mrs.values() if m["references"]["full"].lower().startswith(grp + "/")
                    ]
                filtered = self._filter_mrs(all_mrs, query)
                self._send_json(
                    200,
                    filtered,
                    {"x-total": str(len(filtered)), "x-total-pages": "1", "x-next-page": "", "x-prev-page": ""},
                )
                return

            # Group Issues list: /groups/<enc>/issues
            if len(parts) == 3 and parts[0] == "groups" and parts[2] == "issues" and method == "GET":
                grp = unquote(parts[1]).lower()
                with state.lock:
                    all_issues = [
                        copy.deepcopy(it)
                        for it in state.issues.values()
                        if it["references"]["full"].lower().startswith(grp + "/")
                    ]
                filtered = self._filter_issues(all_issues, query)
                self._send_json(
                    200,
                    filtered,
                    {"x-total": str(len(filtered)), "x-total-pages": "1", "x-next-page": "", "x-prev-page": ""},
                )
                return

            # Project routes: /projects/<ref>/...
            if len(parts) >= 2 and parts[0] == "projects":
                pid = state.resolve_project_id(parts[1])
                if pid is None:
                    self._send_json(404, {"message": "404 Project Not Found"})
                    return

                if len(parts) == 2 and method == "GET":
                    self._send_json(200, {
                        "id": pid,
                        "only_allow_merge_if_pipeline_succeeds": True,
                        "allow_merge_on_skipped_pipeline": pid == 501,
                    })
                    return

                # /projects/<pid>/merge_requests
                if len(parts) == 3 and parts[2] == "merge_requests" and method == "GET":
                    with state.lock:
                        proj_mrs = [copy.deepcopy(m) for (p, _), m in state.mrs.items() if p == pid]
                    filtered = self._filter_mrs(proj_mrs, query)
                    self._send_json(
                        200,
                        filtered,
                        {
                            "x-total": str(len(filtered)),
                            "x-total-pages": "1",
                            "x-next-page": "",
                            "x-prev-page": "",
                        },
                    )
                    return

                # /projects/<pid>/merge_requests/<iid>[/...]
                if len(parts) >= 4 and parts[2] == "merge_requests" and parts[3].isdigit():
                    iid = int(parts[3])
                    key = (pid, iid)
                    with state.lock:
                        mr = state.mrs.get(key)
                    if mr is None:
                        self._send_json(404, {"message": "404 MR Not Found"})
                        return

                    # GET / PUT MR
                    if len(parts) == 4:
                        if method == "GET":
                            with state.lock:
                                res = copy.deepcopy(mr)
                                if query.get("include_rebase_in_progress") == "true":
                                    res["rebase_in_progress"] = key in state.pending_rebases
                                    # Return one in-flight snapshot before the final result.
                                    if key in state.pending_rebases:
                                        state.pending_rebases.remove(key)
                                        if key == (502, 201):
                                            mr["merge_error"] = "Rebase failed. Please rebase locally"
                                        else:
                                            mr["merge_status"] = "can_be_merged"
                                            mr["detailed_merge_status"] = "mergeable"
                                            mr["sha"] = mr["diff_refs"]["head_sha"] = f"{iid:040x}"
                            self._send_json(200, res)
                            return
                        if method == "PUT":
                            with state.lock:
                                cur = state.mrs[key]
                                if isinstance(body, dict):
                                    if "title" in body:
                                        cur["title"] = str(body["title"])
                                        cur["draft"] = cur["title"].lower().startswith("draft:")
                                        cur["work_in_progress"] = cur["draft"]
                                    if body.get("state_event") == "close":
                                        cur["state"] = "closed"
                                    elif body.get("state_event") == "reopen":
                                        cur["state"] = "opened"
                                res = copy.deepcopy(cur)
                            self._send_json(200, res)
                            return

                    sub = parts[4]
                    if sub == "approvals" and len(parts) == 5 and method == "GET":
                        with state.lock:
                            self._send_json(200, copy.deepcopy(state.approvals.get(key, {})))
                        return
                    if sub == "approve" and len(parts) == 5 and method == "POST":
                        with state.lock:
                            ap = state.approvals[key]
                            ap["user_has_approved"] = True
                            if not any(e["user"]["id"] == 42 for e in ap["approved_by"]):
                                ap["approved_by"].append({"user": copy.deepcopy(state.user)})
                            ap["approvals_left"] = max(0, ap["approvals_required"] - len(ap["approved_by"]))
                            res = copy.deepcopy(ap)
                        self._send_json(201, res)
                        return
                    if sub == "unapprove" and len(parts) == 5 and method == "POST":
                        with state.lock:
                            ap = state.approvals[key]
                            ap["user_has_approved"] = False
                            ap["approved_by"] = [e for e in ap["approved_by"] if e["user"]["id"] != 42]
                            ap["approvals_left"] = max(0, ap["approvals_required"] - len(ap["approved_by"]))
                            res = copy.deepcopy(ap)
                        self._send_json(201, res)
                        return
                    if sub == "rebase" and len(parts) == 5 and method == "PUT":
                        with state.lock:
                            state.pending_rebases.add(key)
                        self._send_json(202, {"rebase_in_progress": True})
                        return
                    if sub == "merge" and len(parts) == 5 and method == "PUT":
                        if key == (501, 103):
                            self._send_json(409, {"message": "SHA does not match HEAD of source branch"})
                            return
                        with state.lock:
                            cur = state.mrs[key]
                            if not (isinstance(body, dict) and (body.get("auto_merge") or body.get("merge_when_pipeline_succeeds"))):
                                cur["state"] = "merged"
                            res = copy.deepcopy(cur)
                        self._send_json(200, res)
                        return
                    if sub == "discussions":
                        if len(parts) == 5 and method == "GET":
                            with state.lock:
                                discs = copy.deepcopy(state.discussions.get(key, []))
                            self._send_json(200, discs, {"x-next-page": ""})
                            return
                        if len(parts) == 5 and method == "POST":
                            with state.lock:
                                state.next_disc_id += 1
                                state.next_note_id += 1
                                did = f"disc_new_{state.next_disc_id}"
                                pos = body.get("position") if isinstance(body, dict) else None
                                note = {
                                    "id": state.next_note_id,
                                    "type": "DiffNote" if pos else "DiscussionNote",
                                    "body": str((body or {}).get("body", "")),
                                    "author": copy.deepcopy(state.user),
                                    "created_at": "2026-12-10T16:00:00Z",
                                    "system": False,
                                    "resolvable": True,
                                    "resolved": False,
                                }
                                if pos:
                                    note["position"] = copy.deepcopy(pos)
                                disc = {"id": did, "individual_note": False, "notes": [note]}
                                state.discussions.setdefault(key, []).append(disc)
                                state.mrs[key]["user_notes_count"] += 1
                            self._send_json(201, disc)
                            return
                        if len(parts) == 6 and method == "PUT":
                            did = unquote(parts[5])
                            resolved = bool((body or {}).get("resolved", False))
                            with state.lock:
                                for d in state.discussions.get(key, []):
                                    if d["id"] == did:
                                        for n in d["notes"]:
                                            if n.get("resolvable"):
                                                n["resolved"] = resolved
                                        self._send_json(200, copy.deepcopy(d))
                                        return
                            self._send_json(404, {"message": "Discussion not found"})
                            return
                        if len(parts) == 7 and parts[6] == "notes" and method == "POST":
                            did = unquote(parts[5])
                            with state.lock:
                                for d in state.discussions.get(key, []):
                                    if d["id"] == did:
                                        state.next_note_id += 1
                                        note = {
                                            "id": state.next_note_id,
                                            "type": d["notes"][0].get("type", "DiscussionNote"),
                                            "body": str((body or {}).get("body", "")),
                                            "author": copy.deepcopy(state.user),
                                            "created_at": "2026-12-10T16:05:00Z",
                                            "system": False,
                                            "resolvable": True,
                                            "resolved": False,
                                        }
                                        d["notes"].append(note)
                                        state.mrs[key]["user_notes_count"] += 1
                                        self._send_json(201, note)
                                        return
                            self._send_json(404, {"message": "Discussion not found"})
                            return
                    if sub == "versions":
                        if len(parts) == 5 and method == "GET":
                            if key == (501, 101):
                                self._send_json(
                                    200,
                                    [
                                        {
                                            "id": 9001,
                                            "base_commit_sha": state.diff_version_101["base_commit_sha"],
                                            "start_commit_sha": state.diff_version_101["start_commit_sha"],
                                            "head_commit_sha": state.diff_version_101["head_commit_sha"],
                                        }
                                    ],
                                )
                            else:
                                self._send_json(200, [])
                            return
                        if len(parts) == 6 and parts[5] == "9001" and method == "GET":
                            self._send_json(200, copy.deepcopy(state.diff_version_101))
                            return
                    if sub == "commits" and len(parts) == 5 and method == "GET":
                        items = state.commits_101 if key == (501, 101) else []
                        self._send_json(200, items, {"x-next-page": ""})
                        return
                    if sub == "pipelines" and len(parts) == 5 and method == "GET":
                        items = state.pipelines_101 if key == (501, 101) else []
                        self._send_json(200, items, {"x-next-page": ""})
                        return

                # /projects/<pid>/pipelines (list)
                if len(parts) == 3 and parts[2] == "pipelines" and method == "GET":
                    with state.lock:
                        items = [copy.deepcopy(p) for (pr, _), p in state.project_pipelines.items() if pr == pid]
                    st = query.get("status")
                    ref = query.get("ref")
                    src = query.get("source")
                    if st and st != "all":
                        items = [p for p in items if p.get("status") == st]
                    if ref:
                        items = [p for p in items if p.get("ref") == ref]
                    if src and src != "all":
                        items = [p for p in items if p.get("source") == src]
                    items.sort(key=lambda p: p["id"], reverse=True)
                    self._send_json(
                        200,
                        items,
                        {"x-total": str(len(items)), "x-total-pages": "1", "x-next-page": "", "x-prev-page": ""},
                    )
                    return

                # POST /projects/<pid>/pipeline (singular create pipeline)
                if len(parts) == 3 and parts[2] == "pipeline" and method == "POST":
                    ref_val = str((body or {}).get("ref", "")).strip() if isinstance(body, dict) else ""
                    if not ref_val:
                        self._send_json(400, {"message": "ref is missing"})
                        return
                    with state.lock:
                        state.next_pipeline_id += 1
                        new_id = state.next_pipeline_id
                        proj_path = next((p["path_with_namespace"] for p in state.projects if p["id"] == pid), "alice/demo-repo")
                        created = {
                            "id": new_id,
                            "project_id": pid,
                            "ref": ref_val,
                            "status": "pending",
                            "source": "api",
                            "sha": "f00dbabe99990000111122223333444455556666",
                            "duration": None,
                            "user": copy.deepcopy(state.user),
                            "variables": copy.deepcopy((body or {}).get("variables", [])),
                            "web_url": f"https://gitlab.mock.local/{proj_path}/-/pipelines/{new_id}",
                            "created_at": "2026-12-10T16:10:00Z",
                            "updated_at": "2026-12-10T16:10:00Z",
                        }
                        state.project_pipelines[(pid, new_id)] = created
                        state.jobs[(pid, new_id)] = []
                        res = copy.deepcopy(created)
                    self._send_json(201, res)
                    return

                # GET /projects/<pid>/pipelines/<pipeline_id>
                if len(parts) == 4 and parts[2] == "pipelines" and parts[3].isdigit() and method == "GET":
                    pipe_id = int(parts[3])
                    with state.lock:
                        pipe = state.project_pipelines.get((pid, pipe_id))
                        if pipe is None:
                            for p in state.pipelines_101:
                                if p["id"] == pipe_id and p["project_id"] == pid:
                                    pipe = p
                                    break
                        res = copy.deepcopy(pipe) if pipe is not None else None
                    if res is None:
                        self._send_json(404, {"message": "404 Pipeline Not Found"})
                        return
                    self._send_json(200, res)
                    return

                # /projects/<pid>/pipelines/<pipeline_id>/jobs | retry | cancel
                if len(parts) == 5 and parts[2] == "pipelines" and parts[3].isdigit():
                    pipe_id = int(parts[3])
                    if parts[4] == "jobs" and method == "GET":
                        with state.lock:
                            items = copy.deepcopy(state.jobs.get((pid, pipe_id), []))
                        self._send_json(200, items, {"x-next-page": ""})
                        return
                    if parts[4] == "retry" and method == "POST":
                        with state.lock:
                            pipe = state.project_pipelines.get((pid, pipe_id))
                            if pipe is not None:
                                pipe["status"] = "pending"
                                res = copy.deepcopy(pipe)
                            else:
                                res = {"id": pipe_id, "project_id": pid, "status": "pending"}
                        self._send_json(201, res)
                        return
                    if parts[4] == "cancel" and method == "POST":
                        with state.lock:
                            pipe = state.project_pipelines.get((pid, pipe_id))
                            if pipe is not None:
                                pipe["status"] = "canceled"
                                res = copy.deepcopy(pipe)
                            else:
                                res = {"id": pipe_id, "project_id": pid, "status": "canceled"}
                        self._send_json(200, res)
                        return

                # GET /projects/<pid>/jobs/<job_id>
                if len(parts) == 4 and parts[2] == "jobs" and parts[3].isdigit() and method == "GET":
                    job_id = int(parts[3])
                    with state.lock:
                        found_job = None
                        for (jpid, _), jlist in state.jobs.items():
                            if jpid == pid:
                                for j in jlist:
                                    if j["id"] == job_id:
                                        found_job = copy.deepcopy(j)
                                        break
                    if found_job is None:
                        self._send_json(404, {"message": "404 Job Not Found"})
                        return
                    self._send_json(200, found_job)
                    return

                # /projects/<pid>/jobs/<job_id>/trace | play | retry | cancel
                if len(parts) == 5 and parts[2] == "jobs" and parts[3].isdigit():
                    job_id = int(parts[3])
                    if parts[4] == "trace" and method == "GET":
                        if pid == 777 and job_id == 9202:
                            # Stream >16 MiB trace (17 MiB) to prove rolling 512 KiB tail works past 16 MiB cap!
                            chunk = ("LOG_LINE_" + ("x" * 1010) + "\n").encode("utf-8")
                            marker = "\x1b[32mTAIL_MARKER_END_17MB\x1b[0m\n".encode("utf-8")
                            repeat = (17 * 1024 * 1024) // len(chunk)
                            total_len = repeat * len(chunk) + len(marker)
                            self.send_response(200)
                            self.send_header("Content-Type", "text/plain; charset=utf-8")
                            self.send_header("Content-Length", str(total_len))
                            self.end_headers()
                            batch = chunk * 64
                            full_batches, rem = divmod(repeat, 64)
                            for _ in range(full_batches):
                                self.wfile.write(batch)
                            if rem:
                                self.wfile.write(chunk * rem)
                            self.wfile.write(marker)
                            self.wfile.flush()
                            return
                        if job_id == 9101:
                            self._send_text(
                                200,
                                "\x1b[31mFAIL\x1b[0m unit_test_stream_tail\nAssertion failed at line 42\n",
                            )
                            return
                        if job_id == 9501:
                            self._send_text(
                                200,
                                "\x1b[32mDEPLOY_STAGING_TRACE_OK\x1b[0m\nDeploying release to staging...\n",
                            )
                            return
                        self._send_text(404, "Not found")
                        return
                    if parts[4] == "play" and method == "POST":
                        with state.lock:
                            updated = None
                            for (jpid, pipe_id), jlist in state.jobs.items():
                                if jpid == pid:
                                    for j in jlist:
                                        if j["id"] == job_id:
                                            j["status"] = "pending"
                                            updated = copy.deepcopy(j)
                                            pipe = state.project_pipelines.get((pid, pipe_id))
                                            if pipe is not None and pipe.get("status") == "manual":
                                                pipe["status"] = "running"
                                            break
                        if updated is None:
                            self._send_json(404, {"message": "404 Job Not Found"})
                            return
                        self._send_json(200, updated)
                        return
                    if parts[4] == "retry" and method == "POST":
                        self._send_json(201, {"id": job_id, "project_id": pid, "status": "pending"})
                        return
                    if parts[4] == "cancel" and method == "POST":
                        self._send_json(200, {"id": job_id, "project_id": pid, "status": "canceled"})
                        return

                # /projects/<pid>/issues (GET list, POST create)
                if len(parts) == 3 and parts[2] == "issues":
                    if method == "GET":
                        with state.lock:
                            proj_issues = [copy.deepcopy(it) for (p, _), it in state.issues.items() if p == pid]
                        filtered = self._filter_issues(proj_issues, query)
                        self._send_json(
                            200,
                            filtered,
                            {
                                "x-total": str(len(filtered)),
                                "x-total-pages": "1",
                                "x-next-page": "",
                                "x-prev-page": "",
                            },
                        )
                        return
                    if method == "POST":
                        title = str((body or {}).get("title", "")).strip() if isinstance(body, dict) else ""
                        if not title:
                            self._send_json(400, {"message": "title is missing"})
                            return
                        raw_labels = (body or {}).get("labels", "") if isinstance(body, dict) else ""
                        labels_list = (
                            [s.strip() for s in str(raw_labels).split(",") if s.strip()]
                            if isinstance(raw_labels, str) and raw_labels.strip()
                            else []
                        )
                        with state.lock:
                            state.next_issue_iid += 1
                            new_iid = state.next_issue_iid
                            proj_path = next((p["path_with_namespace"] for p in state.projects if p["id"] == pid), "alice/demo-repo")
                            created = {
                                "id": pid * 100 + new_iid,
                                "iid": new_iid,
                                "project_id": pid,
                                "title": title,
                                "description": str((body or {}).get("description", "")),
                                "state": "opened",
                                "labels": labels_list,
                                "author": copy.deepcopy(state.user),
                                "assignees": [],
                                "milestone": None,
                                "user_notes_count": 0,
                                "web_url": f"https://gitlab.mock.local/{proj_path}/-/issues/{new_iid}",
                                "references": {"full": f"{proj_path}#{new_iid}"},
                                "created_at": "2026-12-10T16:20:00Z",
                                "updated_at": "2026-12-10T16:20:00Z",
                            }
                            state.issues[(pid, new_iid)] = created
                            state.issue_discussions[(pid, new_iid)] = []
                            res = copy.deepcopy(created)
                        self._send_json(201, res)
                        return

                # /projects/<pid>/issues/<iid>[/discussions[/<did>/notes]]
                if len(parts) >= 4 and parts[2] == "issues" and parts[3].isdigit():
                    iid = int(parts[3])
                    key = (pid, iid)
                    with state.lock:
                        iss = state.issues.get(key)
                    if iss is None:
                        self._send_json(404, {"message": "404 Issue Not Found"})
                        return
                    if len(parts) == 4:
                        if method == "GET":
                            with state.lock:
                                self._send_json(200, copy.deepcopy(state.issues[key]))
                            return
                        if method == "PUT":
                            with state.lock:
                                cur = state.issues[key]
                                if isinstance(body, dict):
                                    if body.get("state_event") == "close":
                                        cur["state"] = "closed"
                                    elif body.get("state_event") == "reopen":
                                        cur["state"] = "opened"
                                res = copy.deepcopy(cur)
                            self._send_json(200, res)
                            return
                    if parts[4] == "discussions":
                        if len(parts) == 5 and method == "GET":
                            with state.lock:
                                discs = copy.deepcopy(state.issue_discussions.get(key, []))
                            self._send_json(200, discs, {"x-next-page": ""})
                            return
                        if len(parts) == 5 and method == "POST":
                            with state.lock:
                                state.next_disc_id += 1
                                state.next_note_id += 1
                                did = f"iss_disc_new_{state.next_disc_id}"
                                note = {
                                    "id": state.next_note_id,
                                    "type": "DiscussionNote",
                                    "body": str((body or {}).get("body", "")),
                                    "author": copy.deepcopy(state.user),
                                    "created_at": "2026-12-10T16:25:00Z",
                                    "system": False,
                                    "resolvable": False,
                                    "resolved": False,
                                }
                                disc = {"id": did, "individual_note": False, "notes": [note]}
                                state.issue_discussions.setdefault(key, []).append(disc)
                                state.issues[key]["user_notes_count"] += 1
                            self._send_json(201, disc)
                            return
                        if len(parts) == 7 and parts[6] == "notes" and method == "POST":
                            did = unquote(parts[5])
                            with state.lock:
                                for d in state.issue_discussions.get(key, []):
                                    if d["id"] == did:
                                        state.next_note_id += 1
                                        note = {
                                            "id": state.next_note_id,
                                            "type": "DiscussionNote",
                                            "body": str((body or {}).get("body", "")),
                                            "author": copy.deepcopy(state.user),
                                            "created_at": "2026-12-10T16:26:00Z",
                                            "system": False,
                                            "resolvable": False,
                                            "resolved": False,
                                        }
                                        d["notes"].append(note)
                                        state.issues[key]["user_notes_count"] += 1
                                        self._send_json(201, note)
                                        return
                            self._send_json(404, {"message": "Discussion not found"})
                            return
            self._send_json(404, {"message": f"Unhandled mock route: {method} {path}"})

        def _filter_mrs(self, items: list[dict], query: dict) -> list[dict]:
            st = query.get("state", "opened")
            search = str(query.get("search", "")).lower()
            reviewer = str(query.get("reviewer_username", "")).lower()
            out = []
            for m in items:
                if st != "all" and m["state"] != st:
                    continue
                if search and search not in m["title"].lower() and search not in m["description"].lower():
                    continue
                if reviewer:
                    revs = [r.get("username", "").lower() for r in m.get("reviewers", [])]
                    if reviewer not in revs:
                        continue
                out.append(m)
            order_by = query.get("order_by", "updated_at")
            reverse = query.get("sort", "desc") != "asc"
            if order_by == "title":
                out.sort(key=lambda m: m["title"].lower(), reverse=reverse)
            else:
                out.sort(key=lambda m: m["updated_at"], reverse=reverse)
            return out

        def _filter_issues(self, items: list[dict], query: dict) -> list[dict]:
            st = query.get("state", "opened")
            search = str(query.get("search", "")).lower()
            out = []
            for it in items:
                if st != "all" and it["state"] != st:
                    continue
                if search and search not in it["title"].lower() and search not in it["description"].lower():
                    continue
                out.append(it)
            order_by = query.get("order_by", "updated_at")
            reverse = query.get("sort", "desc") != "asc"
            if order_by == "title":
                out.sort(key=lambda it: it["title"].lower(), reverse=reverse)
            else:
                out.sort(key=lambda it: it["updated_at"], reverse=reverse)
            return out

        def do_GET(self) -> None:
            self._dispatch("GET")

        def do_POST(self) -> None:
            self._dispatch("POST")

        def do_PUT(self) -> None:
            self._dispatch("PUT")

    return Handler


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--token", default="mock-token-v1")
    parser.add_argument("--token-file", default=None)
    parser.add_argument("--port-file", default=None)
    args = parser.parse_args()

    state = MockState(args.token, args.token_file)
    server = ThreadingHTTPServer(("127.0.0.1", 0), make_handler(state))
    port = server.server_address[1]
    if args.port_file:
        with open(args.port_file, "w", encoding="utf-8") as f:
            f.write(str(port) + "\n")
    print(f"PORT={port}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
