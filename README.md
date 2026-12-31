# tern-glab-tui

A native [Tern](https://stencil.so/tern) terminal plugin for browsing, reviewing, and managing GitLab merge requests, CI pipelines, and issues (both `gitlab.com` and self-hosted GitLab instances) with mouse and keyboard controls, plus agent workflows and Swarm orchestration for issues, MR reviews, and standalone omp chats.

![GitLab merge request in Tern with a side-by-side diff and an unresolved review thread](screenshots/merge-request-diff.png)

<details>
<summary>More screenshots: merge requests and pipeline jobs</summary>

![Open merge requests with filters, branches, and pipeline status](screenshots/merge-requests.png)

![GitLab pipeline with a manual staging deployment and a successful smoke test](screenshots/pipeline.png)

All screenshots use the local mock GitLab server from the [end-to-end tests](#development--testing).

</details>

## Features

- **Native Tern UI (`font = "sans"`):** Full-pane drilldown layout from MR List to MR Detail without an embedded browser or external TUI binary.
- **MR List:** Auto-detects the current repository from your pane's Git `origin` remote, with state filters (`Open`, `Merged`, `Closed`, `All`), scope filters (`Everyone`, `Reviewing`, `Assigned`, `Created`), live search (`/`), label include/exclude filters (`l`, prefix `:not` to exclude), structured filters (`f`: author, assignee, reviewer, milestone, source/target branch, and Draft/Ready), Author/Assignee/Reviewers/Labels/Branch/Status/Notes/Updated columns, column sorting, pagination, and a repository/group switcher (`g`).
- **MR Detail:**
  - **Overview:** Approval status, reviewers/assignees, merge status, head pipeline, safe Markdown rendering (`run = false` on code blocks and remote images neutralized into links), discussions with system-note/unresolved filters, replies, and thread resolve/reopen.
  - **Changes:** Resizable file-tree split view (automatically collapses to stacked layout on narrow panes), Tern's native syntax-highlighted `diff` widget (`Auto` / `Unified` / `Split`, line wrap toggle, all-files mode), and a diff-version-pinned inline comment drawer with searchable line picker.
  - **Commits:** Selectable commit table with full commit message view and SHA copy.
  - **Pipelines:** Pipeline selector (including fork-project pipelines), per-job Retry/Cancel actions, and a bottom ANSI job log drawer that streams large logs into a bounded 512 KiB tail.
  - **Rebase:** When GitLab requires a conflict-free rebase for a fast-forward merge, select **Rebase** or, if project settings allow skipping CI, **Rebase without pipeline**. The pane tracks progress and refreshes the MR when GitLab finishes.
- **MR Actions:** Approve/unapprove, comment, reply, resolve/unresolve threads, inline diff comments, Draft/Ready toggle, Close/Reopen confirmation, and Merge with SHA pinning, squash, delete source branch, and version-aware auto-merge (`auto_merge` on GitLab `>= 17.11`, `merge_when_pipeline_succeeds` on older versions).
- **Issues:** List and detail views with state filters (`Open`, `Closed`, `All`), scope filters (`Everyone`, `Assigned`, `Created`), live search (`/`), label include/exclude picker (`l`, `:not`), Assignee/Labels/Status columns, sortable Title/Project/Status/Updated columns, pagination, multi-issue marks (`Space`, `a`), and issue creation (`n`). Detail shows summary, safe Markdown description, comments, system-note toggle, and Close/Reopen confirmation.
- **Pipelines:** Repository-level Pipelines list and detail with status filters (`All`, `Running`, `Passed`, `Failed`, `Manual`), source filter, ref filter (`/`), pagination, Run Pipeline (`n`), per-job Play/Retry/Cancel actions, and a streaming ANSI job log drawer bounded to a 512 KiB tail.
- **Agent Workflows:** `t` opens the configured default agent with an unsent draft (`Work on <url> ` for issues, `Review <url> ` for MRs); `Shift+T` launches Work/Review with an execution-mode picker (`Default`, `Vibe`, `Orchestrate`, `Ultrathink`, `Swarm`) and an omp model picker (catalog search, OpenRouter paid-pricing filter, highest advertised reasoning effort per model). Issue launches prepare or reuse `<checkout>.worktrees/issue-<iid>` (new branch from `@smol` prep slug or `issue/<iid>`); omp runs local `@smol` prep for skills/branch and project notes; a host-animated ASCII loading block holds the agent's place until the one-shot handoff starts it. Non-omp agents skip mode, model, and skills.
- **Swarm:** Single-issue, multi-issue (2–24 marked issues), and MR-review Swarm runs orchestrated by the bundled omp extension (`omp/swarm/`), with a read-only React Flow viewer docked beside the CLI (offline bundle, single-use loopback authorization, `/usr/bin/node` with `--permission`/`--allow-net`/`--allow-fs-read`). The lead plans with `swarm_plan`, workers run isolated in worktrees under Bubblewrap, a judge advises and the lead decides (`swarm_decide` redo/accept), and final review uses `swarm_finalize`; multi-issue runs may advance a verified board transition. The same extension provides standalone `/swarm` chat mode in ordinary omp chats (`omp plugin link ./omp/swarm`), including temporary multi-repository workspaces and optional viewer docking.
- **Managed Checkouts:** Agent work can reuse a known checkout or clone into `~/.tern-glab/managed/<id>/{repo,repo.worktrees}` with per-unit leases and publication records. Idle cleanup removes a verified unit only after more than 48 hours of inactivity with clean trees, complete history proof, and no open or pending session; interruptions fence the unit and require manual recovery.
- **Panel Publication & Skill:** Each open GitLab pane publishes its current list or item and state/scope filters (no tokens, titles, bodies, working directory, or free-text search) to `kv.json`. The bundled `gitlab-panel` skill lets agents read the open panel.
- **Clickable GitLab Links:** Clicking any GitLab MR, Issue, Pipeline, or Job link (`/-/merge_requests/<iid>`, `/-/issues/<iid>`, `/-/pipelines/<id>`, `/-/jobs/<id>`, and legacy forms) inside Tern opens it directly in a new **GitLab** block beside that pane. Hold **Shift** when clicking to open in the default browser instead.
- **Remote-Host Friendly:** All GitLab API requests (`tern.fetch`), `git` remote lookups, `glab` credential lookups, agent prep/model/worktree/notes, and checkout search run strictly on the **host daemon**. In remote Tern sessions, your remote machine's network and `glab` auth are used while native UI frames stream to your local Tern window.

## Prerequisites

1. **Tern** (`0.9.51` or newer).
2. **`glab` CLI** authenticated for your GitLab host(s):
   ```sh
   glab auth login --hostname gitlab.example.com
   ```
   The plugin discovers configured HTTPS hosts from `glab`'s `config.yml` and resolves tokens on demand via `glab config get token --host <host>` into host-daemon memory only. Tokens are never written to plugin storage or logs, and unconfigured hosts are rejected without making network calls.
3. **Git** on the host for repository detection, fetches, and agent checkouts/worktrees.
4. **Agent setup** for `t` and `Shift+T`: a default agent configured in Tern's agent settings (an empty `agent_command` means `omp`).
5. **Swarm** (optional): `omp` `>= 19.8.14` and Tern `>= 1.0.4`. Worker shell commands require Linux with `/usr/bin/bwrap` (Bubblewrap) and user namespaces enabled; the interactive React Flow viewer requires `/usr/bin/node` with `--permission`, `--allow-net`, and `--allow-fs-read` on a local Linux desktop.

## Installation

### Quick install

```sh
tern plugin install github.com/Seljuke/tern-glab-tui
```

You can also paste `github.com/Seljuke/tern-glab-tui` into **Settings › Plugins › Install…**. To update later:

```sh
tern plugin install github.com/Seljuke/tern-glab-tui --force
```

The Swarm viewer ships prebuilt in `omp/swarm/viewer/dist`, so choosing **Swarm** starts its local service without installing dependencies, fetching external assets, or requiring Bun.

### Local development link

```sh
git clone https://github.com/Seljuke/tern-glab-tui.git
(cd tern-glab-tui/omp/swarm/viewer && bun install --frozen-lockfile --ignore-scripts && bun run build)
tern plugin link ./tern-glab-tui
tern plugin list
```

The viewer build is only needed when working on the viewer source; the prebuilt `dist/` is already tracked in the repository. You should see:

```text
tern-glab-tui 0.3.1 GitLab — 1 blocks, 0 lenses, window  ready
```

Reload after editing with `tern plugin reload tern-glab-tui` and confirm `tern plugin list` reports `ready` with zero problems.

### Remote Tern sessions

- **Host only:** Installing on the remote host exposes **"New GitLab block"** in Command Palette for tabs connected to that host, running all GitLab traffic over the remote host's network.
- **Host + local window:** Installing on your local Tern machine as well enables the `alt+shift+cmd+g` shortcut and clickable GitLab link routing in your local window (links clicked in a remote tab still open the block on that remote host).

## Usage

- Open via Command Palette: **GitLab: Open** or **New GitLab block**
- Default shortcut: `Alt+Shift+Cmd+G`
- `Cmd+Click` (macOS) or `Ctrl+Click` (Windows/Linux) any GitLab MR, Issue, Pipeline, or Job link in a Tern terminal, file, or chat pane to open it in a new GitLab block (`Shift+Click` opens in the browser instead).
- Sections: `Tab` / `Shift+Tab` switch between **Merge Requests**, **Pipelines**, and **Issues**.
- Agent workflows: `t` opens the default agent with an unsent draft (`Work on <url> ` for issues, `Review <url> ` for MRs); `Shift+T` runs Work/Review with mode and model pickers. With two or more marked issues, both `t` and `Shift+T` start a Swarm instead.
- Swarm: choose **Swarm** as the execution mode, or mark 2–24 issues in the Issues list and choose **Swarm N issues**. The orchestrator runs in a new CLI tab with the React Flow viewer docked beside it on a local Linux desktop.

### Agent Workflows

- **Draft (`t`):** Opens the configured default agent and types `Work on <url> ` (issue) or `Review <url> ` (MR) into its input without sending. No mode, model, or skills pickers.
- **Work / Review (`Shift+T`):** With `omp`, asks for an execution mode (`Default`, `Vibe`, `Orchestrate`, `Ultrathink`, `Swarm`) and then a model; Swarm asks for the orchestrator model and then the worker model. Type a provider or model name to search the whole catalog, or browse by provider. OpenRouter offers only models with confirmed paid pricing. A chosen model requests the highest reasoning effort the catalog advertises; **Use default model** keeps omp's configuration. `Esc` (or dismiss) cancels without opening an agent. Non-omp agents skip mode, model, and skills and cannot choose Swarm.
- **Prep and notes:** With `omp`, the plugin lists installed skills (`omp skill list --json`, honoring the agent command's `--profile`) and a local non-interactive `omp -p --model @smol` call may pick up to four skill ids and an issue branch slug. Issue/MR title and description (only what the panel already holds, capped) reach that prep call on stdin, never the agent prompt. For Work, a second local `@smol` call generates project notes from bounded repository facts only. Work prompts start with `Before anything else, read and follow these skills: skill://…` when skills remain and include a generated `glab` CLI reference.
- **Worktrees:** Issue Draft/Work uses `<checkout>.worktrees/issue-<iid>`. A new worktree starts from GitLab's default branch after `git fetch` (falling back to the existing remote-tracking ref with a notice in the prompt); a new branch uses a valid prep slug (`fix|feat|chore|docs|refactor` / slug) or `issue/<iid>`. A registered implementation worktree is reused on its current branch. MR review creates no worktree and uses the MR's actual base/head. In plugin Swarm mode only, new issue worktrees source from the project's verified remote `dev`.
- **Loading block and handoff:** A **Preparing agent** block with a host-animated ASCII constellation holds the agent's place while prep, the worktree, and notes run; the agent replaces it after the animation reaches the final star. Closing or cancelling the block cancels the launch and opens no agent. The host stores a one-shot pending launch (300 s TTL) that the window takes for the originating pane.

### Swarm

- **Launch:** Choose **Swarm** in Work/Review for a single issue or MR review, or mark 2–24 issues in the Issues list and start **Swarm N issues** (or `t` / `Shift+T` with 2+ marks). Requires `omp` `>= 19.8.14` and Tern `>= 1.0.4`; always opens in a new tab with the bundled extension (`omp/swarm/`). With another agent, nothing starts and marks remain.
- **Viewer:** On a local Linux desktop, the read-only React Flow viewer docks beside the CLI without taking focus. It shows the goal, fronts, plan stages, actual agents, and final review. Click a stage for issues, dependencies, agents, and decision history (`Details` or `i`; `Esc` closes). Drag or scroll to pan, `+` / `−` zoom, click the percentage to refit; with the map focused, `↑` / `↓` move stages, `←` / `→` change fronts, `Home` / `End` jump to goal or final review. `F5` reloads and reconnects. Closing the GitLab pane or viewer does not stop the run; reopen the viewer from that CLI's palette while the run is live. The local service reads only the four viewer files and this run's projection, uses a single-use loopback authorization, and requires `/usr/bin/node` with `--permission`, `--allow-net`, and `--allow-fs-read`.
- **Decisions:** The orchestrator leads, plans with `swarm_plan`, and delegates stages with `task`; accepting a plan starts no agents, and replacing a plan swaps only stages that have not started. Workers deliver results (a crashed agent is restarted up to three times). A judge reads each result and advises only the lead; the lead answers `swarm_decide` with `redo` (with instructions) or `accept` (with a reason for the report). Each stage gets at most four rounds; the judge never blocks or pauses the run. The final review uses `swarm_finalize` and resolves or keeps every open point with a reason. MR review divides the change by review area; every area needs a reviewer. Multi-issue runs run a preflight before worktrees and may hold issues, admit verify-only work, or stop with a grouped notice; a board transition occurs only on a confirmed first implementation start with an unambiguous existing column mapping. The plugin never commits, pushes, opens MRs, or merges automatically.
- **Worker isolation:** Each worker shell command and its descendants see their own processes, assigned worktree, system tools, and private temporaries under Linux PID and mount namespaces via Bubblewrap; read-only tasks cannot edit the worktree. Network and local Docker stay available with a per-worktree Compose project name; this guards against accidents, not hostile code with Docker access.
- **Standalone `/swarm` chats:** The same extension is an omp plugin (`omp plugin link ./omp/swarm`; the Tern host links it once on load unless `TERN_GLAB_DISABLE_OMP_SWARM_INSTALL=1`). `/swarm` or `/swarm on` arms Swarm in the current checkout and branch without a worktree; `/swarm <request>` also sends the request (an attached image is readable by the lead before planning); `/swarm off` (or `/swarm` while active) closes it and removes private state. Outside a Git repository, it discovers direct-child repositories and builds a temporary workspace with one local clone per repository, leaving originals untouched. It refuses detached HEAD inside a repository, a directory with no repository in itself or its direct children, and active plan/vibe/precise/goal modes. Without panel launch flags, the extension stays dormant in normal chats. In a local Tern chat on Linux, the viewer can dock beside the chat as well.

### Managed Checkouts & Panel Publication

- **Managed clones:** Without a local checkout, the plugin can reuse a known checkout or clone full history into `~/.tern-glab/managed/<id>/repo`, with worktrees in `repo.worktrees/` beside it. It never creates a new temporary clone as fallback. A slow clone shows phase, elapsed time, and Git progress; it is interrupted only after 10 minutes without progress, and **Cancel clone** keeps marks intact.
- **Cleanup safeguards:** While the plugin is active, the host checks one registered unit per background round without network access. A clone is removable only after more than 48 hours since the newest real-use marker or modification anywhere in the unit (including Git metadata and linked worktrees). Open, pending, or unconfirmed sessions protect the unit across restarts. Local changes, ignored or untracked files, stash, unpublished history, links, and ownership or date doubts also prevent removal. Interrupted cleanup fences the unit and is never resumed automatically; export any work and follow the manual recovery guidance before removing anything by hand.
- **Panel state:** Each open GitLab pane publishes its current list or item and state/scope filters to the `panels` entry in `kv.json` (installed: `$XDG_STATE_HOME/tern/plugin-data/tern-glab-tui/kv.json` or `$TERN_CONFIG_DIR`; headless `tern serve` runs use a private temporary directory). No tokens, titles, bodies, working directory, or free-text search are published. Install the bundled skill with `cp -r skills/gitlab-panel ~/.agents/skills/gitlab-panel` (or your agent's skills directory); it reads `kv.json` and falls back to `tern capture --surfaces`. Third-party agent consumption is not yet verified end-to-end.

### Keyboard Shortcuts

#### MR List

| Key | Action |
| --- | --- |
| `j` / `k` or `↓` / `↑` | Move selection |
| `Enter` / `o` | Open selected MR |
| `/` | Focus search input (`Enter` submits, `Esc` blurs / clears) |
| `g` | Open repository / group switcher |
| `1`–`4` | Switch MR state (`Open`, `Merged`, `Closed`, `All`) |
| `[` / `]` | Previous / next page |
| `r` | Refresh list |
| `,` | Open settings |
| `Tab` / `Shift+Tab` | Switch section (`Merge Requests`, `Pipelines`, `Issues`) |
| `l` | Filter by labels (include / exclude with `:not`) |
| `f` | Open MR filters (author, assignee, reviewer, milestone, source/target branch, Draft/Ready) |
| `t` / `Shift+T` | Review selected MR with the agent (draft / Work with mode and model pickers) |

#### MR Detail

| Key | Action |
| --- | --- |
| `Esc` / `Backspace` | Back to MR list |
| `1`–`4` or `Tab` / `Shift+Tab` | Switch tabs (`Overview`, `Changes`, `Commits`, `Pipelines`) |
| `a` | Approve / remove approval |
| `c` | New comment (`Overview`) or inline diff comment (`Changes`) |
| `m` | Open Merge dialog |
| `d` | Toggle Draft / Ready |
| `Shift+X` | Close / Reopen MR (with confirmation) |
| `y` | Copy MR URL |
| `Shift+B` | Open MR in browser (bypasses link router) |
| `r` | Refresh MR detail |
| `s` / `u` | Toggle system notes / unresolved-only (`Overview`) |
| `v` / `w` / `f` | Cycle diff layout / toggle wrap / toggle all-files (`Changes`) |
| `j` / `k` | Navigate files (`Changes`), commits (`Commits`), or jobs (`Pipelines`) |
| `Enter` / `l` | Open job log drawer (`Pipelines`) |
| `p` | Play selected manual job (`Pipelines`) |
| `t` / `Shift+T` | Review MR with the agent (draft / Work with mode and model pickers) |
| `,` | Open settings |

#### Issues List

| Key | Action |
| --- | --- |
| `j` / `k` or `↓` / `↑` | Move selection |
| `Enter` / `o` | Open selected issue |
| `/` | Focus search input (`Enter` submits, `Esc` clears) |
| `l` | Open label filter picker (include / exclude with `:not`) |
| `n` | New issue |
| `1`–`3` | Switch issue state (`Open`, `Closed`, `All`) |
| `Space` | Mark / unmark the selected issue and move to the next row |
| `a` | Mark / unmark all issues on the page |
| `[` / `]` | Previous / next page |
| `r` | Refresh list |
| `g` | Open repository / group switcher |
| `Tab` / `Shift+Tab` | Switch section (`Merge Requests`, `Pipelines`, `Issues`) |
| `t` / `Shift+T` | Work on the selected issue with the agent (with 2+ marks, start a Swarm) |
| `Esc` | Clear search, then clear marks |
| `,` | Open settings |

#### Issue Detail

| Key | Action |
| --- | --- |
| `Esc` / `Backspace` | Back to issue list |
| `c` | New comment |
| `Shift+X` | Close / Reopen issue (with confirmation) |
| `s` | Toggle system notes |
| `t` / `Shift+T` | Work on the issue with the agent (draft / Work with mode and model pickers) |
| `y` | Copy issue URL |
| `Shift+B` | Open issue in browser (bypasses link router) |
| `r` | Refresh issue detail |
| `,` | Open settings |

#### Pipelines List

| Key | Action |
| --- | --- |
| `j` / `k` or `↓` / `↑` | Move selection |
| `Enter` / `o` | Open selected pipeline |
| `/` | Focus ref filter input |
| `n` | Run pipeline |
| `1`–`5` | Switch pipeline status (`All`, `Running`, `Passed`, `Failed`, `Manual`) |
| `[` / `]` | Previous / next page |
| `r` | Refresh list |
| `g` | Open repository / group switcher |
| `Tab` / `Shift+Tab` | Switch section (`Merge Requests`, `Pipelines`, `Issues`) |
| `Esc` | Clear ref filter |
| `,` | Open settings |

#### Pipeline Detail

| Key | Action |
| --- | --- |
| `Esc` / `Backspace` | Back to pipelines list |
| `j` / `k` or `↓` / `↑` | Navigate jobs |
| `Enter` / `l` | Open job log drawer |
| `p` | Play selected manual job |
| `Shift+R` | Retry pipeline |
| `Shift+X` | Cancel pipeline (with confirmation) |
| `y` | Copy pipeline URL |
| `Shift+B` | Open pipeline in browser (bypasses link router) |
| `r` | Refresh pipeline detail |
| `,` | Open settings |

#### Agent & Swarm

| Key | Action |
| --- | --- |
| `t` | Open the default agent with an unsent draft (`Work on <url> ` issue, `Review <url> ` MR); with 2+ marked issues, start a Swarm |
| `Shift+T` | Work/Review with the agent (omp: execution mode, then model; issue: `issue-<iid>` worktree); with 2+ marked issues, start a Swarm |
| `Space` / `a` | Mark one issue / all issues on the page (Issues list) |
| `Esc` | Cancel the execution-mode or model picker; dismiss an overlay |

#### Overlays & Editors

| Key | Action |
| --- | --- |
| `Ctrl+Enter` / `Cmd+Enter` | Submit comment, reply, or inline comment |
| `Ctrl+L` | Open line picker inside inline diff comment drawer |
| `Ctrl+Z` / `Cmd+Z` | Undo in comment/search editors |
| `Esc` | Close open dropdown first, else close overlay (preserving dirty comment drafts) |

## Configuration

Settings can be changed interactively with `,` (host selection among configured `glab` hosts, diff layout, wrap, default system notes visibility, and auto-refresh interval).

Optional environment variables on the host daemon:

- `TERN_GLAB_HOST` — preferred default configured `glab` hostname.
- `TERN_GLAB_PIN_PROJECT` / `TERN_GLAB_PIN_PROJECT_ID` — restrict the plugin to a single project path (and optional numeric ID) for safety/testing.
- `TERN_GLAB_DISABLE_RECENTS=1` — disable reading `~/.cache/glab-tui/recent_*.json` suggestions.
- `TERN_GLAB_DISABLE_OMP_SWARM_INSTALL=1` — skip the one-time `omp plugin link` for the standalone `/swarm` command when the Tern plugin loads.

## Development & Testing

The repository includes an isolated desktop-control end-to-end test suite backed by a stdlib Python loopback mock GitLab server (`tests/mock_gitlab.py`). It runs in a temporary sandbox under `/tmp` and never modifies your Tern config, daemon, or live GitLab instances.

```sh
bash scripts/test-e2e.sh
```

Requires `tern`, Bash, Git, `python3`, `curl`, and `jq` in `PATH`. On Linux the suite runs headless via `tern serve`; on macOS it opens an isolated window with its own control endpoint. The harness isolates `HOME`, XDG directories, Git config, and Tern data in a temporary sandbox. `E2E_GROUPS=54-56` (included in `all`) also requires `bun` in `PATH` or `BUN_BIN` with an absolute path.

Select one group with `E2E_GROUPS`:

| Value | Coverage |
| --- | --- |
| `all` (default) | Every scenario |
| `1-21` | Core MR browsing, diff, comments, approvals, links, and pipeline jobs |
| `issues` | Issues tab fixes |
| `22-26` | Agent drafts and prompts, agent switching, launch safety |
| `27-31` | Checkout discovery and clone, failures, panel publication and capture |
| `32-33` | Execution mode/model, skills, issue worktree/branch, cancellation, expiry (scenarios 32–34), `agent_command` change, unavailable catalog |
| `40` | Swarm observer ownership, streaming, and expiry |
| `41-48` | Swarm launch, argv, prompt, quoting, and install |
| `49-52` | Multi-issue Swarm launch |
| `53` | Focused regression: late Swarm refusal keeps the panel able to retry after restoring the extension |
| `54-56` | Swarm preflight/triage, verify-only admission in `dev`, retry, and board transition |

```sh
E2E_GROUPS=32-33 bash scripts/test-e2e.sh
```

Use `E2E_KEEP_SANDBOX=1` to preserve the sandbox and captures after a run; the harness prints the sandbox path. `TERN_BIN` selects another Tern executable.

Additional checks:

- Pure multi-issue and Swarm state checks: `bash scripts/test-multi-issue-pure.sh`.
- Managed checkout checks: `TMPDIR=/var/tmp bash tests/managed_checkout_check/run.sh leases` (also `disposal` and `cleanup`).
- Extension unit tests: `omp/swarm/logic/*.test.ts`.
- Swarm GUI test: `bash scripts/test-swarm-goal-gui.sh` runs the real Tern desktop on a private Linux virtual output (Tern 1.0.6+, `weston` with Pixman, `/usr/bin/dbus-daemon`, Git, Bash, Python 3 with Pillow, Bun, and the Node permissions above). Set `SWARM_TEST_ZOD` to `@oh-my-pi/omptype`'s `src/zod.ts`, `TERN_BIN` / `BUN_BIN` to select executables, and optionally `SWARM_GUI_EVIDENCE` to a private `0700` directory for captures and diagnostics. `SWARM_GUI_CASE` selects a case (`eight`, `chat`, `standalone`, `standalone-external`, and others). It never calls GitLab, models, or real agents.

## Project Layout

```text
plugin.toml                 # Tern plugin manifest (schema 1)
plugin/
  host.luau                 # Host-half block lifecycle, async isolation, mutations, timers
  window.luau               # Window-half palette command, agent launch, GitLab link router
  styles.css                # Scoped theme-variable CSS
  lib/
    auth.luau               # Trusted glab host profiles, RAM token cache, git detection
    gitlab.luau             # GitLab REST API v4 client over tern.fetch
    graphql.luau            # Fixed GitLab GraphQL operations with trust and pin checks
    state.luau              # Pure state model, node IDs, keyboard/event dispatcher, prompts
    view_list.luau          # Shared chrome + MR List TSP view
    view_detail.luau        # MR Detail TSP view (Overview, Changes, Commits, Pipelines)
    view_pipelines.luau     # Repo Pipelines list & detail TSP view
    view_issues.luau        # Issues list & detail TSP view (+ multi-issue marks)
    view_overlays.luau      # Modals & drawers (comment, inline diff, merge, job log, settings)
    view_loading.luau       # Agent-launch loading block
    diff.luau               # Unified diff hunk parser & context snippet builder
    url.luau                # URL/remote parsing, Markdown image neutralization, UTC age
    utf16.luau              # UTF-16 offset helpers for Tern native editors
    issue_worktree.luau     # Issue worktree create/reuse and verify-only checkout
    managed_checkout.luau   # Managed clones, registry, leases, publication
    swarm_preflight.luau    # Pure multi-issue preflight classification
    swarm_board.luau        # Pure board transition selection
    goal_viewer.luau        # Restricted local viewer service lifecycle
    goal_dock.luau          # Window Browser dock, CLI focus and explicit reopen
omp/swarm/
  index.ts                  # omp extension: single/multi-issue and MR-review Swarm
  logic/                    # Plan, worktrees, path guards, judge, mailbox, finalize
  viewer/                   # React Flow viewer, restricted service and offline dist/
skills/
  gitlab-panel/
    SKILL.md                # Agent skill: read the open GitLab panel from kv.json
scripts/
  test-e2e.sh               # Isolated sandbox E2E harness
  test-multi-issue-pure.sh  # Pure multi-issue Luau checks
  test-swarm-goal-gui.sh    # Private Tern desktop Swarm GUI check
  generate-glab-cli-docs.py # Regenerate the glab CLI reference
tests/
  mock_gitlab.py            # Loopback mock GitLab v4 server
```

See [AGENTS.md](AGENTS.md) for the full module list and invariants.

## License

MIT. See [LICENSE](LICENSE).
