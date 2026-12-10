# AGENTS.md

Repository guidance for coding agents working on `tern-glab-tui` (a native [Tern](https://stencil.so/tern) plugin for GitLab merge requests).

## Architecture & Layout

```text
plugin.toml                 # Tern manifest (schema = 1, block id = "gitlab")
plugin/
  host.luau                 # Host daemon half: block lifecycle, async guards, mutations, timers
  window.luau               # Window half: palette command + GitLab link router (50 ms load budget)
  styles.css                # Scoped CSS under [data-surface='plugin.tern-glab-tui.gitlab']
  lib/
    utf16.luau              # Pure: UTF-16 code-unit offsets for Tern input/editor
    url.luau                # Pure: RFC 3986 encoding, remote/MR URL parsing, image stripping, UTC age
    diff.luau               # Pure: bounded two-counter unified diff hunk parser & snippets
    state.luau              # Pure: state shape, canonical node IDs (M.IDS), key/event dispatcher
    auth.luau               # Host I/O: trusted glab host profiles, RAM token cache, git detection
    gitlab.luau             # Host I/O: GitLab REST v4 client over tern.fetch
    view_list.luau          # TSP view: shared chrome + MR list screen
    view_detail.luau        # TSP view: MR detail (Overview, Changes, Commits, Pipelines)
    view_pipelines.luau     # TSP view: repo Pipelines list & detail
    view_issues.luau        # TSP view: Issues list & detail
    view_overlays.luau      # TSP view: modal dialogs & drawers
scripts/
  test-e2e.sh               # Isolated sandboxed desktop Tern E2E suite
tests/
  mock_gitlab.py            # Stdlib Python loopback mock GitLab REST v4 server
```

### Module Boundaries
- Keep `plugin/lib/{utf16,url,diff,state}.luau` pure (no `tern` global calls).
- Keep `plugin/window.luau` lightweight with **zero** heavy `require(...)` calls (Tern enforces a 50 ms window-hook budget; host hooks have a 2 s budget).
- All GitLab network traffic, `git` repo detection, and `glab` credential lookups belong strictly in the host half (`plugin/host.luau`, `auth.luau`, `gitlab.luau`) so remote Tern sessions use the host machine's network.

## Security & Trust Invariants

- **Trusted host registry (`plugin/lib/auth.luau`):** Validate every host against configured HTTPS hosts in `glab`'s `config.yml` (or the loopback-only `TERN_GLAB_MOCK_*` triple for tests) before resolving credentials or calling `tern.fetch`. Never grant trust to arbitrary hosts from clicked links, saved pane state, git remotes, or Settings.
- **Credential handling:** Resolve tokens only via `glab config get token --host <host>` into host-VM RAM cache. Never parse token fields from YAML, never persist tokens to `tern.kv` or `save()`, and never log tokens, `Authorization` headers, or raw `glab` stderr/stdout.
- **Untrusted Markdown:** Always pass MR descriptions and discussion note bodies through `url.strip_remote_images(...)` and render with `tern.ui.md(text, { run = false })`.
- **401 & write safety:** Replay at most once on 401 only when a forced token refresh returns a **different** token and the request is `GET` (or explicitly opted in). Never auto-retry mutations (`PUT /merge`, `POST /discussions`, etc.) on 409, 400, or timeouts.
- **Project pin guard:** Preserve `TERN_GLAB_PIN_PROJECT` / `TERN_GLAB_PIN_PROJECT_ID` enforcement in `auth.luau` and `gitlab.luau`.

## Tern 0.9.51 SDK & Luau Constraints

- **Decoded JSON arrays:** `tern.json.decode` returns arrays with a protected metatable — `table.clone` raises; copy elements explicitly. Tag empty arrays with `tern.json.array({})` before encoding/saving.
- **Lua patterns:** Luau/Lua patterns do not support quantifiers on capture groups (`(...)?`); match/strip optional segments explicitly.
- **TSP node rules:**
  - Every region root (`main`, `dock`, `layer`) must be a container (`tern.ui.col(...)`).
  - Raw `ui.node("table", ...)` rows use a map `cells = { [colId] = Cell }` (not positional arrays).
  - `["end"]` and `foot` props on `card`/`overlay` must name the exact full node ID of a direct child; keep node IDs synchronized with `state.IDS`.
  - Never use reserved pointer action `"copy"` (Tern intercepts it before `event`); use `"copy_url"`, `"copy_branch"`, `"copy_log"`, etc.
  - Native `input`/`editor` offsets (`cursor`, `anchor`, `edit.from/to/len`) are UTF-16 code units — use `plugin/lib/utf16.luau`.
  - `ansi` requires `max = { h = ... }` alongside `follow = true` to auto-scroll to the tail.
  - Job log fetches must stream via `tern.fetch` `opts.stream` into a bounded tail (512 KiB) so logs >16 MiB never hit Tern's buffered-body cap.
- **Key precedence (`state.luau`):** Always enforce `1) open select menu → 2) focused text field → 3) active modal overlay → 4) view shortcuts` so typing inside editors/comboboxes never triggers MR mutations.
- **Async isolation (`host.luau`):** Check `is_current(...)` (pane alive, not stopped, host unchanged, monotonic `req_seq` matches) before any state write, `cx:render()`, `cx:toast()`, `cx:copy()`, `cx:open()`, or timer re-arm. Preserve existing section data during background/post-mutation refreshes (stale-while-revalidate).
- **Styles (`plugin/styles.css`):** Scope every selector under `[data-surface='plugin.tern-glab-tui.gitlab']`. Use Tern theme variables only (`--t1..--t4`, `--l1..--l2`, `--ok`, `--warn`, `--bad`, `--accent`, `--card`, `--sf-lh`); no literal hex colors, `cursor` overrides, or unsupported CSS at-rules (`@container`, `@import`).
- **API lookup:** Check `tern docs <page>` or generate types with `tern plugin types /tmp/tern-types` before relying on new Tern SDK props or events.

## Verification

Run the isolated desktop-control E2E suite after any code change:

```sh
bash scripts/test-e2e.sh
```

- Spins up a loopback mock GitLab server (`tests/mock_gitlab.py`) and an isolated sandbox Tern window under `/tmp` without touching the user's real Tern config, daemon, or live GitLab instances.
- After editing locally while linked, reload with `tern plugin reload tern-glab-tui` and confirm `tern plugin list` reports `ready` with zero problems.
- Keep `scripts/test-e2e.sh` (`set -euo pipefail`) and `tests/mock_gitlab.py` free of real hostnames, tokens, or personal data.
