# tern-glab-tui

A native [Tern](https://stencil.so/tern) terminal plugin for browsing, reviewing, and managing GitLab merge requests, CI pipelines, and issues (both `gitlab.com` and self-hosted GitLab instances) with mouse and keyboard controls.

![GitLab merge request in Tern with a side-by-side diff and an unresolved review thread](screenshots/merge-request-diff.png)

<details>
<summary>More screenshots: merge requests and pipeline jobs</summary>

![Open merge requests with filters, branches, and pipeline status](screenshots/merge-requests.png)

![GitLab pipeline with a manual staging deployment and a successful smoke test](screenshots/pipeline.png)

All screenshots use the local mock GitLab server from the [end-to-end tests](#development--testing).

</details>

## Features

- **Native Tern UI (`font = "sans"`):** Full-pane drilldown layout from MR List to MR Detail without an embedded browser or external TUI binary.
- **MR List:** Auto-detects the current repository from your pane's Git `origin` remote, with state filters (`Open`, `Merged`, `Closed`, `All`), scope filters (`Everyone`, `Reviewing`, `Assigned`, `Created`), live search (`/`), column sorting, pagination, and a repository/group switcher (`g`).
- **MR Detail:**
  - **Overview:** Approval status, reviewers/assignees, merge status, head pipeline, safe Markdown rendering (`run = false` on code blocks and remote images neutralized into links), discussions with system-note/unresolved filters, replies, and thread resolve/reopen.
  - **Changes:** Resizable file-tree split view (automatically collapses to stacked layout on narrow panes), Tern's native syntax-highlighted `diff` widget (`Auto` / `Unified` / `Split`, line wrap toggle, all-files mode), and a diff-version-pinned inline comment drawer with searchable line picker.
  - **Commits:** Selectable commit table with full commit message view and SHA copy.
  - **Pipelines:** Pipeline selector (including fork-project pipelines), per-job Retry/Cancel actions, and a bottom ANSI job log drawer that streams large logs into a bounded 512 KiB tail.
  - **Rebase:** When GitLab requires a conflict-free rebase for a fast-forward merge, select **Rebase** or, if project settings allow skipping CI, **Rebase without pipeline**. The pane tracks progress and refreshes the MR when GitLab finishes.
- **MR Actions:** Approve/unapprove, comment, reply, resolve/unresolve threads, inline diff comments, Draft/Ready toggle, Close/Reopen confirmation, and Merge with SHA pinning, squash, delete source branch, and version-aware auto-merge (`auto_merge` on GitLab `>= 17.11`, `merge_when_pipeline_succeeds` on older versions).
- **Clickable GitLab Links:** Clicking any GitLab MR, Issue, Pipeline, or Job link (`/-/merge_requests/<iid>`, `/-/issues/<iid>`, `/-/pipelines/<id>`, `/-/jobs/<id>`, and legacy forms) inside Tern opens it directly in a new **GitLab** block beside that pane. Hold **Shift** when clicking to open in the default browser instead.
- **Remote-Host Friendly:** All GitLab API requests (`tern.fetch`), `git` remote lookups, and `glab` credential lookups run strictly on the **host daemon**. In remote Tern sessions, your remote machine's network and `glab` auth are used while native UI frames stream to your local Tern window.

## Prerequisites

1. **Tern** (`0.9.51` or newer).
2. **`glab` CLI** authenticated for your GitLab host(s):
   ```sh
   glab auth login --hostname gitlab.example.com
   ```
   The plugin discovers configured HTTPS hosts from `glab`'s `config.yml` and resolves tokens on demand via `glab config get token --host <host>` into host-daemon memory only. Tokens are never written to plugin storage or logs, and unconfigured hosts are rejected without making network calls.

## Installation

### Quick install

```sh
tern plugin install github.com/Seljuke/tern-glab-tui
```

You can also paste `github.com/Seljuke/tern-glab-tui` into **Settings › Plugins › Install…**. To update later:

```sh
tern plugin install github.com/Seljuke/tern-glab-tui --force
```

### Local development link

```sh
git clone https://github.com/Seljuke/tern-glab-tui.git
tern plugin link ./tern-glab-tui
tern plugin list
```

You should see:

```text
tern-glab-tui 0.3.1 GitLab — 1 blocks, 0 lenses, window  ready
```

### Remote Tern sessions

- **Host only:** Installing on the remote host exposes **"New GitLab block"** in Command Palette for tabs connected to that host, running all GitLab traffic over the remote host's network.
- **Host + local window:** Installing on your local Tern machine as well enables the `alt+shift+cmd+g` shortcut and clickable GitLab link routing in your local window (links clicked in a remote tab still open the block on that remote host).

## Usage

- Open via Command Palette: **GitLab: Open** or **New GitLab block**
- Default shortcut: `Alt+Shift+Cmd+G`
- `Cmd+Click` (macOS) or `Ctrl+Click` (Windows/Linux) any GitLab MR, Issue, Pipeline, or Job link in a Tern terminal, file, or chat pane to open it in a new GitLab block (`Shift+Click` opens in the browser instead).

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

## Development & Testing

The repository includes an isolated desktop-control end-to-end test suite backed by a stdlib Python loopback mock GitLab server (`tests/mock_gitlab.py`). It runs in a temporary sandbox under `/tmp` and never modifies your Tern config, daemon, or live GitLab instances.

```sh
bash scripts/test-e2e.sh
```

Requires a macOS desktop session with `tern`, `python3`, `jq`, and `curl`.

## Project Layout

```text
plugin.toml                 # Tern plugin manifest (schema 1)
plugin/
  host.luau                 # Host-half block lifecycle, async isolation, mutations
  window.luau               # Window-half palette command & GitLab MR link router
  styles.css                # Scoped theme-variable CSS
  lib/
    auth.luau               # Trusted glab host profiles, RAM token cache, git detection
    gitlab.luau             # GitLab REST API v4 client over tern.fetch
    state.luau              # Pure state model, node IDs, keyboard/event dispatcher
    view_list.luau          # MR List TSP view
    view_detail.luau        # MR Detail TSP view (Overview, Changes, Commits, Pipelines)
    view_overlays.luau      # Modals & drawers (comment, inline diff, merge, job log, settings)
    diff.luau               # Unified diff hunk parser & context snippet builder
    url.luau                # URL/remote parsing, Markdown image neutralization, UTC age
    utf16.luau              # UTF-16 offset helpers for Tern native editors
scripts/
  test-e2e.sh               # Isolated sandbox E2E harness
tests/
  mock_gitlab.py            # Loopback mock GitLab v4 server
```
