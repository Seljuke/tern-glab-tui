#!/usr/bin/env python3
"""Mock GitLab REST API v4 server for isolated tern-glab-tui E2E verification.

Binds strictly to 127.0.0.1:0, serves realistic fixtures with separate irreversible MRs,
supports streaming >16 MiB job traces, token rotation/401 tests, and delayed responses,
and NEVER stores or returns raw Authorization headers in /__requests.
"""

from __future__ import annotations

import argparse
import os
import copy
import json
import re
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, unquote, urlparse

VALID_ISSUE_ORDER_BY = frozenset({
    "created_at",
    "updated_at",
    "priority",
    "due_date",
    "relative_position",
    "label_priority",
    "milestone",
    "milestone_due",
    "popularity",
    "weight",
    "title",
    "iid",
})


def _query_values(query: dict, *keys: str) -> list[str]:
    out: list[str] = []
    for key in keys:
        raw = query.get(key)
        if raw is None:
            continue
        if isinstance(raw, list):
            out.extend(str(part) for part in raw)
        else:
            out.append(str(raw))
    return [s.strip() for s in out if s.strip()]


def _query_label_values(query: dict, *keys: str) -> list[str]:
    out: list[str] = []
    for part in _query_values(query, *keys):
        out.extend(s.strip() for s in part.split(",") if s.strip())
    return out


def _query_scalar(query: dict, key: str) -> str:
    raw = query.get(key)
    if raw is None:
        return ""
    if isinstance(raw, list):
        return str(raw[0]) if raw else ""
    return str(raw)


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
        self.issue_paginate_enabled: bool = False
        self.issue_pagination_keys: list[tuple[int, int]] = []
        self.swarm_workflow: str | None = None
        self.swarm_original_mr: dict | None = None
        self.swarm_issues: dict[tuple[int, int], dict] = {}
        self.swarm_issue_labels: dict[int, list[str]] = {}
        self.swarm_board_case: str | None = None
        self.swarm_issue_reads = 0
        self.swarm_recheck_release = threading.Event()
        self._init_fixtures()
    def _init_fixtures(self) -> None:
        self.user = {
            "id": 42,
            "username": "alice",
            "name": "Alice Dev",
        }
        self.projects = [
            {"id": 501, "path_with_namespace": "alice/demo-repo", "name": "demo-repo", "default_branch": "main",
             "web_url": "https://gitlab.mock.local/alice/demo-repo"},
            {"id": 502, "path_with_namespace": "other/platform-api", "name": "platform-api", "default_branch": "main",
             "web_url": "https://gitlab.mock.local/other/platform-api"},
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
                "target_project_id": 501,
                "source_project_id": 501,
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
            # Closed fixture for Status sort: older than every open fixture so
            # default updated_at desc keeps it last, and invisible to the
            # default state=opened list.
            (502, 77): {
                "id": 50277,
                "iid": 77,
                "project_id": 502,
                "title": "Closed platform API cleanup",
                "description": "Closed cross-project issue in other/platform-api.",
                "state": "closed",
                "labels": ["api"],
                "author": copy.deepcopy(self.user),
                "assignees": [{"id": 43, "username": "bruno", "name": "Bruno"}],
                "milestone": None,
                "user_notes_count": 0,
                "web_url": "https://gitlab.mock.local/other/platform-api/-/issues/77",
                "references": {"full": "other/platform-api#77"},
                "created_at": "2026-12-01T09:00:00Z",
                "updated_at": "2026-12-01T09:00:00Z",
            },
            # Hostile title: quotes, command substitution and a newline. The
            # agent prompt must be built only from validated fields, so none
            # of this text may reach the prompt or be executed.
            (501, 99): {
                "id": 50199,
                "iid": 99,
                "project_id": 501,
                "title": 'Hostile "title" $(touch "$SANDBOX/pwned")\nsecond line',
                "description": "Hostile title fixture for agent prompt injection checks.",
                "state": "opened",
                "labels": ["hostile"],
                "author": copy.deepcopy(self.user),
                "assignees": [],
                "milestone": None,
                "user_notes_count": 0,
                "web_url": "https://gitlab.mock.local/alice/demo-repo/-/issues/99",
                "references": {"full": "alice/demo-repo#99"},
                "created_at": "2026-12-10T16:00:00Z",
                "updated_at": "2026-12-10T16:00:00Z",
            },
            # Multi-issue Swarm fixtures (Task 5). Titles must never appear in
            # agent prompt, flags, swarm state JSON, or omp log.
            (501, 156): {
                "id": 501156,
                "iid": 156,
                "project_id": 501,
                "title": "PLANTED_TITLE_MULTI_SECRET_alpha",
                "description": "Multi-issue swarm fixture A.",
                "state": "opened",
                "labels": ["swarm-multi"],
                "author": copy.deepcopy(self.user),
                "assignees": [copy.deepcopy(self.user)],
                "milestone": None,
                "user_notes_count": 0,
                "web_url": "https://gitlab.mock.local/alice/demo-repo/-/issues/156",
                "references": {"full": "alice/demo-repo#156"},
                "created_at": "2026-12-11T10:00:00Z",
                "updated_at": "2026-12-11T10:00:00Z",
            },
            (501, 158): {
                "id": 501158,
                "iid": 158,
                "project_id": 501,
                "title": "PLANTED_TITLE_MULTI_SECRET_beta",
                "description": "Multi-issue swarm fixture B.",
                "state": "opened",
                "labels": ["swarm-multi"],
                "author": copy.deepcopy(self.user),
                "assignees": [copy.deepcopy(self.user)],
                "milestone": None,
                "user_notes_count": 0,
                "web_url": "https://gitlab.mock.local/alice/demo-repo/-/issues/158",
                "references": {"full": "alice/demo-repo#158"},
                "created_at": "2026-12-11T10:01:00Z",
                "updated_at": "2026-12-11T10:01:00Z",
            },
            (501, 160): {
                "id": 501160,
                "iid": 160,
                "project_id": 501,
                "title": "PLANTED_TITLE_MULTI_SECRET_gamma",
                "description": "Multi-issue swarm fixture C.",
                "state": "opened",
                "labels": ["swarm-multi"],
                "author": copy.deepcopy(self.user),
                "assignees": [copy.deepcopy(self.user)],
                "milestone": None,
                "user_notes_count": 0,
                "web_url": "https://gitlab.mock.local/alice/demo-repo/-/issues/160",
                "references": {"full": "alice/demo-repo#160"},
                "created_at": "2026-12-11T10:02:00Z",
                "updated_at": "2026-12-11T10:02:00Z",
            },
        }


        # Optional bulk open issues for multi-mark / paging e2e (MOCK_MANY_ISSUES=1).
        if os.environ.get("MOCK_MANY_ISSUES") == "1":
            # Top up project 501 to 30 open issues total (keep planted multi fixtures).
            existing = {iid for (pid, iid) in self.issues if pid == 501}
            iid = 200
            while len(existing) < 30:
                if iid not in existing:
                    self.issues[(501, iid)] = {
                        "id": 501000 + iid,
                        "iid": iid,
                        "project_id": 501,
                        "title": f"Bulk open issue #{iid} for multi-mark paging",
                        "description": f"MOCK_MANY_ISSUES fixture {iid}.",
                        "state": "opened",
                        "labels": ["bulk"],
                        "author": copy.deepcopy(self.user),
                        "assignees": [],
                        "milestone": None,
                        "user_notes_count": 0,
                        "web_url": f"https://gitlab.mock.local/alice/demo-repo/-/issues/{iid}",
                        "references": {"full": f"alice/demo-repo#{iid}"},
                        "created_at": "2026-12-12T10:00:00Z",
                        "updated_at": f"2026-12-12T{10 + (iid % 10):02d}:00:00Z",
                    }
                    existing.add(iid)
                iid += 1
                if iid > 500:
                    break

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

        # --- Swarm-workflow fixtures (Task 2) ---
        # closed_by: (pid, issue iid) -> MRs closing that issue (empty = none).
        self.closed_by: dict[tuple[int, int], list[dict]] = {
            # Issue 11 closed by merged MR 101 (target main); other project MRs only.
            (501, 11): [
                {
                    "id": 10101,
                    "iid": 101,
                    "project_id": 501,
                    "title": "Add streaming trace support",
                    "state": "merged",
                    "source_branch": "feat/streaming-trace",
                    "target_branch": "main",
                    "author": {"id": 42, "username": "alice", "name": "Alice Dev"},
                    "labels": [],
                    "created_at": "2026-12-08T09:00:00Z",
                    "updated_at": "2026-12-10T11:00:00Z",
                },
            ],
            (501, 156): [],
            (501, 158): [
                {
                    "id": 10102,
                    "iid": 102,
                    "project_id": 501,
                    "target_project_id": 501,
                    "title": "Ready to merge feature",
                    "state": "closed",
                    "source_branch": "feat/merge-target",
                    "target_branch": "main",
                    "author": {"id": 42, "username": "alice", "name": "Alice Dev"},
                    "labels": [],
                    "created_at": "2026-12-08T10:00:00Z",
                    "updated_at": "2026-12-10T14:00:00Z",
                },
            ],
        }
        # related_merge_requests: (pid, issue iid) -> MRs related to that issue.
        self.related_merge_requests: dict[tuple[int, int], list[dict]] = {
            (501, 11): [
                {
                    "id": 10101,
                    "iid": 101,
                    "project_id": 501,
                    "title": "Add streaming trace support",
                    "state": "merged",
                    "source_branch": "feat/streaming-trace",
                    "target_branch": "main",
                    "author": {"id": 42, "username": "alice", "name": "Alice Dev"},
                    "labels": [],
                    "created_at": "2026-12-08T09:00:00Z",
                    "updated_at": "2026-12-10T11:00:00Z",
                },
            ],
            (501, 158): [],
        }
        # GraphQL relatedBranches: (pid, iid) -> (nodes, next_page) pages.
        # first=1 yields one page with hasNextPage=true, second page yields rest.
        self.related_branches_pages: dict[tuple[int, int], list[list[dict]]] = {
            (501, 11): [
                [
                    {
                        "name": "feat/streaming-trace",
                        "comparePath": "alice/demo-repo/-/compare/feat%2Fstreaming-trace...main",
                    },
                ],
                [
                    {
                        "name": "fix/streaming-followup",
                        "comparePath": "alice/demo-repo/-/compare/fix%2Fstreaming-followup...main",
                    },
                ],
            ],
        }
        # GraphQL fullPath override for mismatch tests (set via control endpoint).
        self.graphql_fullpath_override: str | None = None
        # GraphQL workItemUpdate error injection (set via control endpoint).
        self.graphql_workitem_error: str | None = None
        # workItemUpdate failures should never be retried; count POSTs.
        self.graphql_workitem_update_attempts = 0
        # When true, the features.development.relatedBranches path returns no
        # connection (capability gap) while the legacy widgets path still works.
        self.features_unsupported = False
        # Capability-error modes for the features document:
        #   "undefinedField" -> top-level GraphQL error with
        #     extensions.code == "undefinedField" naming `features`
        #     (legacy fallback eligible);
        #   "auth" -> top-level auth error (fallback must NOT fire).
        self.features_error_mode: str | None = None
        # Paginated REST fixtures: closed_by for (501, 11) spans two pages;
        # related_merge_requests for (501, 156) spans two pages of closed, unmerged MRs.
        self.closed_by_paged: dict[tuple[int, int], list[list[dict]]] = {
            (501, 11): [
                [
                    {
                        "id": 10101,
                        "iid": 101,
                        "project_id": 501,
                        "title": "Add streaming trace support",
                        "state": "merged",
                        "source_branch": "feat/streaming-trace",
                        "target_branch": "main",
                        "author": {"id": 42, "username": "alice", "name": "Alice Dev"},
                        "labels": [],
                        "created_at": "2026-12-08T09:00:00Z",
                        "updated_at": "2026-12-10T11:00:00Z",
                    },
                ],
                [
                    {
                        "id": 10103,
                        "iid": 103,
                        "project_id": 501,
                        "title": "Stale SHA merge conflict check",
                        "state": "merged",
                        "source_branch": "feat/sha-conflict",
                        "target_branch": "main",
                        "author": {"id": 42, "username": "alice", "name": "Alice Dev"},
                        "labels": [],
                        "created_at": "2026-12-07T10:00:00Z",
                        "updated_at": "2026-12-10T13:00:00Z",
                    },
                ],
            ],
        }
        self.related_mrs_paged: dict[tuple[int, int], list[list[dict]]] = {
            (501, 156): [
                [
                    {
                        "id": 10101,
                        "iid": 101,
                        "project_id": 501,
                        "target_project_id": 501,
                        "title": "Add streaming trace support",
                        "state": "closed",
                        "source_branch": "feat/streaming-trace",
                        "target_branch": "main",
                        "author": {"id": 42, "username": "alice", "name": "Alice Dev"},
                        "labels": [],
                        "created_at": "2026-12-08T09:00:00Z",
                        "updated_at": "2026-12-10T11:00:00Z",
                    },
                ],
                [
                    {
                        "id": 10102,
                        "iid": 102,
                        "project_id": 501,
                        "target_project_id": 501,
                        "title": "Ready to merge feature",
                        "state": "closed",
                        "source_branch": "feat/merge-target",
                        "target_branch": "main",
                        "author": {"id": 42, "username": "alice", "name": "Alice Dev"},
                        "labels": [],
                        "created_at": "2026-12-08T10:00:00Z",
                        "updated_at": "2026-12-10T14:00:00Z",
                    },
                ],
            ],
        }

    SWARM_LABELS = [
        {"id": 7101, "name": "Ready", "color": "#428bca"},
        {"id": 7102, "name": "Doing", "color": "#d9534f"},
        {"id": 7103, "name": "swarm-multi", "color": "#5cb85c"},
    ]

    def set_swarm_workflow(self, mode: str | None) -> None:
        if self.swarm_original_mr is not None:
            self.mrs[(501, 101)] = self.swarm_original_mr
            self.swarm_original_mr = None
        self.swarm_workflow = mode
        self.swarm_issues.clear()
        self.set_swarm_board_case(None)
        if mode == "wide":
            for iid in range(300, 325):
                issue = {
                    **self.issues[(501, 156)],
                    "id": 501000 + iid,
                    "iid": iid,
                    "title": f"Workflow cap #{iid}",
                    "description": "Bulk Swarm admission fixture.",
                    "web_url": f"https://gitlab.mock.local/alice/demo-repo/-/issues/{iid}",
                    "references": {"full": f"alice/demo-repo#{iid}"},
                    "updated_at": f"2026-12-12T10:{324 - iid:02d}:00Z",
                }
                self.swarm_issues[(501, iid)] = issue
        iids = range(300, 325) if mode == "wide" else (156, 158, 160) if mode else ()
        self.swarm_issue_labels = {iid: ["Ready", "swarm-multi"] for iid in iids}

    def set_swarm_board_case(self, board_case: str | None) -> None:
        self.swarm_recheck_release.set()
        self.swarm_recheck_release = threading.Event()
        self.swarm_issue_reads = 0
        self.swarm_board_case = board_case

    def issue_fixture(self, key: tuple[int, int]) -> dict | None:
        return self.swarm_issues.get(key) or self.issues.get(key)

    # Dedicated 54–56 overlay: replace only the selected issues' relations.
    # In mixed mode, #156 is held on page 2, #158 is eligible, #160 is existing work.
    def swarm_relation_pages(self, key: tuple[int, int], relation: str) -> list[list[dict]] | None:
        pid, iid = key
        if pid != 501 or iid not in self.swarm_issue_labels:
            return None
        held = self.swarm_workflow == "all-held" or (self.swarm_workflow == "mixed" and iid == 156)
        verify_only = self.swarm_workflow == "all-verify-only" or (self.swarm_workflow == "verify-lead" and iid == 156)
        existing = self.swarm_workflow == "mixed" and iid == 160
        history = self.swarm_workflow == "mixed" and iid in (158, 160) and relation == "related_merge_requests"
        if not (((held or verify_only) and relation == "closed_by") or history):
            return [[]]
        mr = {
            "id": 12000 + iid,
            "iid": iid,
            "project_id": pid,
            "source_project_id": pid,
            "target_project_id": pid,
            "source_branch": f"fix/fixture-{iid}",
            "target_branch": "main" if held else "dev",
            "state": "opened" if existing else "merged",
            "title": f"Fixture merge request {iid}",
        }
        if history:
            # Mere mentions, one predating the issue and one newer. Only
            # #160 also has live work, deliberately on the following page.
            past = [
                {**mr, "id": 18000 + iid, "iid": 600 + iid, "state": "merged", "merged_at": "2026-11-01T00:00:00Z"},
                {**mr, "id": 19000 + iid, "iid": 700 + iid, "state": "merged", "merged_at": "2026-12-15T00:00:00Z"},
            ]
            return [past, [mr]] if existing else [past]
        if iid != 156:
            return [[mr]]
        # The first page has only an abandoned MR; only the next page
        # supplies integration evidence. GitLab need not return an empty page.
        abandoned = {
            **mr,
            "id": mr["id"] + 1000,
            "iid": mr["iid"] + 1000,
            "source_branch": f"fix/abandoned-{iid}",
            "state": "closed",
        }
        return [[abandoned], [mr]]

    def swarm_label_update(self, variables: dict, inp: dict) -> dict:
        # Called with the state lock held. Only the fixed, ID-only mutation
        # is supported; neither the issue scope nor labels come from names.
        widget = inp.get("labelsWidget")
        key = next(
            ((501, iid) for iid in self.swarm_issue_labels if inp["id"] == self.issue_work_item_gid(501, iid)),
            None,
        )
        labels = {f"gid://gitlab/Label/{label['id']}": label["name"] for label in self.SWARM_LABELS}
        if set(variables) != {"input"} or key is None or not isinstance(widget, dict):
            return {"errors": ["Invalid work item label update"], "workItem": None}
        if not widget or set(widget) - {"addLabelIds", "removeLabelIds"}:
            return {"errors": ["Only label ID differentials are supported"], "workItem": None}
        added, removed = widget.get("addLabelIds", []), widget.get("removeLabelIds", [])
        if not isinstance(added, list) or not isinstance(removed, list) or any(
            not isinstance(gid, str) or gid not in labels for gid in added + removed
        ):
            return {"errors": ["Unknown label ID"], "workItem": None}
        _, iid = key
        names = self.swarm_issue_labels[iid]
        for gid in removed:
            if labels[gid] in names:
                names.remove(labels[gid])
        for gid in added:
            if labels[gid] not in names:
                names.append(labels[gid])
        return {
            "errors": [],
            "workItem": {"id": inp["id"], "iid": str(iid), "project": {"fullPath": self.projects[0]["path_with_namespace"]}},
        }

    def issue_work_item_gid(self, pid: int, iid: int) -> str:
        issue = self.issue_fixture((pid, iid))
        return f"gid://gitlab/WorkItem/{issue['id'] if issue is not None else pid * 1000 + iid}"

    def resolve_project_id(self, seg: str) -> int | None:
        decoded = unquote(seg)
        if decoded.isdigit():
            return int(decoded)
        for p in self.projects:
            if p["path_with_namespace"].lower() == decoded.lower():
                return p["id"]
        return None

    MR_FILTER_FIXTURE_PROJECT = {
        "id": 503,
        "path_with_namespace": "alice/filter-demo",
        "name": "filter-demo",
        "default_branch": "main",
        "web_url": "https://gitlab.mock.local/alice/filter-demo",
    }

    def _mr_filter_fixture_mrs(self) -> dict[tuple[int, int], dict]:
        alice = {"id": 42, "username": "alice", "name": "Alice Dev"}
        bruno = {"id": 43, "username": "bruno", "name": "Bruno"}

        def make(
            iid: int,
            title: str,
            draft: bool,
            author: dict,
            assignees: list[dict],
            reviewers: list[dict],
            labels: list[str],
            milestone: dict | None,
            source_branch: str,
            target_branch: str,
            updated_at: str,
            state: str = "opened",
        ) -> dict:
            sha = f"{iid:040x}"
            return {
                "id": 503000 + iid,
                "iid": iid,
                "project_id": 503,
                "target_project_id": 503,
                "source_project_id": 503,
                "title": title,
                "description": f"MR filter fixture !{iid}.",
                "state": state,
                "draft": draft,
                "work_in_progress": draft,
                "has_conflicts": False,
                "merge_status": "can_be_merged",
                "detailed_merge_status": "mergeable",
                "source_branch": source_branch,
                "target_branch": target_branch,
                "sha": sha,
                "diff_refs": {
                    "base_sha": f"{iid + 1000:040x}",
                    "start_sha": f"{iid + 2000:040x}",
                    "head_sha": sha,
                },
                "squash": False,
                "force_remove_source_branch": False,
                "user_notes_count": 0,
                "changes_count": "1",
                "author": copy.deepcopy(author),
                "assignees": [copy.deepcopy(u) for u in assignees],
                "reviewers": [copy.deepcopy(u) for u in reviewers],
                "labels": list(labels),
                "milestone": copy.deepcopy(milestone),
                "head_pipeline": None,
                "web_url": f"https://gitlab.mock.local/alice/filter-demo/-/merge_requests/{iid}",
                "references": {"full": f"alice/filter-demo!{iid}"},
                "created_at": updated_at,
                "updated_at": updated_at,
            }

        return {
            (503, 301): make(
                301, "Docs draft update", True, alice, [bruno], [alice], ["docs"],
                {"id": 3, "title": "v0.2.0"}, "docs/update", "dev", "2026-12-10T16:05:00Z",
            ),
            (503, 302): make(
                302, "Fix parser bug", False, alice, [alice], [bruno], ["bug"],
                None, "fix/parser", "main", "2026-12-10T16:04:00Z",
            ),
            (503, 303): make(
                303, "Feature gateway", False, bruno, [], [], ["api"],
                {"id": 4, "title": "v1.0.0"}, "feat/gateway", "main", "2026-12-10T16:03:00Z",
            ),
            (503, 304): make(
                304, "Chore cleanup", False, bruno, [alice], [alice], ["docs", "api"],
                {"id": 4, "title": "v1.0.0"}, "chore/cleanup", "dev", "2026-12-10T16:02:00Z",
            ),
            (503, 305): make(
                305, "Closed hotfix", False, alice, [], [bruno], ["bug"],
                None, "hotfix/urgent", "main", "2026-12-10T16:01:00Z", state="closed",
            ),
        }

    def set_mr_filter_fixtures(self, enabled: bool) -> list[int]:
        if enabled:
            if not any(p["id"] == 503 for p in self.projects):
                self.projects.append(copy.deepcopy(self.MR_FILTER_FIXTURE_PROJECT))
            fixtures = self._mr_filter_fixture_mrs()
            for key in [k for k in self.mrs if k[0] == 503]:
                self.mrs.pop(key, None)
            self.mrs.update(fixtures)
            return [301, 302, 303, 304, 305]
        for key in [k for k in self.mrs if k[0] == 503]:
            self.mrs.pop(key, None)
        for key in [k for k in self.approvals if k[0] == 503]:
            self.approvals.pop(key, None)
        self.projects = [p for p in self.projects if p["id"] != 503]
        return []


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
            if path == "/__swarm_workflow" and method == "POST":
                body = self._read_json_body()
                if not isinstance(body, dict) or len(body) != 1:
                    self._send_json(400, {"message": "Expected one Swarm workflow control"})
                    return True
                with state.lock:
                    if "mode" in body and body["mode"] in (
                        None, "mixed", "all-held", "all-verify-only", "verify-lead", "wide", "eligible", "unsupported",
                    ):
                        state.set_swarm_workflow(body["mode"])
                    elif (state.swarm_workflow and state.swarm_original_mr is None
                          and isinstance(refs := body.get("mr_refs"), list) and len(refs) == 2
                          and all(isinstance(ref, str) and re.fullmatch("[0-9a-f]{40}", ref) for ref in refs)):
                        base, head = refs
                        state.swarm_original_mr = state.mrs[(501, 101)]
                        state.mrs[(501, 101)] = {
                            **state.swarm_original_mr, "sha": head, "source_branch": "dev",
                            "diff_refs": {"base_sha": base, "start_sha": base, "head_sha": head},
                        }
                    elif state.swarm_workflow and body.get("board_case") in ("manual", "cancel", "rest", "graphql"):
                        state.set_swarm_board_case(body["board_case"])
                    elif state.swarm_workflow and body.get("release_read") is True:
                        state.swarm_recheck_release.set()
                    else:
                        self._send_json(400, {"message": "Unknown Swarm workflow fixture or control"})
                        return True
                self._send_json(200, {"ok": True})
                return True
            if path == "/__reset_requests" and method == "POST":
                with state.lock:
                    state.requests.clear()
                self._send_json(200, {"ok": True})
                return True
            if path == "/__mr_filter_fixtures" and method == "POST":
                body = self._read_json_body() or {}
                if not isinstance(body, dict):
                    body = {}
                enabled = body.get("enabled") is True
                with state.lock:
                    iids = state.set_mr_filter_fixtures(enabled)
                if enabled:
                    self._send_json(200, {"enabled": True, "iids": iids})
                else:
                    self._send_json(200, {"enabled": False})
                return True
            if path == "/__issue_pagination" and method == "POST":
                body = self._read_json_body() or {}
                if not isinstance(body, dict):
                    body = {}
                if body.get("enabled") is True:
                    try:
                        count = int(body.get("count", 50))
                    except (TypeError, ValueError):
                        count = 50
                    count = max(2, min(100, count))
                    with state.lock:
                        if not state.issue_pagination_keys:
                            for k in range(1, count + 1):
                                pid = 501 if k % 2 == 1 else 502
                                iid = 9000 + k
                                proj_path = "alice/demo-repo" if pid == 501 else "other/platform-api"
                                updated_at = f"2027-01-01T{(k // 60):02d}:{(k % 60):02d}:00Z"
                                state.issues[(pid, iid)] = {
                                    "id": pid * 100000 + iid,
                                    "iid": iid,
                                    "project_id": pid,
                                    "title": f"Paging fixture issue {k:03d}",
                                    "description": "Paging regression fixture.",
                                    "state": "opened",
                                    "labels": ["paging"],
                                    "author": copy.deepcopy(state.user),
                                    "assignees": [],
                                    "milestone": None,
                                    "user_notes_count": 0,
                                    "web_url": f"https://gitlab.mock.local/{proj_path}/-/issues/{iid}",
                                    "references": {"full": f"{proj_path}#{iid}"},
                                    "created_at": updated_at,
                                    "updated_at": updated_at,
                                }
                                state.issue_pagination_keys.append((pid, iid))
                        state.issue_paginate_enabled = True
                        iids_desc = [
                            state.issues[key]["iid"]
                            for key in sorted(
                                state.issue_pagination_keys,
                                key=lambda key: state.issues[key]["updated_at"],
                                reverse=True,
                            )
                        ]
                    self._send_json(
                        200,
                        {"enabled": True, "count": len(state.issue_pagination_keys), "iids_desc": iids_desc},
                    )
                    return True
                with state.lock:
                    for key in state.issue_pagination_keys:
                        state.issues.pop(key, None)
                    state.issue_pagination_keys = []
                    state.issue_paginate_enabled = False
                self._send_json(200, {"enabled": False})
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
            if path == "/__set_graphql_fullpath" and method == "POST":
                body = self._read_json_body() or {}
                with state.lock:
                    state.graphql_fullpath_override = body.get("fullPath")
                self._send_json(200, {"ok": True})
                return True
            if path == "/__set_workitem_error" and method == "POST":
                body = self._read_json_body() or {}
                with state.lock:
                    state.graphql_workitem_error = body.get("error")
                self._send_json(200, {"ok": True})
                return True
            if path == "/__set_features_unsupported" and method == "POST":
                body = self._read_json_body() or {}
                with state.lock:
                    state.features_unsupported = bool(body.get("unsupported", False))
                self._send_json(200, {"ok": True})
                return True
            if path == "/__set_features_error" and method == "POST":
                body = self._read_json_body() or {}
                with state.lock:
                    state.features_error_mode = body.get("mode") or None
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

        def _handle_graphql(self, body) -> None:
            if not isinstance(body, dict):
                self._send_json(400, {"errors": [{"message": "GraphQL body must be a JSON object"}]})
                return
            query_text = str(body.get("query", ""))
            variables = body.get("variables") if isinstance(body.get("variables"), dict) else {}
            op_name = str(body.get("operationName", "") or "")
            if "workItemUpdate" in query_text or op_name == "workItemUpdate":
                with state.lock:
                    state.graphql_workitem_update_attempts += 1
                    err_msg = state.graphql_workitem_error
                if err_msg:
                    self._send_json(200, {"errors": [{"message": err_msg}]})
                    return
                inp = variables.get("input") if isinstance(variables.get("input"), dict) else {}
                # Strict schema: only {id, labelsWidget, statusWidget} allowed.
                allowed = {"id", "labelsWidget", "statusWidget"}
                extra = sorted(set(inp) - allowed)
                if extra:
                    self._send_json(200, {"errors": [{"message": f"Unknown WorkItemUpdateInput field(s): {', '.join(extra)}"}]})
                    return
                # Exactly one widget; GIDs must be existing-ID shapes.
                has_labels = "labelsWidget" in inp
                has_status = "statusWidget" in inp
                if has_labels == has_status:
                    self._send_json(200, {"errors": [{"message": "workItemUpdate requires exactly one of labelsWidget or statusWidget"}]})
                    return
                import re as _re
                if not _re.fullmatch(r"gid://gitlab/WorkItem/\d+", str(inp.get("id", ""))):
                    self._send_json(200, {"errors": [{"message": "workItemUpdate id must be a WorkItem GID"}]})
                    return
                with state.lock:
                    swarm_update = state.swarm_label_update(variables, inp) if state.swarm_workflow else None
                if swarm_update is not None:
                    self._send_json(200, {"data": {"workItemUpdate": swarm_update}})
                    return
                self._send_json(200, {
                    "data": {
                        "workItemUpdate": {
                            "errors": [],
                            "workItem": {
                                "id": inp.get("id"),
                                "iid": variables.get("iid"),
                                "project": {"fullPath": variables.get("fullPath")},
                            },
                        }
                    }
                })
                return
            if "workItemIdentity" in query_text or "workItem(" in query_text and "relatedBranches" not in query_text:
                # Return the project identity fields selected by the fixed read.
                fp = variables.get("fullPath") or ""
                try:
                    iid = int(variables.get("iid"))
                except (TypeError, ValueError):
                    iid = -1
                pid = None
                for p in state.projects:
                    if p["path_with_namespace"].lower() == str(fp).lower():
                        pid = p["id"]
                        break
                if pid is None or state.issue_fixture((pid, iid)) is None:
                    self._send_json(200, {"data": {"namespace": {"fullPath": fp, "workItem": None}}})
                    return
                if pid == 501 and iid == 158 and state.swarm_board_case == "graphql":
                    self._send_json(200, {
                        "errors": [{"message": "Field 'workItem' doesn't exist on type 'Namespace'"}], "data": None,
                    })
                    return
                reported_fp = state.graphql_fullpath_override or fp
                project = {"fullPath": reported_fp}
                if re.search(r"\bproject\s*\{[^}]*\bid\b", query_text):
                    project["id"] = f"gid://gitlab/Project/{pid}"
                self._send_json(200, {
                    "data": {
                        "namespace": {
                            "fullPath": reported_fp,
                            "workItem": {
                                "id": state.issue_work_item_gid(pid, iid),
                                "iid": iid,
                                "project": project,
                            },
                        }
                    }
                })
                return
            if "relatedBranches" in query_text or op_name == "relatedBranches":
                fp = variables.get("fullPath") or variables.get("projectPath") or ""
                try:
                    iid = int(variables.get("iid"))
                except (TypeError, ValueError):
                    iid = -1
                pid = None
                for p in state.projects:
                    if p["path_with_namespace"].lower() == str(fp).lower():
                        pid = p["id"]
                        break
                if pid is None:
                    self._send_json(200, {"data": {"namespace": None}})
                    return
                if pid == 501 and iid == 160 and state.swarm_workflow == "unsupported":
                    field = "widgets" if "widgets" in query_text else "features"
                    self._send_json(200, {
                        "errors": [{
                            "message": f"Field '{field}' doesn't exist on type 'WorkItem'",
                            "extensions": {"code": "undefinedField", "fieldName": field, "type": "WorkItem"},
                        }],
                        "data": None,
                    })
                    return
                if state.features_error_mode == "undefinedField" and "widgets" not in query_text:
                    self._send_json(200, {
                        "errors": [
                            {
                                "message": "Field 'features' doesn't exist on type 'WorkItem'",
                                "extensions": {
                                    "code": "undefinedField",
                                    "fieldName": "features",
                                    "type": "WorkItem",
                                },
                            }
                        ],
                        "data": None,
                    })
                    return
                if state.features_error_mode == "auth" and "widgets" not in query_text:
                    self._send_json(200, {
                        "errors": [{"message": "401 Unauthorized"}],
                        "data": None,
                    })
                    return
                with state.lock:
                    if pid == 501 and iid in state.swarm_issue_labels:
                        pages = [[{"name": "fix/issue-160"}]] if iid == 160 and state.swarm_workflow == "verify-lead" else []
                    else:
                        pages = state.related_branches_pages.get((pid, iid), [])
                    after = variables.get("after")
                    if after:
                        m = re.match(r"page-(\d+)", str(after))
                        idx = int(m.group(1)) if m else 1
                    else:
                        idx = 0
                    if idx < 0 or idx >= len(pages):
                        nodes, has_next, end_cursor = [], False, None
                    else:
                        nodes = copy.deepcopy(pages[idx])
                        has_next = idx + 1 < len(pages)
                        end_cursor = f"page-{idx + 1}"
                    reported_fp = state.graphql_fullpath_override or fp
                    project = {"fullPath": reported_fp}
                    if re.search(r"\bproject\s*\{[^}]*\bid\b", query_text):
                        project["id"] = f"gid://gitlab/Project/{pid}"
                    compare_selected = re.search(r"\bnodes\s*\{[^}]*\bcomparePath\b", query_text)
                    for node in nodes:
                        if compare_selected:
                            node.setdefault("comparePath", None)
                        else:
                            node.pop("comparePath", None)
                    wi_payload = {
                        "id": state.issue_work_item_gid(pid, iid),
                        "iid": iid,
                        "project": project,
                    }
                    if "widgets" in query_text and "WorkItemWidgetDevelopment" in query_text:
                        # Legacy document: serve the widgets inline fragment.
                        widget = {
                            "relatedBranches": {
                                "nodes": nodes,
                                "pageInfo": {"hasNextPage": has_next, "endCursor": end_cursor},
                            },
                        }
                        if re.search(r"\bwidgets\s*\{\s*__typename\b", query_text):
                            widget["__typename"] = "WorkItemWidgetDevelopment"
                        wi_payload["widgets"] = [widget]
                    elif state.features_unsupported:
                        # features.development path unsupported: no connection.
                        wi_payload["features"] = {"development": None}
                    else:
                        wi_payload["features"] = {
                            "development": {
                                "relatedBranches": {
                                    "nodes": nodes,
                                    "pageInfo": {"hasNextPage": has_next, "endCursor": end_cursor},
                                }
                            }
                        }
                    self._send_json(200, {"data": {"namespace": {"workItem": wi_payload}}})
                return
            self._send_json(200, {"errors": [{"message": f"Unsupported GraphQL operation: {op_name or query_text[:40]}"}]})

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

            rel = path[len("/api/v4") :] if path.startswith("/api/v4") else path

            # GraphQL lives at /api/graphql (outside /api/v4); handle before the v4 guard.
            if method == "POST" and path == "/api/graphql":
                return self._handle_graphql(body)
            if not path.startswith("/api/v4"):
                self._send_json(404, {"message": "Not Found"})
                return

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
                if self._reject_invalid_issue_order_by(query):
                    return
                with state.lock:
                    all_issues = [copy.deepcopy(it) for it in state.issues.values()]
                filtered = self._filter_issues(all_issues, query)
                self._send_issue_list_response(filtered, query, {"x-next-page": "", "x-prev-page": ""})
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
                if self._reject_invalid_issue_order_by(query):
                    return
                grp = unquote(parts[1]).lower()
                with state.lock:
                    all_issues = [
                        copy.deepcopy(it)
                        for it in state.issues.values()
                        if it["references"]["full"].lower().startswith(grp + "/")
                    ]
                filtered = self._filter_issues(all_issues, query)
                self._send_issue_list_response(
                    filtered,
                    query,
                    {"x-total": str(len(filtered)), "x-total-pages": "1", "x-next-page": "", "x-prev-page": ""},
                )
                return

            # Group Labels list: /groups/<id-or-enc-path>/labels
            if len(parts) == 3 and parts[0] == "groups" and parts[2] == "labels" and method == "GET":
                ref = unquote(parts[1]).lower()
                group = next(
                    (g for g in state.groups if str(g["id"]) == ref or g["full_path"].lower() == ref),
                    None,
                )
                if group is None:
                    self._send_json(404, {"message": "404 Group Not Found"})
                    return
                prefix = group["full_path"].lower() + "/"
                with state.lock:
                    names = {
                        label
                        for it in state.issues.values()
                        if it["references"]["full"].lower().startswith(prefix)
                        for label in it.get("labels", [])
                        if isinstance(label, str) and label
                    }
                    names |= {
                        label
                        for m in state.mrs.values()
                        if m["references"]["full"].lower().startswith(prefix)
                        for label in m.get("labels", [])
                        if isinstance(label, str) and label
                    }
                items = [
                    {"id": 6000 + idx, "name": name, "color": "#6699cc"}
                    for idx, name in enumerate(sorted(names), start=1)
                ]
                self._send_json(
                    200,
                    items,
                    {"x-next-page": "", "x-total": str(len(items)), "x-total-pages": "1"},
                )
                return

            if state.swarm_workflow and method == "GET" and parts == ["groups", "alice", "boards"]:
                self._send_json(200, [], {"x-next-page": ""})
                return

            # Project routes: /projects/<ref>/...
            if len(parts) >= 2 and parts[0] == "projects":
                pid = state.resolve_project_id(parts[1])
                if pid is None:
                    self._send_json(404, {"message": "404 Project Not Found"})
                    return

                if len(parts) == 2 and method == "GET":
                    project = {
                        "id": pid,
                        "default_branch": "main",
                        "only_allow_merge_if_pipeline_succeeds": True,
                        "allow_merge_on_skipped_pipeline": pid == 501,
                    }
                    fixture = next((p for p in state.projects if p["id"] == pid), None)
                    if fixture is not None:
                        project.update(fixture)
                    self._send_json(200, project)
                    return

                if state.swarm_workflow and pid == 501 and len(parts) == 3 and method == "GET":
                    if parts[2] == "labels":
                        self._send_json(200, state.SWARM_LABELS, {"x-next-page": ""})
                        return
                    if parts[2] == "boards":
                        if state.swarm_board_case == "rest":
                            self._send_json(404, {"message": "404 Issue boards unavailable"})
                            return
                        self._send_json(200, [{
                            "id": 41,
                            "name": "Issue workflow",
                            "lists": [
                                {"id": n, "label": label, "position": n - 1}
                                for n, label in enumerate(state.SWARM_LABELS[:2], start=1)
                            ],
                        }], {"x-next-page": ""})
                        return

                # /projects/<pid>/labels (the Swarm board branch above stays fixed).
                if len(parts) == 3 and parts[2] == "labels" and method == "GET":
                    with state.lock:
                        names = {
                            label
                            for (p, _), it in state.issues.items()
                            if p == pid
                            for label in it.get("labels", [])
                            if isinstance(label, str) and label
                        }
                        names |= {
                            label
                            for (p, _), m in state.mrs.items()
                            if p == pid
                            for label in m.get("labels", [])
                            if isinstance(label, str) and label
                        }
                    if pid == 501:
                        names |= {"bug", "ci", "ui", "docs"}
                    items = [
                        {"id": 6000 + idx, "name": name, "color": "#6699cc"}
                        for idx, name in enumerate(sorted(names), start=1)
                    ]
                    self._send_json(
                        200,
                        items,
                        {"x-next-page": "", "x-total": str(len(items)), "x-total-pages": "1"},
                    )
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
                        if self._reject_invalid_issue_order_by(query):
                            return
                        with state.lock:
                            source = state.swarm_issues if state.swarm_workflow == "wide" and pid == 501 else state.issues
                            proj_issues = [copy.deepcopy(it) for (p, _), it in source.items() if p == pid]
                        filtered = self._filter_issues(proj_issues, query)
                        self._send_issue_list_response(
                            filtered,
                            query,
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
                        iss = state.issue_fixture(key)
                    if iss is None:
                        self._send_json(404, {"message": "404 Issue Not Found"})
                        return
                    if len(parts) == 5 and method == "GET" and parts[4] in ("closed_by", "related_merge_requests"):
                        relation = parts[4]
                        if key == (501, 156) and state.swarm_workflow == "unsupported" and relation == "closed_by":
                            self._send_json(404, {"message": "404 Closed-by merge requests unavailable"})
                            return
                        with state.lock:
                            pages = state.swarm_relation_pages(key, relation)
                            if pages is None:
                                paged = state.closed_by_paged if relation == "closed_by" else state.related_mrs_paged
                                pages = paged.get(key)
                            if pages is not None:
                                page = max(1, int(query.get("page", "1") or "1"))
                                if page > len(pages):
                                    self._send_json(200, [], {"x-next-page": "", "x-prev-page": ""})
                                    return
                                hdrs = {"x-next-page": str(page + 1) if page < len(pages) else "", "x-prev-page": str(page - 1) if page > 1 else ""}
                                self._send_json(200, copy.deepcopy(pages[page - 1]), hdrs)
                                return
                            relations = state.closed_by if relation == "closed_by" else state.related_merge_requests
                            self._send_json(200, copy.deepcopy(relations.get(key, [])))
                        return
                    if len(parts) == 4:
                        if method == "GET":
                            release = None
                            with state.lock:
                                issue = copy.deepcopy(iss)
                                if key == (501, 158) and state.swarm_board_case in ("manual", "cancel"):
                                    state.swarm_issue_reads += 1
                                    if state.swarm_issue_reads == 2:
                                        # The first read let the host choose Ready → Doing;
                                        # model a manual move or hold its recheck for pane close.
                                        if state.swarm_board_case == "manual":
                                            state.swarm_issue_labels[iid] = ["In review", "swarm-multi"]
                                        else:
                                            release = state.swarm_recheck_release
                                if pid == 501 and iid in state.swarm_issue_labels:
                                    issue["labels"] = state.swarm_issue_labels[iid][:]
                            if release is not None:
                                release.wait(8)
                            self._send_json(200, issue)
                            return
                        if method == "PUT":
                            with state.lock:
                                cur = iss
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
            st = _query_scalar(query, "state") or "opened"
            search = _query_scalar(query, "search").lower()
            scope = _query_scalar(query, "scope").lower()
            required_labels = _query_label_values(query, "labels")
            excluded_labels = _query_label_values(query, "not[labels]")
            author = _query_scalar(query, "author_username").lower()
            not_author = _query_scalar(query, "not[author_username]").lower()
            assignees = [
                v.lower()
                for v in _query_values(query, "assignee_username", "assignee_username[]")
            ]
            not_assignees = [
                v.lower()
                for v in _query_values(
                    query, "not[assignee_username]", "not[assignee_username][]"
                )
            ]
            reviewers = [
                v.lower()
                for v in _query_values(query, "reviewer_username", "reviewer_username[]")
            ]
            not_reviewers = [
                v.lower()
                for v in _query_values(
                    query, "not[reviewer_username]", "not[reviewer_username][]"
                )
            ]
            milestone = _query_scalar(query, "milestone")
            not_milestone = _query_scalar(query, "not[milestone]")
            source_branch = _query_scalar(query, "source_branch")
            target_branch = _query_scalar(query, "target_branch")
            draft_raw = _query_scalar(query, "draft").lower()
            wip_raw = _query_scalar(query, "wip").lower()
            me = state.user
            me_id = me.get("id")
            me_username = str(me.get("username", "")).lower()
            out = []
            for m in items:
                if st != "all" and m["state"] != st:
                    continue
                if search and search not in m["title"].lower() and search not in m["description"].lower():
                    continue
                if scope == "created_by_me":
                    m_author = m.get("author") or {}
                    if not (
                        (me_id is not None and m_author.get("id") == me_id)
                        or str(m_author.get("username", "")).lower() == me_username
                    ):
                        continue
                elif scope == "assigned_to_me":
                    if not any(
                        (me_id is not None and u.get("id") == me_id)
                        or str(u.get("username", "")).lower() == me_username
                        for u in m.get("assignees", [])
                    ):
                        continue
                elif scope == "review_requested":
                    if not any(
                        (me_id is not None and u.get("id") == me_id)
                        or str(u.get("username", "")).lower() == me_username
                        for u in m.get("reviewers", [])
                    ):
                        continue
                mlabels = set(m.get("labels", []))
                if required_labels and not all(label in mlabels for label in required_labels):
                    continue
                if excluded_labels and any(label in mlabels for label in excluded_labels):
                    continue
                author_name = str((m.get("author") or {}).get("username", "")).lower()
                if author and author_name != author:
                    continue
                if not_author and author_name == not_author:
                    continue
                m_assignees = [
                    str(u.get("username", "")).lower() for u in m.get("assignees", [])
                ]
                if assignees and not any(u in m_assignees for u in assignees):
                    continue
                if not_assignees and any(u in m_assignees for u in not_assignees):
                    continue
                m_reviewers = [
                    str(u.get("username", "")).lower() for u in m.get("reviewers", [])
                ]
                if reviewers and not any(u in m_reviewers for u in reviewers):
                    continue
                if not_reviewers and any(u in m_reviewers for u in not_reviewers):
                    continue
                ms = m.get("milestone")
                title = str(ms.get("title", "")) if isinstance(ms, dict) else ""
                if milestone:
                    low = milestone.lower()
                    if low == "none":
                        if ms is not None:
                            continue
                    elif low == "any":
                        if ms is None:
                            continue
                    elif title != milestone:
                        continue
                if not_milestone:
                    low = not_milestone.lower()
                    if low == "none":
                        if ms is None:
                            continue
                    elif low == "any":
                        if ms is not None:
                            continue
                    elif title == not_milestone:
                        continue
                if source_branch and m.get("source_branch") != source_branch:
                    continue
                if target_branch and m.get("target_branch") != target_branch:
                    continue
                is_draft = bool(m.get("draft") or m.get("work_in_progress"))
                if draft_raw in ("true", "false"):
                    want = draft_raw == "true"
                    if is_draft != want:
                        continue
                if wip_raw in ("yes", "no"):
                    want = wip_raw == "yes"
                    if is_draft != want:
                        continue
                out.append(m)
            order_by = _query_scalar(query, "order_by") or "updated_at"
            reverse = _query_scalar(query, "sort") != "asc"
            if order_by == "title":
                out.sort(key=lambda m: m["title"].lower(), reverse=reverse)
            else:
                out.sort(key=lambda m: m["updated_at"], reverse=reverse)
            return out

        def _reject_invalid_issue_order_by(self, query: dict) -> bool:
            ob = query.get("order_by", "updated_at")
            if isinstance(ob, list):
                ob = ob[0] if ob else "updated_at"
            if ob is None or ob == "":
                ob = "updated_at"
            if ob not in VALID_ISSUE_ORDER_BY:
                self._send_json(400, {"message": "400 Bad Request: order_by does not have a valid value"})
                return True
            return False

        def _filter_issues(self, items: list[dict], query: dict) -> list[dict]:
            st = _query_scalar(query, "state") or "opened"
            search = _query_scalar(query, "search").lower()
            raw_labels = query.get("labels", "")
            label_parts: list[str] = []
            if isinstance(raw_labels, list):
                for part in raw_labels:
                    label_parts.extend(str(part).split(","))
            elif raw_labels:
                label_parts.extend(str(raw_labels).split(","))
            required_labels = [s.strip() for s in label_parts if s.strip()]
            excluded_labels = _query_label_values(query, "not[labels]")
            out = []
            for it in items:
                if st != "all" and it["state"] != st:
                    continue
                if search and search not in it["title"].lower() and search not in it["description"].lower():
                    continue
                issue_labels = set(it.get("labels", []))
                if required_labels and not all(label in issue_labels for label in required_labels):
                    continue
                if excluded_labels and any(label in issue_labels for label in excluded_labels):
                    continue
                out.append(it)
            order_by = _query_scalar(query, "order_by") or "updated_at"
            reverse = _query_scalar(query, "sort") != "asc"
            if order_by == "title":
                out.sort(key=lambda it: it["title"].lower(), reverse=reverse)
            elif order_by == "created_at":
                out.sort(key=lambda it: it["created_at"], reverse=reverse)
            elif order_by == "iid":
                out.sort(key=lambda it: it["iid"], reverse=reverse)
            else:
                out.sort(key=lambda it: it["updated_at"], reverse=reverse)
            return out

        def _send_issue_list_response(self, filtered: list[dict], query: dict, base_headers: dict) -> None:
            if not state.issue_paginate_enabled:
                self._send_json(200, filtered, base_headers)
                return
            try:
                per_page = int(query.get("per_page", "25") or 25)
            except (TypeError, ValueError):
                per_page = 25
            per_page = max(1, per_page)
            try:
                page = int(query.get("page", "1") or 1)
            except (TypeError, ValueError):
                page = 1
            page = max(1, page)
            start = (page - 1) * per_page
            items = filtered[start : start + per_page]
            total = len(filtered)
            total_pages = (total + per_page - 1) // per_page
            next_p = str(page + 1) if start + per_page < total else ""
            prev_p = str(page - 1) if page > 1 else ""
            self._send_json(
                200,
                items,
                {
                    "x-total": str(total),
                    "x-total-pages": str(total_pages),
                    "x-next-page": next_p,
                    "x-prev-page": prev_p,
                },
            )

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
