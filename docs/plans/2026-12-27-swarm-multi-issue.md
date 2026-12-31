# Swarm multi-issue — plano de implementação

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Marcar 2–24 issues do mesmo projeto e lançar um Swarm com uma branch por grupo, worktrees isolados e céu multi-branch.

**Architecture:** Marks no host half (`issue_marks` + `state.handle_key`/`handle_event` + `view_issues.render_list`). Launch = `Intent.agent_launch` (`mode="work"`, `iids`) → host take monta `swarm_issues` / `swarm_base` / `swarm_lead_branch?` → window append + `agents:start` → `agent_started` limpa só iids do launch. Extensão: multi plan, `createWorktrees`, guards. Provas: protótipos locais.

**Tech Stack:** Luau, omp TS ≥ 19.8.14, `test-swarm-luau.sh`, `omp test`, `test-e2e.sh` grupos **49+**.

**Spec:** `docs/specs/2026-12-27-swarm-multi-issue-design.md`.

## Global Constraints

- Sem copiar credenciais; e2e sandbox; run real só em repo throwaway sob `/tmp`.
- Git: `GIT_*` limpos; sem force/reset/clean/remoção de wt do usuário.
- Copy/prompt EN do design §9–§10.
- Máx. 24 issues/nós; maxConcurrency efetivo ≤6 (0→6).
- Limpar marcas: Esc (após search), mudança projeto/host, e **`agent_started`** (não em `loading_release_held`).
- Window não inventa flags; single-issue path inalterado salvo `fetch_on_reuse` só multi.

## Review Focus

1. Prompt: closed issue → nó só checks (substring §10).  
2. Wt dirty reusado + note; sem reset.  
3. Symlink escape bloqueado.  
4. Cancel mid-create → ok false + primeiro wt no erro; marcas ficam.  
5. Sky a–d @ 360/640/1100: 0 overlap, nomes ≤20px da estrela, caption acima, x igual na cadeia, box ≥200, hover todos iids; single byte-idêntico; 24 branches → imagem > pane.

## Paralelismo

**1 ∥ 3** → **2 ∥ 6** → **4** → **5** → **7**. Sem arquivo compartilhado em paralelo.

---

### Task 1: Marks + teclas + intent

**Files:** `plugin/lib/issue_marks.luau` (create); `plugin/lib/state.luau`; `plugin/lib/view_issues.luau` (coluna `mark`). Test: `scripts/test-swarm-luau.sh`.

**Interfaces:** Snapshot `{host, project_id, project_path, iid, title}`. `toggle` / `toggle_page` / `clear` / `remove_iids(launch_iids)` / `list`. Intent: `iids`, `mode`, `iid=min`.

- [ ] **Step 1: Testes**

```lua
-- t with 2 marks
intent = open_agent_work(state) -- key t
assert(intent.agent_launch.mode == "work")
assert(deep_eq(intent.agent_launch.iids, {151, 152}))
assert(intent.agent_launch.iid == 151)
-- Space marks and selection = next row
sel = 0; handle_key(state, { name = "space" })
assert(marks_contains(151) and state.list.selected == 1)
-- click box marks, selection unchanged
sel = 3; handle_event(toggle_mark_on_row_3)
assert(marks_contains(row3.iid) and state.list.selected == 3)
-- Esc: search+marks → clear search keep marks; 2nd Esc clear marks
state.search = "x"; marks={151}
handle_key(esc); assert(state.search == "" and marks_contains(151))
handle_key(esc); assert(count_marks() == 0)
-- change project clears
switch_project(); assert(count_marks() == 0)
-- survive page 2 and back from issue detail
mark(151); go_page_2(); go_page_1(); open_issue(151); back()
assert(marks_contains(151))
-- toggle_page 25 rows → 24 marked + toast
r = toggle_page(25_iids_same_project)
assert(count_marks() == 24)
assert(toast.text == "At most 24 issues" and toast.sub == "One Swarm takes up to 24 marked issues.")
-- other project_id
assert(toggle(other_project_id) == false)
assert(toast.text == "One project per Swarm")
-- no path → The GitLab target is not valid.
assert(toggle(missing_path_issue) == false)
assert(toast.text == "The GitLab target is not valid.")
-- snapshot keeps title in memory only
assert(mark_snapshot(151).title == "Fix lockfile")
```

- [ ] **Step 2: Implement → PASS → commit**

---

### Task 2: Footer, botão, menu (nós renderizados)

**Files:** `view_issues.luau`, `state.luau`, `styles.css`. Test: `test-swarm-luau.sh`.

- [ ] **Step 1:**

```lua
tree = render_list(state_3marks)
assert(footer_text(tree) == "3 selected: #151 #152 +1 · Space mark · a page · T swarm · Esc clear marks")
assert(primary_label(tree) == "Swarm 3 issues")
assert(new_issue_icon_only(tree) == true) -- while Swarm visible
assert(menu_has(tree, "Swarm 3 marked issues"))
state.search_focused = true
assert(footer_text(render_list(state)):find("Esc clear search", 1, true))
-- 1 mark
assert(footer_text(render_1mark):find("T work with agent", 1, true))
```

- [ ] **Step 2: Implement → PASS → commit**

---

### Task 3: multi_plan + path_guard + rewriteReadPath

**Review:** per-task — security  
**Files:** `omp/swarm/logic/multi_plan.ts`, `path_guard.ts` (+tests). Test: `omp test`.

**Interfaces:** `validateMultiPlan`; `guardEdit(input, wt)`; `guardWritePath(path, {worktree, tmpdir})`; `guardBashCwd`; `rewriteReadPath(path|undefined, wt)`; schemes allowlist.

- [ ] **Step 1: multi_plan** — erros exatos §9 (omit, 2 branches, unmarked, bad branch, needs, started); plan fail leaves no disk side effects (unit).

- [ ] **Step 2: path_guard**

```ts
assert.equal(guardEdit("@@:open /wt/a\n@@:open /other/b\n", "/wt").error,
  "swarm: /other/b is outside your worktree. Write only under /wt.");
assert.equal(guardEdit("@@:open rel.txt\n", "/wt").error,
  "swarm: use absolute paths under /wt with edit.");
assert.equal(guardEdit("no headers", "/wt").error,
  "swarm: could not read the target of this edit. Name files under /wt.");
assert.equal(guardEdit("@@:open /wt/a\u200b.ts\n", "/wt").ok, true);
assert.equal(guardEdit("@@:open /wt/new.ts\n", "/wt").ok, true);
assert.equal(guardEdit("[/wt/a.ts#ABCD]\n", "/wt").ok, true);
assert.equal(guardEdit("*** Update File: /wt/a.ts\n", "/wt").ok, true);
assert.equal(guardWritePath("local://n.md", { worktree: "/wt", tmpdir: "/tmp" }).ok, true);
assert.equal(guardWritePath("agent://Zod", { worktree: "/wt", tmpdir: "/tmp" }).ok, true);
assert.equal(guardWritePath("proc://1", { worktree: "/wt", tmpdir: "/tmp" }).ok, true);
for (const u of ["ssh://h/x", "file:///x", "cfg://x"]) {
  assert.match(guardWritePath(u, { worktree: "/wt", tmpdir: "/tmp" }).error, /outside|refused|scheme/i);
}
assert.equal(rewriteReadPath(undefined, "/wt"), "/wt");
assert.equal(rewriteReadPath("src/a.ts", "/wt"), "/wt/src/a.ts");
assert.equal(rewriteReadPath("a.ts:10-20", "/wt"), "/wt/a.ts:10-20");
assert.equal(rewriteReadPath("a.ts;b.ts", "/wt"), "/wt/a.ts;/wt/b.ts");
assert.equal(rewriteReadPath("/abs/x", "/wt"), "/abs/x");
assert.equal(rewriteReadPath("~/x", "/wt"), "~/x");
assert.equal(rewriteReadPath("agent://Zod", "/wt"), "agent://Zod");
assert.equal(rewriteReadPath("https://h/x", "/wt"), "https://h/x");
```

- [ ] **Step 3: PASS → commit**

---

### Task 4: createWorktrees + index (flags, maps, concurrency, guards)

**Review:** per-task — concurrency, security  
**Files:** `omp/swarm/logic/worktree_create.ts` (+test bare remote); `omp/swarm/index.ts`. Test: `omp test`.

**Interfaces:** `createWorktrees(actions, { main, base, signal, leadBranchFlag? })`; `effectiveMaxConcurrency`; `nodeIdForAgent`; apply `lookup("task.maxConcurrency").override` com lookup injetável.

- [ ] **Step 1:**

```ts
// two branches from origin/main; main dirty other branch → ok; porcelain(main) unchanged
// registered wt reused
// with swarm_lead_branch + clean no commits → renamed
// without flag → name unchanged even if clean
// existing branch → error 'branch "fix/x" already exists; choose another name'
//   git worktree list + git branch unchanged
// abort after first → ok false, error includes first dir
// refused plan path: validate fail → list/branch unchanged
assert.equal(filesOutsideWorktreeFail(["/o"], "/wt"), true);
assert.equal(leadWriteAllowed("/sw/a/x", ["/sw/a","/sw/b"], "/tmp"), true);
assert.equal(leadWriteAllowed("/main/x", ["/sw/a"], "/tmp"), false);
assert.equal(effectiveMaxConcurrency(undefined), 6);
assert.equal(effectiveMaxConcurrency(0), 6);
assert.equal(effectiveMaxConcurrency(2), 2);
assert.equal(effectiveMaxConcurrency(9), 6);
// injected lookup: override called with 6
assert.equal(nodeIdForAgent("L1.L2"), "L1");
```

- [ ] **Step 2: Wire index → PASS → commit**

---

### Task 5: Host/window launch, prep, base, agent_started

**Review:** per-task — security  
**Files:** `host.luau`, `issue_worktree.luau` (`fetch_on_reuse`), `window.luau` (append flags; após `agents:start` ok → msg `agent_started`). Test: e2e **49+**.

- [ ] **Step 1:**

```bash
# take invalid_target (0/neg/25/dup-bug/two-project forged) → existing invalid_target toast; no git no prep
# take reply swarm_issues=156,158,160 swarm_base=origin/main
# remote named upstream → --swarm-base upstream/main
# fetch_on_reuse true multi → fetch observed; single issue → no fetch-on-reuse
# swarm_lead_branch only when launch created branch; rename with flag / never without
# not omp at take → toast Swarm needs omp; loading closed; marks kept; no prep/fetch/wt
# prep stdin has titles; BRANCH line ignored
# prompt has closed-check + Closes # + main_root limit + multi-file line; NO titles in prompt/flags/state/log
# swarm_only → skip exec mode picker
# cancel launch → marks kept
# agents:start fail → marks kept
# agents:start ok → agent_started → only launched iids removed; mark added during load remains
# loading title Preparing agent · 3 issues
```

- [ ] **Step 2: Implement → E2E 49–52 PASS → commit**

---

### Task 6: Estado + céu (checker do protótipo final)

**Review:** per-task — persisted format  
**Files:** types/sanitize TS; swarm_state + sky/pack. Checker: portar do protótipo local (layout_check / report). Test: omp test + swarm-luau.

- [ ] **Step 1:**

```ts
assert.equal(sanitizeNode({ id: "A", needs: [] }).branch, undefined);
assert.deepEqual(sanitizeNode({ id: "A", branch: "f", issues: [156, 158], needs: [] }).issues, [156, 158]);
```

```lua
-- fixtures a,b,c,d @ 360,640,1100 from multi-ui
-- overlaps==0; name within 20px of own star same box; nothing outside image
-- chain stars same x; caption above first star; box width >= 200
-- formatStar("Zod", {165}) == "Zod #165"
-- formatStar("Lockfile", {156,157,158,159,160}) == "Lockfile #156 +4"
-- hover text includes every iid
-- 24 branches that do not fit → image height > pane height (scroll)
-- single-branch SVG bytes == baseline from the commit right before this task
-- level spacing in [44,88]; no dust in names/captions/stars; packed nodes keep all fields
```

- [ ] **Step 2: Implement → PASS → commit**

---

### Task 7: E2E 53+, AGENTS.md, README, run real throwaway

**Files:** `test-e2e.sh`, `fake_omp.py`, `AGENTS.md`, `README.md`.  

- [ ] **Step 1: E2E 53–54** — omit-issue + write-outside strings §9

- [ ] **Step 2: AGENTS.md + README.md** — AGENTS.md: flags `swarm-issues`/`swarm-base`/`swarm-lead-branch`, msg `agent_started`, exceção rename, prompt multi, marks, títulos só prep stdin. README.md (português, no estilo do README): como marcar (Space, `a`, clique na caixa); o que faz `Swarm N issues`; cada grupo ganha sua branch e worktree; nada é commitado ou pushed sem pedir.

- [ ] **Step 3: Real run** — **só** repo throwaway sob `/tmp` + bare local; **sem** GitLab; 3 issues como arquivos texto; ≤3 agents; `@smol`; fim: `git status` + `git worktree list` desse repo; log do protótipo local

- [ ] **Step 4: Commit**

---

## Self-review

1. Respostas 1–15 do design cobertas com testes.  
2. Clear marks = `agent_started`, não `loading_release_held`.  
3. `invalid_target` explícito; sem “silent refuse”.  
4. createWorktrees no disco; path schemes; concurrency 0→6 + lookup injetado.  
5. Sky checker do multi-ui final.  
6. Review marks 3/4/5/6.  
7. Real run /tmp only.

**Execution when approved:** subagent-driven.
