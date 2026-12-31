# Swarm Workflow Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add deterministic GitLab preflight, launch-scoped board writes on first real `implement` start, and a main-only `swarm_finalize` gate for every Swarm launch.

**Architecture:** Host-side preflight (`plugin/lib/swarm_preflight.luau`, REST via `plugin/lib/gitlab.luau`, fixed GraphQL via a typed adapter) runs on the `take` after model pick, before prep/worktree; typed eligible+verifyOnly subsets only cross the host→window→`shell_argv`→TS seam. Board writes go through a monotonic mailbox published by the omp extension from accepted `task:subagent:lifecycle` `started` events on exact registered `implement` nodes; the host revalidates trust/pin/project/subset and performs fixed ID-only mutations. Finalization is a pure gate (`omp/swarm/logic/finalize.ts`) bound to terminal node results and the actual diff snapshot.

**Tech Stack:** Luau (Tern plugin), TypeScript (`bun test`, `bun:test`), GitLab REST v4 + GraphQL, `scripts/test-multi-issue-pure.sh`, `scripts/test-e2e.sh`.

**Spec:** `docs/specs/2026-12-28-swarm-workflow-design.md`.

## Global Constraints

- omp ≥ 19.8.14, Tern ≥ 1.0.4. No new daemon; no credentials outside existing host/Tern profile; no new network surface in extension or front-end.
- Selected Swarm stays 2..24 (UI/ordinary Work unchanged); triage may reduce the eligible subset. Triaged route accepts 1..24 eligible only; verify-only never in `implement`.
- No commit/push/MR/merge without explicit later request; no label/column creation; no `add_labels` string fallback. **No product commits in this plan** — director verifies artifacts first.
- Priority: incomplete/conflicting → `held`; then provisional verify-only (same-project `closed_by` merged MR into current default, metadata only, real read-only verify after launch); then live existing work; then merged off-default → `held`; then eligible.
- Preflight after model pick, before prep and first worktree; `state.luau:2610/:2640` take seam; `plugin/lib/gitlab.luau` trusted-host/pin on every read/write.
- Tests never depend on GitLab network; RED must be an assertion on observable behavior (module present, behavior absent), never syntax/module-missing or source-text grep.
- Prior uncommitted workspace preserved intact: no staging, committing, resetting, or stashing of original files. Execution worktree is created from HEAD, then the five pending files (`README.md`, `plugin/host.luau`, `plugin/lib/state.luau`, `plugin/lib/view_issues.luau`, `scripts/test-e2e.sh`) are copied in as an unchanged baseline; all work happens there.

## Dependency graph

`1 ∥ 2 → 3 → 4`; `3 → 5` (both touch `omp/swarm/index.ts` — run sequentially, never in parallel); `6` last. Tasks 1 and 2 are independent because Task 1 consumes an injected accessor table; they may run in parallel only if Task 1 owns `scripts/test-multi-issue-pure.sh` and the pure-harness test fixtures and Task 2 never edits that script. Integration fixture updates in `tests/mock_gitlab.py` coordinate with Task 3.

## Review Focus

- Contradictory signals (live MR/branch + merged-default) misclassified as verify-only or eligible — Task 1 fixture → `held`, no spawn.
- Pin active with group board silently used — Task 4 fixture with pin → only project boards considered.
- Mailbox written on non-`implement`, duplicate, or cancelled start — Task 3 fixture → one attempt, no write.
- Manual later state overwritten by stale board read — Task 4 fresh-read mismatch fixture → no write, divergence reported.
- Worker calling `swarm_finalize` or stale diff accepted as ready — Task 5 worker-origin + changed-diff fixtures → rejected/blocked.

---

### Task 1: Preflight classification (pure, host-side)

**Review:** per-task — authentication

**Files:**
- Create: `plugin/lib/swarm_preflight.luau`
- Modify: `scripts/test-multi-issue-pure.sh` (owned by Task 1: copy `swarm_preflight.luau` into the harness plugin-root), `tests/multi_issue_pure_check/**`, `tests/swarm_luau_check/**` (owned pure-harness fixtures; migrate mocks to inject accessor tables)

**Interfaces:**
- Consumes: injected table `{ get_project, closed_by, related_merge_requests, related_branches, get_issue }` (real accessors in Task 2).
- Produces: `classify_issue(fixture) -> { kind = "eligible" | "verifyOnly" | "existingWork" | "held", reason = string }` and `preflight_project(fixture) -> { ok, global_error?, results }`. Global fail = trusted-host/pin or project-level auth/identity/default/read failure; per-issue error/unsupported relation/scan exhaustion → that issue `held`.

- [ ] **Step 1: Write failing tests** — fixtures: (a) merged `closed_by` into current default → `verifyOnly`; (b) merged into non-default → `held`; (c) open `related_merge_requests` → `existingWork`; (d) both live and merged-default → `held`; (e) closed-unmerged only, complete scans, no live links → `eligible`; (f) closed-unmerged with confirmed live relation and complete nonconflicting scans → `existingWork`; (g) one issue fetch error → that issue `held`, sibling `eligible`; (h) project default read failure → global fail; (i) `closed_by` credential failure → `held`; (j) scan exhaustion → `held`.
- [ ] **Step 2: Run to verify failure** — `bash scripts/test-multi-issue-pure.sh`. Expected: FAIL by assertion (scaffold module returns `nil` kind; no syntax/module error).
- [ ] **Step 3: Implement** `classify_issue` in spec priority order, pure over injected tables; outputs carry IDs/reasons only, no GitLab text/URLs.
- [ ] **Step 4: Run tests** — `bash scripts/test-multi-issue-pure.sh`. Expected: PASS.

### Task 2: GitLab accessors + fixed typed GraphQL adapter

**Review:** per-task — authentication

**Files:**
- Modify: `plugin/lib/gitlab.luau` (REST), Create: `plugin/lib/graphql.luau` (typed adapter)
- Modify: `tests/mock_gitlab.py` (fixture data for `closed_by`, `related_merge_requests`, `/api/graphql` relatedBranches + `workItemUpdate`; coordinate integration fixture updates with Task 3). Do not edit `scripts/test-multi-issue-pure.sh` (owned by Task 1).

**Interfaces:**
- Consumes: `M.request` (pin/trust) for REST; existing authenticated transport from `auth` for GraphQL.
- Produces: `M.closed_by(host, project_ref, iid, cb)`, `M.related_merge_requests(host, project_ref, iid, cb)`, `M.related_branches(host, project_ref, iid, cb)` (REST documented `related_branches` first, capability-gated; else GraphQL). `graphql.luau`: `M.graphql_query(host, op, variables, cb)` accepting **only** fixed operation names (`relatedBranches`, `workItemUpdate`) — no generic query entry; validates returned `fullPath`/iid against the request, trust/pin checked before any network, no automatic write retry.

- [ ] **Step 1: Write failing tests via mock endpoint data** — mock returns fixture payloads; assert observable outcomes (classification inputs, mutation request body IDs, pin refusal with zero fetch hits), not query source text. Include: capability-off REST path → unsupported; GraphQL `fullPath` mismatch → failure; payload error on `workItemUpdate` → reported, no retry.
- [ ] **Step 2: Run to verify failure** — `bash scripts/test-multi-issue-pure.sh` for copied pure modules (Task 1-owned harness). Expected: FAIL by assertion on returned fixture values. Live host mock accessor behavior runs through the new `E2E_GROUPS=54-56 bash scripts/test-e2e.sh` group (Task 6).
- [ ] **Step 3: Implement** REST accessors through `M.request`; GraphQL adapter over the existing authenticated transport to `/api/graphql`, finite pagination/timeout, errors surfaced.
- [ ] **Step 4: Run tests** — `bash scripts/test-multi-issue-pure.sh`. Expected: PASS.

### Task 3: Handshake — take → window → shell_argv → TS, plus mailbox

**Review:** per-task — concurrency

**Files:**
- Modify: `plugin/host.luau`, `plugin/lib/state.luau` (take seam), `plugin/window.luau` (`multi_flags` at ~line 977), `plugin/lib/shell_argv.luau` (`append_swarm_command`), `omp/swarm/index.ts` (flag parsing + lifecycle `started` branch), `omp/swarm/logic/multi_plan.ts`, `omp/swarm/logic/worktree_create.ts`, `omp/swarm/logic/multi_guard.ts`, `omp/swarm/logic/path_guard.ts` (fetched-default read-only verify-only worktrees; existing dirty branch is never reused as verify-only), Create: `omp/swarm/logic/mailbox.ts`, Test: `omp/swarm/logic/mailbox.test.ts`, `omp/swarm/logic/multi_plan.test.ts`, `omp/swarm/logic/worktree_create.test.ts`, `omp/swarm/logic/multi_guard.test.ts`, `omp/swarm/logic/path_guard.test.ts`

**Interfaces:**
- Consumes: Task 1 `preflight_project`; `agent_started` handling; `applyLifecycleEvent` (`omp/swarm/logic/lifecycle.ts`).
- Produces: take reply gains `swarm_eligible` and `swarm_verify_only` (sorted unique integer iids, ≤24, no titles/text/URLs). Window appends `--swarm-issues <eligible CSV>` + `--swarm-triaged` (only on triaged route; without it, `--swarm-issues` stays 2..24), omitting `--swarm-verify-only` when there are no verify IDs (otherwise `--swarm-verify-only <verifyOnly CSV>`). TS: `--swarm-triaged` allows 1..24 in `--swarm-issues`; `multi_plan` rejects verify-only iids in `implement` nodes and binds verify-only worktrees to the fetched default, read-only, never piggybacking on an eligible dirty branch; existing `worktree_create.ts` and guards (`multi_guard.ts`, `path_guard.ts`) handle existing dirty branches without reusing them. Mailbox payload is only `{ v: 1, iids: number[], terminal?: true }` (sorted unique IDs, ≤24, ≤4 KiB) at the generated existing swarm-state directory keyed by launch id, atomic tmp+rename, monotonic set from accepted `task:subagent:lifecycle` `started` on exact current registered `implement` nodes; host-owned registration on confirmed `agent_started`; drain before closing/cleanup. Host and project come only from the stored confirmed launch (no new raw host/project flags); the state file is not authority. Both halves reject empty requests and iids outside the eligible subset.

- [ ] **Step 1: Write failing tests** — `mailbox.test.ts`: (a) `started` on `implement` publishes iid; (b) duplicate start → single entry, one attempt; (c) `investigate`/`verify` start → no write; (d) cancelled start → no write; (e) iid outside eligible subset → dropped; (f) empty/non-subset request rejected; (g) unload/expiry clears snapshot; (h) atomic write leaves no partial file and payload is only `{ v, iids, terminal? }` within sorted-unique/≤24/≤4 KiB limits; (i) drain before closing. `multi_plan.test.ts`: verify-only in `implement` rejected; triaged route accepts 1 eligible; untriaged route rejects 1; verify-only never reuses an existing dirty branch; `worktree_create.ts`/guards keep verify-only worktrees at fetched default read-only.
- [ ] **Step 2: Run to verify failure** — `bun test omp/swarm/logic/mailbox.test.ts omp/swarm/logic/multi_plan.test.ts`. Expected: FAIL by assertion.
- [ ] **Step 3: Implement** host take (preflight after model pick, before prep/worktree; preserve excluded marks; min-eligible lead; 0 eligible → summary, no spawn), window/`shell_argv` flags (omit `--swarm-verify-only` when empty), TS parsing/validation, lifecycle hook, mailbox writer/reader validation (reject empty/non-subset at both halves), bounded TTL, cleanup on origin close/unload/explicit terminal after drain.
- [ ] **Step 4: Run focused tests** — `bun test omp/swarm/logic/mailbox.test.ts omp/swarm/logic/multi_plan.test.ts omp/swarm/logic/worktree_create.test.ts omp/swarm/logic/multi_guard.test.ts omp/swarm/logic/path_guard.test.ts omp/swarm/logic/lifecycle.test.ts`. Expected: PASS.
- [ ] **Step 5: Run existing suites** — `bash scripts/test-multi-issue-pure.sh`; `E2E_GROUPS=49-52 bash scripts/test-e2e.sh`; `E2E_GROUPS=53 bash scripts/test-e2e.sh`. Expected: PASS.

### Task 4: Host board wiring — poll, read, ID-only mutation

**Review:** per-task — concurrency

**Files:**
- Create: `plugin/lib/swarm_board.luau`
- Modify: `plugin/host.luau` (mailbox polling/registration), `plugin/lib/gitlab.luau` (board list/read accessors if missing: project boards, group boards, current labels/membership)

**Interfaces:**
- Consumes: Task 2 GraphQL adapter; Task 3 mailbox snapshot; board list APIs (project boards; group boards only when unpinned and applicable).
- Produces: `apply_board_transition(host, project_ref, iid, mailbox) -> { ok, written, reason }`. Host polls the mailbox file (existing timer pattern, no daemon), revalidates host/pin/project/subset per entry, one attempt per iid. Label-backed: `workItemUpdate` `labelsWidget { addLabelIds, removeLabelIds }` by existing global ID only; status-backed only with documented, compatible existing `WorkItemsStatusesStatusID`. Destination resolution collapses only identical destination/workflow IDs; multiple distinct equally eligible label/status candidates → skip with feedback. Fresh membership/label read; predecessor only positively known (backlog/ready in same board/workflow; unlabelled known backlog may add only); unknown/done/review/manual later → no write; unrelated labels intact. No server CAS: re-read after write, report divergence, never rollback. No dependence on draw file or credentials beyond existing profile.

- [ ] **Step 1: Write failing tests** — (a) single Doing label adds by ID, removes only known predecessor; (b) two distinct Doing destinations → skip; (c) pin active → group board ignored; (d) fresh read shows Done/manual later → no write; (e) GraphQL payload error / 403 → not retried, no write; (f) status-backed without verified ID → no write; (g) state changes between read and write → re-read reports divergence; (h) mailbox iid outside subset or empty mailbox → rejected/dropped by host validation.
- [ ] **Step 2: Run to verify failure** — `bash scripts/test-multi-issue-pure.sh`. Expected: FAIL by assertion.
- [ ] **Step 3: Implement** `swarm_board.luau` + host polling/registration with fixed host GraphQL operations only, trust/pin re-check per write; host/project come only from the stored confirmed launch (no new raw host/project flags; state file is not authority).
- [ ] **Step 4: Run tests** — `bash scripts/test-multi-issue-pure.sh`. Expected: PASS.

### Task 5: `swarm_finalize` gate and diff snapshot

**Review:** per-task — concurrency

**Files:**
- Create: `omp/swarm/logic/finalize.ts`, `omp/swarm/logic/diff_snapshot.ts`
- Modify: `plugin/lib/state.luau` (finalize instruction), `omp/swarm/index.ts` (register `swarm_finalize`, main-only authority)

**Interfaces:**
- Consumes: `lifecycle.ts` node terminal states; existing worktree paths from `swarm_plan`.
- Produces: `swarm_finalize(plan, results, diffSnapshot) -> { state: "pending" | "ready" | "blocked", reasons: string[], dispositions }` — IDs/enum only, no URLs/titles. Runtime state independent of teardown; optional limited draw enum only. Ready scope = admitted set (eligible + verify-only) with relevant terminals/checks present and current read-only diff snapshot (base/head correct per issue/MR; staged+unstaged+non-ignored untracked vs baseline; preexisting labelled; no `git add`/commits; rename sides normalized). MR policy: no MR/commit/push/merge — report describes the MR to open. Overlap requires structured orchestrator disposition + evidence; unresolved/unverified integration blocks `ready`. Superseded failed attempts not blockers; unresolved accepted obligations are. Verdict bound to current plan/results + current diff snapshot; cleared on relevant change.

- [ ] **Step 1: Write failing tests** — (a) worker origin (non-main) → rejected; (b) relevant terminal missing → `pending`; (c) accepted obligation unresolved → `blocked`; (d) superseded failed attempt only → not blocked; (e) diff changed after verdict → cleared to `pending`; (f) overlap without disposition → `blocked`; (g) overlap with disposition+evidence → `ready`; (h) dirty untracked counted, preexisting labelled; (i) verify-only read-only failure → `blocked`, no auto-promotion; (j) held/existing dispositions in partial report.
- [ ] **Step 2: Run to verify failure** — `bun test omp/swarm/logic/finalize.test.ts omp/swarm/logic/diff_snapshot.test.ts`. Expected: FAIL by assertion.
- [ ] **Step 3: Implement** pure gate + snapshot collector; register tool main-only in `index.ts` (guard on `isMain`, worker evidence in tests), reusing existing `git_argv` env/timeout handling, no shell.
- [ ] **Step 4: Run focused tests** — `bun test omp/swarm/logic/finalize.test.ts omp/swarm/logic/diff_snapshot.test.ts omp/swarm/logic/lifecycle.test.ts`. Expected: PASS. (No whole `omp/swarm/logic/` suite run.)

### Task 6: Integration, E2E 54-56, docs sync

**Files:**
- Modify: `scripts/test-e2e.sh` (add `E2E_GROUPS=54-56` sibling case + scenarios), `tests/mock_gitlab.py` (closed_by/related/GraphQL/boards fixtures), `tests/fake_omp.py` (only if needed: record `swarm_finalize` invocation), `README.md`, `AGENTS.md`, `skills/gitlab-panel/SKILL.md` (only if user-visible behavior changed)

- [ ] **Step 1: Add focused E2E scenarios 54-56** — mixed/zero/one/24 marks; pin + unsupported REST/GraphQL; duplicate starts + cancelled does not write; concurrent manual state read mismatch; worker cannot finalize; verify-only fails/read-only; actual overlap/dirty files; blocked reports. Isolated, mock-only.
- [ ] **Step 2: Run new group** — `E2E_GROUPS=54-56 bash scripts/test-e2e.sh`. Expected: PASS.
- [ ] **Step 3: Run prior callers** — `E2E_GROUPS=49-52 bash scripts/test-e2e.sh`; `E2E_GROUPS=53 bash scripts/test-e2e.sh`; `E2E_GROUPS=27-31 bash scripts/test-e2e.sh` only if Task 3 touched those paths. Expected: PASS.
- [ ] **Step 4: Update docs** to match shipped behavior only (marks preserved for excluded issues, preflight order, board no-write cases, `swarm_finalize` states). Do not edit this plan as progress tracking.
- [ ] **Step 5: Final check after last edits** — run the latest focused checks for touched areas: `bash scripts/test-multi-issue-pure.sh`; `bun test omp/swarm/logic/mailbox.test.ts omp/swarm/logic/multi_plan.test.ts omp/swarm/logic/worktree_create.test.ts omp/swarm/logic/multi_guard.test.ts omp/swarm/logic/path_guard.test.ts omp/swarm/logic/finalize.test.ts omp/swarm/logic/diff_snapshot.test.ts omp/swarm/logic/lifecycle.test.ts`; `E2E_GROUPS=54-56 bash scripts/test-e2e.sh`; `E2E_GROUPS=49-52 bash scripts/test-e2e.sh`; `E2E_GROUPS=53 bash scripts/test-e2e.sh`; and `E2E_GROUPS=27-31 bash scripts/test-e2e.sh` only if Task 3 touched those paths. Expected: PASS. No broad `git status`/re-audit; no commits unless the director explicitly requests them.

## Execution handoff

SDD in an isolated worktree created after approval: start from HEAD, copy the five pending files in as an unchanged baseline (no staging/committing/resetting/stashing of originals), then run Tasks 1–6 per the dependency graph; Tasks 3 and 5 sequential on `omp/swarm/index.ts`. Per-task fresh review for Tasks 1–5; whole-branch review at the end. No code now.
