# Swarm Constelação — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Transformar o modo Swarm do Work omp (hoje só a keyword `workflowz`) num fluxo real com extensão DAG, arquivo de estado e painel de constelação (SVG ao vivo) na mesma aba nova.

**Architecture:** Lógica pura TypeScript em `omp/swarm/logic/`, carregada por **um** entry `omp/swarm/index.ts` via `--extension`. O plugin Tern força nova aba, acrescenta flags omp com quote POSIX (Task 3), e a constelação **congela pela regra de heartbeat** do arquivo de estado (`updatedAt` / `ended` — ver Task 2/4), não por exit do pane. UI: **header = nó de texto** acima do desenho; abaixo **duas imagens SVG** (`art` + `text`/labels) empilhadas com overlay no surface do plugin; CSS only (nunca `style=` no SVG); Luau nunca desenha frames em timer. Layout/labels/sky_svg de protótipo local.

**Tech Stack:** Luau (Tern ≥ 1.0.4), TypeScript via binário omp ≥ 19.8.14 (`BUN_BE_BUN=1` para testes), `tests/fake_omp.py`, `scripts/test-e2e.sh` (+ checks Luau em sandbox Tern).

**Spec:** `docs/specs/2026-12-26-swarm-constellation-design.md`

**Código de referência:** protótipo local (fontes de referência: layout, verificação de layout e extensão).

## Global Constraints

- Só omp Work (issue/MR); outros modos inalterados.
- Prompt: linha fixa EN no lugar de `workflowz`; **sem** `jevify`; só inputs validados do `AGENTS.md`.
- Extensões do usuário permanecem ligadas.
- Paths `--extension` / `--swarm-state` absolutos do host; **quote POSIX-style** (ver Task 3, prova sandbox); macOS `Application Support` tem espaço — não é edge case.
- Swarm sempre `how = "tab"` (loading + agente), ignore `agent_placement`.
- Mínimos: omp **19.8.14**, Tern **1.0.4**.
- Estado draw-only; tempos **epoch ms (number)**; sanitizar write+read; prune 7 dias.
- Judge: 5 s, limiar 0.5, fail-open; max 24 nós; max 3 tries; `files[].change` added|modified|deleted.
- Entry da extensão: **somente** `omp/swarm/index.ts` (imports `./logic/...`).
- AGENTS.md em **English**; README no idioma que já tem.
- WIP não commitado no tree: empilhar depois de stash/commit prévio.
- Nenhum step “opcional”: cada step é obrigatório ou não existe.

## Review Focus

1. **Command line + espaços** — Tern tokeniza `command` estilo shell POSIX (aspas / `\`); tokens mal citados quebram o launch no macOS.
2. **Heartbeat freeze** — extensão renova `updatedAt` a cada 5 s enquanto a sessão vive; reader: `ended` **ou** `now - updatedAt > 20_000` ⇒ parado (estrelas `running`→`stopped`, header no tempo do último beat); se beats voltam, vivo de novo. Sem pane map.
3. **JSON hostil no state** — segundo sanitize; path só sob `tern.plugin.data/swarm/<hex-id>.json`; teto de bytes.
4. **Gate tries/needs/reserve** — sem `running` antes do lifecycle; 4º try recusado.
5. **SVG live** — header texto UI; `art` só em estado/grafo/tamanho; labels ≤1 Hz; **nunca** `style=`/`calc()` no SVG; `ph-0..23` delays literais; `pathLength=100` bead/draw; guards E2E (sheet ok, motion Δ, no hex).

---

## Tipo do arquivo de estado (canônico — Tasks 1, 2, 4, 5, 6)

A extensão **escreve** e o host/UI **lê** o mesmo shape. Tempos são **epoch milliseconds (`number`)**, não ISO strings.

```ts
type SwarmStateFile = {
  v: 1;
  seq: number;                 // monotonic, +1 per successful write
  startedAt: number;           // epoch ms
  updatedAt: number;           // epoch ms
  ended: boolean;
  error?: string;              // sanitized, ≤ 200 chars
  nodes: SwarmNodeDraw[];
};

type SwarmNodeDraw = {
  id: string;                  // CamelCase ≤ 32, [A-Z][A-Za-z0-9]*
  title: string;               // ≤ 80
  needs: string[];             // ids only
  // File never stores "stopped": UI maps running|checking → stopped when !is_swarm_live.
  state: "pending" | "running" | "checking" | "done" | "failed" | "aborted";
  startedAt?: number;          // epoch ms
  endedAt?: number;            // epoch ms
  tokens?: number;             // ≥ 0
  tool?: string;               // ≤ 40
  agentId?: string;            // raw lifecycle id ≤ 48
  tries: number;               // 0..3
  note?: string;               // ≤ 160
  checks?: { passed: number; total: number };
};
```

**Caps / bounds**

| Campo | Limite |
|-------|--------|
| Arquivo inteiro | **64 KiB** max; write recusado ou truncado com `error` se exceder após sanitize |
| `nodes` | 1..24 |
| `id` | ≤ 32 |
| `title` | ≤ 80 |
| `note` / `error` | ≤ 160 / 200 |
| `tool` | ≤ 40 |
| `agentId` | ≤ 48 |
| `needs` entries | cada id ≤ 32; ≤ 23 deps |
| Control chars | stripped on write and read (`\u0000-\u0008\u000B\u000C\u000E-\u001F\u007F`) |
| Taxa de write | ≥ 100 ms entre renames atômicos |

Handoff / result completo **não** entram no arquivo (só memória da extensão).

---

## Mapa de arquivos

| Path | Papel |
|------|--------|
| `omp/swarm/logic/*.ts` | Puro TS |
| `omp/swarm/logic/*.test.ts` | `BUN_BE_BUN=1 omp test` |
| `omp/swarm/index.ts` | **Único** entry `--extension` |
| `plugin/lib/state.luau` | Prompt line swarm |
| `plugin/lib/swarm_state.luau` | Sanitize/parse draw state (Luau) |
| `plugin/lib/layout.luau` | De protótipo local — `layout`, `layout_px`, `to_pixels`, `compact_to_pixels` |
| `plugin/lib/labels.luau` | Spike — `place`, `audit`, … |
| `plugin/lib/sky_svg.luau` | Spike — `build_art`, `build_text`, `phase_class`, `fmt_sub`, … (sem header no SVG) |
| `plugin/lib/view_swarm.luau` | Bloco host: header texto + duas imgs SVG + poll/heartbeat freeze |
| `plugin/window.luau` | Tab, flags quote POSIX, pane id, open swarm block |
| `plugin/host.luau` | Paths, version gate, prune; bloco `swarm` |
| `plugin.toml` | `[[blocks]] id = "swarm"` |
| `plugin/styles.css` | `.sf-img-svg` motion + surface swarm |
| `tests/fake_omp.py` | Scripted `--swarm-state` |
| `scripts/test-e2e.sh` | Grupos novos + layout check |
| `scripts/test-swarm-luau.sh` | Sandbox Tern para layout/labels/sanitize (padrão `run_layout_check.sh`) |
| `README.md`, `AGENTS.md` | Docs |

---

### Task 1: Lógica pura da extensão (TypeScript)

**Files:**
- Create: `omp/swarm/logic/types.ts`, `plan.ts`, `readiness.ts`, `accept.ts`, `sanitize.ts`, `state.ts`
- Create: `omp/swarm/logic/*.test.ts`

**Interfaces:**
- Consumes: —
- Produces: `validatePlan`, `readiness`, `deterministicAccept`, `sanitizeText`, `toDrawState` / `serializeState` matching **SwarmStateFile** above; `MAX_NODES=24`, `MAX_TRIES=3`, `STATE_MAX_BYTES=65536`

- [ ] **Step 1: Write failing tests** — cycle; duplicate case-insensitive id; accept length; readiness (no plan, needs, reserved); **`tries` domain 0..3** (4º spawn recusado); **após 3ª falha** mensagem/note estável de esgotamento (gate não reabre o nó); accept deleted/added/modified vs `fsExists`; no free-text path scan; sanitize caps; `serializeState` emits epoch ms numbers and omits result bodies; file > 64 KiB rejected.

- [ ] **Step 2: Run** `cd omp/swarm && BUN_BE_BUN=1 "$(command -v omp)" test ./logic/*.test.ts`  
  Expected: FAIL (missing modules).  
  (omp 19.8.14 = Bun 1.5; sem `bun` no PATH.)

- [ ] **Step 3: Implement** pure modules.

- [ ] **Step 4: Run tests — PASS**

- [ ] **Step 5: Commit** `omp/swarm/logic/**`

---

### Task 2: Extensão omp — `omp/swarm/index.ts`

**Review:** per-task — concurrency

**Files:**
- Create: `omp/swarm/index.ts` only as extension entry (`import … from "./logic/..."`)
- Proven: relative imports **load** through single-file `-e`/`--extension` (`sum=5` em diretório temporário)

**Interfaces:**
- Consumes: Task 1; omp `lookup("task.structured")`, flags, tools, hooks, `resolveJudge` + `noul`
- Produces: atomic `SwarmStateFile` at `--swarm-state`

- [ ] **Step 1: Implement** `swarm_plan`, gate (`before_subagent_spawn` reserve; lifecycle start → running + tries; max 3), `tool_call` schema inject + handoff, finalize via progress yield or absolute sibling JSON only.

- [ ] **Step 2: State writes** — epoch ms; draw-only JSON; atomic rename; 100 ms gap; **heartbeat** every 5 s refreshes `updatedAt` via `ctx.setInterval` while session lives (omp clears on shutdown); `ended=true` on clean `session_shutdown` only (kill/crash = stale beat, no host write).

- [ ] **Step 3: Judge** — 5 s timeout (`Promise.withResolvers`), threshold 0.5, **fail-open**.

- [ ] **Step 4: Run** logic tests again + one print-mode load of extension that registers tools (no long model run required if import side-effect free except register on session).

- [ ] **Step 5: Commit** `omp/swarm/index.ts` + logic.

---

### Task 3: Launch (window) — tab, POSIX-quote flags, prompt, layout panes

**Review:** per-task — security

**Files:**
- Modify: `plugin/window.luau`, `plugin/lib/state.luau`, `plugin.toml`

**Quoting rule (proven in isolated sandbox Tern — not binary-string guess):**

Sandbox: `tern serve` + `plugins load` + `plugins run` calling `cx.agents:start({ command = … })`; fake agent at a temporary path with spaces recorded `argv`.

| `command` string | recorded `argv` |
| --- | --- |
| `"/tmp/…/my agents/omp" --model test/model --case double` | `["/tmp/…/my agents/omp", "--model", "test/model", "--case", "double"]` |
| `'/tmp/…/my agents/omp' --model test/model --case single` | same path + args (`--case single`) |
| `/tmp/…/my\ agents/omp --model test/model --case backslash` | same path + args (`--case backslash`) |

Rule that holds on Linux (this machine):

- Tern **tokenizes** `agents:start` / agent `command` like a **POSIX shell word split**: double quotes, single quotes, and backslash-escapes produce **one** argv element; quote/escape characters are **not** passed to the process.
- Then it **execs argv** (no login shell, no glob expansion observed).
- Equivalent behavior is what Python `shlex.split(..., posix=True)` would do; **do not** treat a string inside the Tern binary as proof by itself.
- Windows was **not** exercised here; do not claim non-posix split without a Windows run.
- Therefore every path with a space **must** be one quoted (or `\`-escaped) token when building `command`. Prefer double-quote + escape `\` and `"` inside.
- Helper Luau: `shell_quote(s) -> string` + `join_command(tokens: {string}) -> string`; `--model` rewrite **must** tokenize with the **same** rule, **not** `gmatch("%S+")`.
- If a path cannot be represented safely under that quote ruleset → toast + **do not** launch (never fall back to bare default command silently).

**omp recognition (same run + code check):**

- Tern **did** exec the path whose basename is `omp` when the executable token was produced by any of the three quote forms above (argv0 = full path ending in `/omp`).
- Current plugin `omp_executable_of` / `state.is_omp_command` take the first `%S+` token **before** quote-aware split, so for all three forms they see a broken first token (`"/tmp/…/my`, `'…`, `…my\`) and return **not omp**. **They disagree with Tern today.**
- Task 3 fix: run the **same** quote-aware tokenize first; then `basename(tokens[1]) == "omp"` (and absolute/`omp` rules as today). After that, plugin and Tern agree on quoted space paths.

**Interfaces:**
- Consumes: take reply com `swarm_state_path`, `swarm_extension_path` (abs)
- Produces: `agent_pane = cx.agents:start({…, how="tab", command?}): number`; `new_block("swarm", { id }, "beside", { target=agent_pane, dir="right" })` (sem register/pane map)

- [ ] **Step 1: `exec_mode_prompt_line("swarm")`** →  
  `Run this as a swarm: declare the plan with swarm_plan before starting any agent.`  
  Remove `workflowz`.

- [ ] **Step 2: Placement** — swarm → loading `"tab"` e `how="tab"` sempre.

- [ ] **Step 3: Implement POSIX-quote tokenize/quote/join** (match sandbox rule above); fix `omp_executable_of` / `is_omp_command` to use it; append `--extension` e `--swarm-state`; preserve `--profile`/`--model`; e2e will use path with space.

- [ ] **Step 4: Capture `agents:start` return**; open swarm block; toast if block fails; agent keeps running.

- [ ] **Step 5: Commit**

---

### Task 4: Host — paths, version, prune (+ reader freeze rule)

**Review:** per-task — security; concurrency

**Files:**
- Modify: `plugin/host.luau`
- Create: `plugin/lib/swarm_state.luau`

**No pane map / no `register_swarm_agent_pane` / no freeze-on-exit write from host.**

**Heartbeat + reader freeze (canonical):**

- While the omp session lives, the **extension** refreshes `updatedAt` every **5 s** (`ctx.setInterval`; omp clears intervals on shutdown).
- Host/UI is **read-only** on the state file for freeze: never second-writer on kill.
- Reader rule (constellation block + any host parse):
  - `ended === true` **or** `nowMs - updatedAt > 20_000` ⇒ **stopped**: freeze motion, map draw-states `running`/`checking` → `stopped`, header elapsed time frozen at **last beat** (`updatedAt - startedAt`).
  - If beats resume (`updatedAt` moves again and not `ended`) ⇒ **alive** again (unfreeze, restore live states from file).
- Covers killed omp, crash, Tern restart, lost messages — no pane tracking.
- Prune stale files **7 days** still applies.
- e2e: heartbeat stops → frozen within **25 s**; heartbeat resumes → alive again.

**Interfaces:**
- `parse_draw_state(raw, max_bytes) -> SwarmStateFile?` (Luau caps mirror TS)
- `is_swarm_live(state, nowMs) -> boolean` (`not ended and nowMs - updatedAt <= 20_000`)
- **Extension path (host):** `tern.plugin.dir .. "/omp/swarm/index.ts"` — absolute package dir for **installed** (`…/plugins/<id>`) and **linked** (link target). Proven sandbox: `tern.plugin.dir` + `tern.fs.read` sees `index.ts` / `logic/x.ts` after install and after link.
- **State path:** `tern.plugin.data .. "/swarm/" .. id .. ".json"`, dir `0700`
- Version: `omp --version` ≥ 19.8.14; Tern ≥ 1.0.4

- [ ] **Step 1: `swarm_state.luau` parse/sanitize** with epoch ms, caps, and `is_swarm_live`.

- [ ] **Step 2: mkdir, path join, prune 7 days on load.**

- [ ] **Step 3: take_agent_launch** attaches `--extension` from **`tern.plugin.dir`**, `--swarm-state` under **`tern.plugin.data`**, + version gate (no register).

- [ ] **Step 4: Commit**

---

### Task 5a: Layout e labels (Luau puro)

**Files:**
- Create: `plugin/lib/layout.luau`, `plugin/lib/labels.luau` (from spike: `layout` / `layout_px` / `to_pixels` / `compact_to_pixels`; `labels.place` / `audit` / `self_heal`)
- Create: `scripts/test-swarm-luau.sh` (padrão de script de verificação local + guards de `run_proof.sh` onde couber)

**Interfaces:**
- Consumes: node list `{ id, title, needs, state }` + pixel size
- Produces: positions, edges, label boxes; **knock-out** outline; **nomes sempre** até 12 agentes; drop subtítulo antes do nome em pane apertado

**Fixtures (spike, failures=0):** graphs **1**, **6**, **12**, fan **1-10-1** × panes **560×800**, **320×700**, **560×360** — 0 label×label / label×star (narrow 12 may drop labels, never collide).

- [ ] **Step 1: Port layout + labels** from spike; keep exports above; knock-out + ≤12 always-named.

- [ ] **Step 2: Wire `scripts/test-swarm-luau.sh`** — sandboxed Tern; fixtures above; exit non-zero on any collision or unexpected drop on N≤6.

- [ ] **Step 3: Run script — PASS**

- [ ] **Step 4: Commit**

---

### Task 5b: SVG builder, CSS, bloco swarm

**Review:** per-task — concurrency (rebuild cadence; no timer full redraw)

**Files:**
- Create: `plugin/lib/sky_svg.luau` (`build_art`, `build_text`, `phase_class`, `fmt_sub`, … — **no** header inside SVG)
- Create: `plugin/lib/view_swarm.luau`
- Modify: `plugin/styles.css`, `plugin/host.luau` (`tern.block.define("swarm")` — **host** half only), `plugin.toml`

**Technique (fixed — spike REPORT.md / `run_proof.sh`):**

- **Header** = normal UI **text** node above the drawing (not in SVG).
- Below: **two stacked images** — `art` = lines/stars/motion (`build_art`); `text` = **labels only** (`build_text`). Overlay CSS **scoped to plugin surface**.
- **Hard rule:** never `style=` or `<style>` inside SVG markup (Tern demotes to static picture; no theme, no motion). **Classes only** + plugin sheet.
- **`animation-delay`:** literal seconds only (**no `calc()`**); **24** phase classes `ph-0..23`.
- Travelling light / line draw / comet: **`pathLength="100"`** + dash-offset animation (no per-element CSS variables).
- `art` rebuild **only** on state / graph / size; labels ≤**1/s** while running/checking; does not remount art.
- Theme tokens only — **no hex** in generated markup; label knock-out outline.
- Luau **never** draws animation frames on a timer. Reduce Motion: follow Tern.

- [ ] **Step 1: Port `build_art` / `build_text` / `phase_class`** from spike (classes only, pathLength=100, no style=/hex).

- [ ] **Step 2: CSS** — edges solid/dotted, bead/draw, star states, `ph-0..23` literal delays, burst, broken ring; theme vars only; surface-scoped overlay.

- [ ] **Step 3: Block `swarm` (host)** — header **text** node `2/6 done  2 running  04:12`; two images; heartbeat freeze (`is_swarm_live`); layout→labels→build.

- [ ] **Step 4: Guards in `test-swarm-luau.sh` / e2e 34** — no sheet ParseError; live SVG mounted; two motion samples differ with no art rebuild; no `style=` / no literal colour in markup; layout fixtures PASS.

- [ ] **Step 5: Commit**

---

### Task 6: E2E

**Review:** per-task — security

**Files:**
- Modify: `tests/fake_omp.py`, `scripts/test-e2e.sh`

**E2E_GROUPS (change filter)**

```text
# existing:
#   22-26  27-31  32-33 (scenarios 32–34 live under E2E_GROUPS=32-33)
# new (renumbered: 34 collided with existing 32–34):
#   40     Luau layout/labels + SVG guards (test-swarm-luau.sh ≈ run_layout_check + run_proof)
#   41-48  Swarm launch / constellation / heartbeat freeze / quoting / installed extension
E2E_GROUPS=40|41-48|all|…
```

Update the `case` in `scripts/test-e2e.sh` (~L28–35) to accept `40` and `41-48`; document in header comment.

**fake_omp:** if argv has `--swarm-state PATH`, write scripted `SwarmStateFile` (epoch ms); record full argv.

- [ ] **Step 1: Extend fake_omp** for `--swarm-state` / `--extension` recording + scripted state transitions.

- [ ] **Step 2: Scenarios 41–48**
  1. **41:** `agent_placement=split` + Swarm → still new tab  
  2. **42:** argv has both flags; `--profile` and `--model` kept  
  3. **43:** prompt has fixed line, no `workflowz`  
  4. **44:** constellation follows state file (needs pane / Task 5b)  
  5. **45:** heartbeat stops → frozen within 25 s (`ended` false OK; `updatedAt` stale); heartbeat resumes → alive again (needs pane / Task 5b)  
  6. **46:** other exec modes unchanged  
  7. **47:** data dir / state path **with space** (sandbox folder with space) — argv tokens quote-correct  
  8. **48:** sandbox **`tern plugin install`** (not link) of the plugin; launch Swarm; argv `--extension` is under the **installed** folder (`tern.plugin.dir`) and that file **exists**

- [ ] **Step 3: Group 40** runs `scripts/test-swarm-luau.sh` (layout 1/6/12/fan×3 panes; SVG guards after 5b: sheet ok, live mount, motion Δ, no `style=`/hex).

- [ ] **Step 4: Run** `E2E_GROUPS=40` and `E2E_GROUPS=41-48` — PASS (44–45 may wait on 5b)

- [ ] **Step 5: Commit**

---

### Task 7: AGENTS.md (EN) + README + evidência real

**Files:**
- Modify: `AGENTS.md` (English), `README.md` (existing language)

- [ ] **Step 1: AGENTS.md** — swarm tab, flags, prompt line, constellation SVG pane, heartbeat freeze (5 s / 20 s), version floor.

- [ ] **Step 2: README** — user-facing Swarm description.

- [ ] **Step 3: One real cheap `@smol` 2-node swarm** with packaged extension; note result in PR body (not a new doc file unless asked).

- [ ] **Step 4: Commit** docs only.

---

## Descobertas (provas)

1. **Relative import + single-file extension:**  
   `omp -p --no-extensions -e diretório-temporário/index.ts` com `import { add } from "./logic/add.ts"` → tool returned **`sum=5`**. Sibling `logic/` resolve relative to the entry file; não precisa package dir só por imports.

2. **Command split (sandbox):** path com espaço em aspas duplas, aspas simples, ou `\` → **mesmo** argv  
   `["…/my agents/omp", "--model", "test/model", "--case", …]`.  
   Quote-aware split + exec argv (comportamento alinhado a POSIX shlex; **não** prova por string no binário). Builder atual (`gmatch("%S+")` + ban de `"`) **erra** e `omp_executable_of` **não** reconhece omp nesses commands até Task 3.

3. **Unit TS:** `BUN_BE_BUN=1 omp test` (sem bun no PATH).

4. **Pane id:** `agents:start(...): number`.

5. **Luau tests:** sem runner no repo; padrão spike `run_layout_check.sh` → grupo E2E **34**.

6. **Heartbeat freeze (spike):** `swarm2.ts` (protótipo local) beats `updatedAt` every 5 s; after `kill -9` on omp, file keeps `ended: false` and **`updatedAt` stops** (reader freezes within 20 s of last beat).

## Awkward

| Item | Notas |
|------|--------|
| Quote ban + `%S+` first token | Contradiz Tern + macOS paths; Task 3 reescreve tokenize + `omp_executable_of` |
| Heartbeat vs clean shutdown | Clean path may still set `ended=true` on `session_shutdown`; kill/crash relies on stale `updatedAt` only |
| Visual smoothness | Demo do usuário **antes** do build; fallback = céu texto do loading ~60 fps (design §7) |
| WIP sujo | Branch após stash/commit |

## Self-review

- Spec §7 SVG coberta por 5a/5b (header texto + art/text; no style=; ph-0..23; pathLength; guards); estado tipado; entry único; E2E 34/35-42 (incl. install→extension path); heartbeat freeze; tries 0..3 + 3ª falha nos testes Task 1; `tern.plugin.dir` for extension; calls do design (24, judge 5s/0.5, prune 7d) = **nossos**; sem steps opcionais; AGENTS EN.
- Tasks com review: 2, 3, 4, 5b, 6.
- Proporção: 8 tasks; 5a layout puro / 5b render+CSS+bloco; visual medido no spike, suavidade real = julgamento do usuário.

## Execution

**Method:** subagent-driven-development (marcas security/concurrency).  
**8 tasks** (5a e 5b separadas).  
**Design + plan** aprovados juntos antes do código.
