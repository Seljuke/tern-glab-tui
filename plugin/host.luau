--!strict
-- Host half entry for tern-glab-tui: block lifecycle, async request isolation, mutations, and timers.

local auth = require("./lib/auth")
local gitlab = require("./lib/gitlab")
local state_mod = require("./lib/state")
local swarm_state = require("./lib/swarm_state")
local goal_viewer = require("./lib/goal_viewer")
local url = require("./lib/url")
local view_detail = require("./lib/view_detail")
local view_issues = require("./lib/view_issues")
local view_list = require("./lib/view_list")
local view_overlays = require("./lib/view_overlays")
local view_pipelines = require("./lib/view_pipelines")
local view_loading = require("./lib/view_loading")
local constellation_ansi = require("./lib/constellation_ansi")
local issue_worktree = require("./lib/issue_worktree")
local managed_checkout = require("./lib/managed_checkout")
local checkout_disposal = require("./lib/checkout_disposal")
local clone_progress = require("./lib/clone_progress")
local temporary_checkout = require("./lib/temporary_checkout")
local issue_marks = require("./lib/issue_marks")
local project_notes = require("./lib/project_notes")
local agent_prep = require("./lib/agent_prep")
local git_argv = require("./lib/git_argv")
local shell_argv = require("./lib/shell_argv")
local agent_models = require("./lib/agent_models")
local swarm_preflight = require("./lib/swarm_preflight")
local board_io = require("./lib/board_io")
local swarm_board_mailbox = require("./lib/swarm_board_mailbox")

-- Bounded total deadline (ms) for a multi take's preflight. Late
-- callbacks after cancel/deadline are ignored (loading_alive guard).
local SWARM_PREFLIGHT_DEADLINE_MS = 30000

-- Forward declaration: defined below with the loading helpers.
local loading_alive: (LoadingEntry) -> boolean

-- Reuse the verified project only for this take and its worktree preparation.
local preflight_projects: { [LoadingEntry]: gitlab.ProjectIdentity } = setmetatable({}, { __mode = "k" })

local function run_swarm_preflight(entry: LoadingEntry, done: (swarm_preflight.Selection?) -> ())
	local marked, project_id = entry.iids, entry.project_id
	if marked == nil or #marked < 2 or #marked > 24 or project_id == nil then
		done(nil)
		return
	end

	local deadline_at = tern.now() + SWARM_PREFLIGHT_DEADLINE_MS
	local settled = false
	local finish_scan: (() -> ())? = nil
	local timer: any = nil
	local function finish(selection: swarm_preflight.Selection?)
		if settled then
			return
		end
		settled = true
		if timer ~= nil then
			pcall(function()
				timer:cancel()
			end)
		end
		if loading_alive(entry) then
			done(selection)
		end
	end
	local function keep_going(): boolean
		return not settled and loading_alive(entry) and tern.now() < deadline_at
	end
	local ok_timer, deadline_timer = pcall(tern.timer, SWARM_PREFLIGHT_DEADLINE_MS, function()
		if settled or not loading_alive(entry) then
			return
		end
		if finish_scan ~= nil then
			finish_scan()
		else
			-- No trusted project was resolved before the deadline.
			finish(nil)
		end
	end)
	if not ok_timer then
		finish(nil)
		return
	end
	timer = deadline_timer

	gitlab.resolve_project_identity(entry.host, entry.project_path, project_id, function(project)
		if not keep_going() or project == nil or not state_mod.valid_worktree_branch_name(project.default_branch) then
			finish(nil)
			return
		end
		local accessors = {
			get_project = function()
				return { id = project.id, default_branch = project.default_branch, dev_branch = "dev" }
			end,
			get_issue = function(iid, cb)
				gitlab.get_issue(entry.host, project, iid, cb, keep_going)
			end,
			closed_by = function(iid, cb)
				gitlab.closed_by(entry.host, project, iid, cb, keep_going)
			end,
			related_merge_requests = function(iid, cb)
				gitlab.related_merge_requests(entry.host, project, iid, cb, keep_going)
			end,
			related_branches = function(iid, cb, issue_id)
				gitlab.related_branches(entry.host, project, iid, cb, keep_going, issue_id)
			end,
		}
		finish_scan = swarm_preflight.preflight_project({
			accessors = accessors,
			project_id = project_id,
			issue_iids = marked,
			deadline_ms = deadline_at,
			now_ms = tern.now,
			cancelled = function()
				return not loading_alive(entry)
			end,
		}, function(res)
			if settled or not loading_alive(entry) then
				return
			end
			local selection = if res.ok and gitlab.profile_for_project(entry.host, project) ~= nil then res.selection else nil
			if selection ~= nil then
				entry.swarm_excluded = selection.excluded
				if #selection.admitted > 0 then
					preflight_projects[entry] = project
				end
			end
			finish(selection)
		end)
	end, keep_going)
end

local BROWSER_BYPASS_SUFFIX = "#tern-glab-browser"
local SEARCH_DEBOUNCE_MS = 250
local AGENT_LAUNCH_TTL_MS = 300000
local AGENT_LAUNCH_HEX = "0123456789abcdef"
local AGENT_GIT_BINS = { "git", "/usr/bin/git", "/opt/homebrew/bin/git", "/usr/local/bin/git" }
local CHECKOUT_SEARCH_TIMEOUT_MS = 10000
local CHECKOUT_SEARCH_MAX_BYTES = 1048576
local CHECKOUT_PRUNE_NAMES = { "node_modules", ".cache", ".npm", ".var", "snap", "Library", ".Trash", ".tern-glab" }

type AgentTarget = {
	mode: "draft" | "work",
	kind: string,
	host: string,
	project_path: string,
	iid: number,
	sha: string?,
	project_id: number?,
	-- Multi-issue Swarm (2–24 ascending); absent for single issue.
	iids: { number }?,
}

type CheckoutStorage = "legacy" | "managed"

type PendingAgentLaunch = {
	mode: "draft" | "work",
	kind: string,
	host: string,
	project_path: string,
	iid: number,
	sha: string?,
	project_id: number?,
	iids: { number }?,
	cwd: string,
	storage: CheckoutStorage?,
	cache_repo: string?,
	unit: managed_checkout.Unit?,
	taking: boolean?,
	expires_at: number,
	pane: number,
}

local pending_launches: { [string]: PendingAgentLaunch } = {}

-- A pane-to-launch association is authoritative only inside the host VM
-- that saw the take, start, and exit. The lease itself survives that VM.
type ManagedLaunch = {
	unit: managed_checkout.Unit,
	origin: number,
	window: string?,
	client: number?,
	token: string,
	cwd: string?,
	handed_off: boolean?,
	preparing: boolean?,
	pane: number?,
	reported: number?,
	bound: boolean?,
	exited: boolean?,
	cancelled: boolean?,
	ambiguous: boolean?,
	updating: boolean?,
	retry: number?,
}

local managed_launches: { [string]: ManagedLaunch } = {}
local managed_agent_panes: { [number]: string } = {}
local managed_spawn_tokens: { [string]: string } = {}
local managed_spawn_available = false

local function settle_managed_launch(id: string, lease: ManagedLaunch)
	if managed_launches[id] ~= lease or lease.updating or lease.ambiguous then return end
	local pane = lease.pane
	local bind = pane ~= nil and lease.reported == pane and not lease.bound
	local close = pane ~= nil and lease.bound and lease.exited
	if not lease.cancelled and not bind and not close then return end
	lease.updating = true
	local function complete(ok: boolean, reason: string?)
		if ok then
			lease.updating = nil
			lease.retry = nil
			if bind then
				lease.bound = true
				settle_managed_launch(id, lease)
			else
				managed_launches[id] = nil
				managed_spawn_tokens[lease.token] = nil
				if pane then managed_agent_panes[pane] = nil end
			end
		elseif reason == "lock_busy" then
			-- Preserve the observed transition and retry off the launch path.
			-- Retrying never declares a held or stale lock to be abandoned.
			local delay = math.min(if lease.retry then lease.retry * 2 else 50, 5000)
			lease.retry = delay
			tern.timer(delay, function()
				lease.updating = nil
				settle_managed_launch(id, lease)
			end)
		else
			lease.updating = nil
		end
	end
	if lease.cancelled then
		managed_checkout.cancel_use(lease.unit, id, complete)
	elseif bind and pane then
		managed_checkout.bind_agent(lease.unit, id, pane, complete)
	elseif close and pane then
		managed_checkout.end_agent(lease.unit, id, pane, complete)
	end
end

local function cancel_managed_launch(id: string, after_handoff: boolean)
	local lease = managed_launches[id]
	if not lease or lease.preparing or lease.pane or (lease.handed_off == true) ~= after_handoff then return end
	lease.cancelled = true
	settle_managed_launch(id, lease)
end

local function set_managed_preparing(id: string, preparing: boolean)
	local lease = managed_launches[id]
	if lease then lease.preparing = preparing end
end

local function reply_managed_launch(id: string, value: any, send: (any) -> ())
	local lease = managed_launches[id]
	if not lease or value.ok ~= true then
		send(value)
		return
	end
	managed_checkout.note_use(lease.unit, id, function(marked)
		if not marked or lease.cancelled then
			cancel_managed_launch(id, false)
			send({ ok = false, error = "managed_checkout_unavailable" })
			return
		end
		lease.cwd = value.cwd
		lease.handed_off = true
		value.managed_checkout = true
		if managed_spawn_available then
			managed_spawn_tokens[lease.token] = id
			value.managed_spawn = lease.token
		end
		send(value)
	end)
end

local function managed_agent_event(ev: any)
	local data = ev.data
	local lease = managed_launches[data.id]
	if not lease or not lease.handed_off or lease.cancelled or data.pane ~= lease.origin
		or ev.window ~= lease.window or ev.client ~= lease.client then return end
	if data.type == "agent_start_failed" then
		if data.no_start == true then cancel_managed_launch(data.id, true) end
		return
	end
	local pane = data.agent_pane
	if type(pane) ~= "number" or pane <= 0 or pane >= 2 ^ 53 or pane ~= math.floor(pane) then return end
	-- Window IDs can carry a remote tag above bit 44. Only use the
	-- reported host-local part to check the independent spawn proof.
	local native = pane % 2 ^ 44
	if native == lease.origin or (lease.pane and lease.pane ~= native) then return end
	lease.reported = native
	settle_managed_launch(data.id, lease)
end

local function managed_command_marker(command: string): (string?, string?)
	local original, token = string.match(command, "^(.*) # tern%-glab%-lease:([a-f0-9]+)$")
	if not token or #token ~= 32 then return nil, nil end
	return original, token
end

local managed_spawn_hook = pcall(tern.on, "spawn", function(spec: any)
	local env = spec.env
	local pane = tonumber(env.TERN_PANE) or tonumber(env.TERN_WINDOW_PANE)
	local previous = if pane then managed_agent_panes[pane] else nil
	if previous then
		-- A later program in the same pane makes a future pane exit
		-- insufficient to prove that the original program is gone.
		local lease = managed_launches[previous]
		if lease then lease.ambiguous = true end
		return nil
	end
	local args = spec.args
	if #args < 2 or args[#args - 1] ~= "-c" then return nil end
	local original, token = managed_command_marker(args[#args])
	local id = if token then managed_spawn_tokens[token] else nil
	local lease = if id then managed_launches[id] else nil
	if not original or not id or not lease or lease.cancelled or spec.cwd ~= lease.cwd then return nil end
	if (lease.window == nil and tonumber(env.TERN_WINDOW_PANE) ~= pane)
		or (lease.window ~= nil and (tonumber(env.TERN_PANE) ~= pane or env.TERN_WINDOW_KEY ~= lease.window))
		or not pane or pane <= 0 or pane >= 2 ^ 44 or pane ~= math.floor(pane) or pane == lease.origin then return nil end
	if lease.pane then
		lease.ambiguous = true
		return nil
	end
	-- The pane number comes from Tern's spawn, never from inventory or
	-- the caller alone. Observe exits even if IPC hasn't arrived yet.
	lease.pane = pane
	managed_agent_panes[pane] = id
	if lease.reported == pane then
		tern.timer(1, function() settle_managed_launch(id, lease) end)
	end
	args[#args] = original
	return spec
end)

local managed_reopen_hook = pcall(tern.on, "reopen", function(ev: any)
	-- Tern stores the original command and appends resume arguments.
	-- Strip our shell comment first; a reopened pane is not this take.
	local original = managed_command_marker(ev.command)
	return original
end)
managed_spawn_available = managed_spawn_hook and managed_reopen_hook

-- In-flight `agent_launch_options` catalog queries, keyed by launch
-- id. One query per id at a time; cleared on reply, cancel, pane
-- exit, and unload.
local agent_launch_options_in_flight: { [string]: { cancel: () -> () } } = {}

-- Defined after loading_cancel; releases a never-taken launch
-- (pending entry, in-flight catalog query, loading block, and the
-- origin's agent_pending flag) exactly once and idempotently.
local release_pending_launch: (string) -> () = nil

type RunningEntry = {
	state: any,
	cx: any,
	refresh_timer: any?,
	search_timer: any?,
	mr_timer: any?,
	checkout_op: any?,
}

local running: { [number]: RunningEntry } = {}

type LaunchMarkCleanup = {
	host: string,
	project_id: number,
	iids: { number },
	pane: number,
	board: {
		project: string,
		iids: { number },
		origin: RunningEntry,
		expires_at: number,
	}?,
}

-- One-shot handoff to the origin's confirmed agent_started message.
local launch_mark_cleanup: { [string]: LaunchMarkCleanup } = {}

local function cancel_timer(t: any?)
	if t ~= nil then
		pcall(function()
			t:cancel()
		end)
	end
end

type CheckoutOp = {
	host: string?,
	cancelled: boolean,
	done: boolean,
	child: any?,
	unit: managed_checkout.Unit?,
	previous: string?,
	borrow_legacy: boolean?,
	reuse_legacy: (() -> ())?,
	timer: any?,
	meter: clone_progress.Meter?,
	notice: string?,
}

local cancel_checkout_op: (CheckoutOp) -> () = nil

local active_ops: { [CheckoutOp]: boolean } = {}

local function retire(pane_id: number)
	-- May be the agent pane, not a GitLab block in `running`.
	goal_viewer.close_pane(pane_id)
	local entry = running[pane_id]
	if entry == nil then
		return
	end
	entry.state.stopped = true
	if entry.checkout_op ~= nil then
		cancel_checkout_op(entry.checkout_op)
		entry.checkout_op = nil
	end
	cancel_timer(entry.refresh_timer)
	cancel_timer(entry.search_timer)
	cancel_timer(entry.mr_timer)
	entry.refresh_timer = nil
	entry.search_timer = nil
	running[pane_id] = nil
end

local function is_pane_alive(pane_id: number): boolean
	local ok, panes = pcall(tern.pane.list)
	if not ok or type(panes) ~= "table" then
		return true
	end
	for _, p in panes do
		if type(p) == "table" and p.pane == pane_id then
			return true
		end
	end
	return false
end

local function is_current(
	state: any,
	expected_host: string?,
	req_slot: string?,
	req_id: number?,
	section_name: string?,
	section_group: ("mr" | "pipeline" | "issue")?
): boolean
	if state.stopped then
		return false
	end
	local entry = running[state.pane]
	if entry == nil or entry.state ~= state then
		return false
	end
	if not is_pane_alive(state.pane) then
		retire(state.pane)
		return false
	end
	if expected_host ~= nil and state.host ~= expected_host then
		return false
	end
	if section_name ~= nil then
		if section_group == "pipeline" then
			if state.pipeline_detail == nil or state.pipe_section_req_ids[section_name] ~= req_id then
				return false
			end
		elseif section_group == "issue" then
			if state.issue_detail == nil or state.issue_section_req_ids[section_name] ~= req_id then
				return false
			end
		else
			if state.detail == nil or state.section_req_ids[section_name] ~= req_id then
				return false
			end
		end
	elseif req_slot ~= nil then
		if state[req_slot] ~= req_id then
			return false
		end
	end
	return true
end

local function trim_env(name: string): string
	local v = tern.getenv(name)
	if type(v) ~= "string" then
		return ""
	end
	return string.match(v, "^%s*(.-)%s*$") or ""
end

local function agent_state_current(state: any): boolean
	if state.stopped then
		return false
	end
	local entry = running[state.pane]
	return entry ~= nil and entry.state == state
end

local function is_checkout_live(state: any, op: CheckoutOp): boolean
	local entry = running[state.pane]
	return not op.cancelled and not op.done and entry ~= nil and entry.checkout_op == op
		and state.host == op.host and agent_state_current(state)
end

local function set_checkout_status(cx: any, state: string?, msg: string?)
	pcall(function()
		cx:status(if state ~= nil then state else nil, if msg ~= nil then { msg = msg } else nil)
	end)
end

local function clear_checkout_status(cx: any)
	set_checkout_status(cx, nil, nil)
end

local function agent_hex_random(): string
	local out = {}
	for i = 1, 32 do
		local idx = math.random(16)
		out[i] = string.sub(AGENT_LAUNCH_HEX, idx, idx)
	end
	return table.concat(out)
end

-- Locally approved external checkouts, keyed by host/project/path.
-- An approval is for use only, never proof of managed ownership.
local function load_approved_checkouts(): { [string]: boolean }
	local ok, v = pcall(tern.kv.get, "approved_checkouts")
	if ok and type(v) == "table" then
		local out: { [string]: boolean } = {}
		for k, val in v do
			if type(k) == "string" and val == true then
				out[k] = true
			end
		end
		return out
	end
	return {}
end

local function checkout_identity(host: string, project_path: string, path: string): string
	return host .. "/" .. project_path .. "\0" .. path
end

-- Keep a non-write worktree refusal on its original checkout on retake.
-- Safe legacy migration does not require a memory of a write failure.
local legacy_nonwrite_refusals: { [string]: boolean } = {}

local function is_checkout_approved(host: string, project_path: string, path: string): boolean
	return load_approved_checkouts()[checkout_identity(host, project_path, path)] == true
end

local function approve_checkout(host: string, project_path: string, path: string)
	local approved = load_approved_checkouts()
	approved[checkout_identity(host, project_path, path)] = true
	pcall(tern.kv.set, "approved_checkouts", approved)
end

type CheckoutGit = { root: string, common: string }

local function run_checkout_git(args: { string }, cb: (any?) -> (), bin_idx: number?)
	local idx = bin_idx or 1
	local bin = AGENT_GIT_BINS[idx]
	if bin == nil then cb(nil); return end
	local ok = pcall(tern.process.run, git_argv.argv(bin, args), {
		cwd = tern.plugin.data,
		timeout_ms = 2000,
		env = { GIT_TERMINAL_PROMPT = "0", LC_ALL = "C" },
	}, cb)
	if not ok then run_checkout_git(args, cb, idx + 1) end
end

-- `root` is the launch cwd; `common` identifies the Git behind it.
-- Independent and ordinary linked MR worktrees keep their cwd. Only the
-- known issue-worktree layout routes back to its verified principal.
local function git_root_for(path: string, cb: (CheckoutGit?, boolean) -> ())
	run_checkout_git({
		"-C", path, "rev-parse", "--path-format=absolute",
		"--show-toplevel", "--git-dir", "--git-common-dir",
	}, function(r)
		if not r or r.timed_out then cb(nil, true); return end
		if r.status ~= 0 then
			local not_git = r.status == 128 and string.find(r.stderr or "", "not a git repository", 1, true) ~= nil
			cb(nil, not not_git)
			return
		end
		local root, dir, common = string.match(r.stdout or "", "^(/[^\r\n]*)\r?\n(/[^\r\n]*)\r?\n(/[^\r\n]*)\r?\n?$")
		if not root or not dir or not common then cb(nil, true); return end
		if dir == common then cb({ root = root, common = common }, false); return end
		local prefix = common .. "/worktrees/"
		if string.sub(dir, 1, #prefix) ~= prefix then cb(nil, true); return end
		if not string.match(root, "^(.+)%.worktrees/issue%-%d+$") then
			cb({ root = root, common = common }, false)
			return
		end
		local principal = string.match(common, "^(.+)/[^/]+$")
		if not principal then cb(nil, true); return end
		run_checkout_git({ "-C", principal, "rev-parse", "--path-format=absolute", "--show-toplevel" }, function(main)
			if not main or main.timed_out or main.status ~= 0
				or string.match(main.stdout or "", "^([^\r\n]+)\r?\n?$") ~= principal then cb(nil, true); return end
			cb({ root = principal, common = common }, false)
		end)
	end)
end

-- Match the configured URL, not a remote URL after `insteadOf`. No
-- match on a completed read is distinct from indeterminate validation.
local function validate_checkout(path: string, host: string, project_path: string, cb: (CheckoutGit?, boolean) -> ())
	git_root_for(path, function(checkout, uncertain)
		if not checkout then cb(nil, uncertain); return end
		run_checkout_git({ "-C", checkout.root, "config", "--get-regexp", "^remote\\..*\\.url$" }, function(r)
			if not r or r.timed_out or (r.status ~= 0 and r.status ~= 1) or r.stderr ~= "" then cb(nil, true); return end
			if r.status == 1 then cb(nil, false); return end
			local output = r.stdout or ""
			if #output >= CHECKOUT_SEARCH_MAX_BYTES then cb(nil, true); return end
			for line in string.gmatch(output, "[^\r\n]+") do
				local remote_url = string.match(line, "^%S+%s+(%S+)%s*$")
				local parsed = if remote_url then url.parse_git_remote(remote_url) else nil
				if parsed and parsed.host == host and parsed.project_path == project_path then
					cb(checkout, false)
					return
				end
			end
			cb(nil, false)
		end)
	end)
end

local function legacy_identity(host: string, project: string, checkout: CheckoutGit): string?
	local repo = managed_checkout.legacy_path(host, project, true)
	if repo and (checkout.root == repo or checkout.common == repo .. "/.git") then return repo end
	return nil
end

local function discard_checkout_unit(op: CheckoutOp)
	local unit = op.unit
	op.unit = nil
	if unit then managed_checkout.discard(unit) end
end

local function cleanup_checkout_op(op: CheckoutOp)
	if op.timer ~= nil then
		cancel_timer(op.timer)
		op.timer = nil
	end
	active_ops[op] = nil
	discard_checkout_unit(op)
end

cancel_checkout_op = function(op: CheckoutOp)
	if op.cancelled then return end
	op.cancelled = true
	if op.timer ~= nil then
		cancel_timer(op.timer)
		op.timer = nil
	end
	if op.child ~= nil then
		-- Only the exit callback may reclaim a reservation once Git starts.
		pcall(function() op.child:kill("kill") end)
	else
		cleanup_checkout_op(op)
	end
end

local function run_process(argv: { string }, opts: { [string]: any }, cb: (any) -> ())
	local ok = pcall(function()
		tern.process.run(argv, opts, cb)
	end)
	if not ok then
		cb({ status = -1, stdout = "", stderr = "", timed_out = false })
	end
end

-- Swarm runtime floor: omp ≥ 19.8.14, Tern ≥ 1.0.4 (checked at Swarm take only).
local SWARM_OMP_MIN = { 19, 8, 14 }
local SWARM_TERN_MIN = { 1, 0, 4 }
-- Last version-gate failure detail for window toast (set only on refuse).
local swarm_runtime_reason: string? = nil

local function parse_semver_tuple(text: string): (number?, number?, number?)
	local a, b, c = string.match(text, "(%d+)%.(%d+)%.(%d+)")
	if a == nil then
		return nil, nil, nil
	end
	return tonumber(a) :: number, tonumber(b) :: number, tonumber(c) :: number
end

local function semver_ge(a: number, b: number, c: number, min: { number }): boolean
	if a ~= min[1] then
		return a > min[1]
	end
	if b ~= min[2] then
		return b > min[2]
	end
	return c >= min[3]
end

local function swarm_data_dir(): string
	return tostring(tern.plugin.data) .. "/swarm"
end

local function swarm_extension_path(): string
	return tostring(tern.plugin.dir) .. "/omp/swarm/index.ts"
end

-- Installing this Tern plugin also makes the standalone /swarm chat command
-- available to omp. The omp plugin link is idempotent and remembered in this
-- plugin's kv, so reloads do not spawn omp again. Tests can opt out with
-- TERN_GLAB_DISABLE_OMP_SWARM_INSTALL=1.
local OMP_SWARM_INSTALL_KV = "omp_swarm_link"
local function ensure_omp_swarm_plugin()
	if trim_env("TERN_GLAB_DISABLE_OMP_SWARM_INSTALL") == "1" then
		return
	end
	local target = tostring(tern.plugin.dir) .. "/omp/swarm"
	if string.sub(target, 1, 1) ~= "/" then
		return
	end
	local ok_files, present = pcall(function()
		return tern.fs.exists(target .. "/package.json") == true
			and tern.fs.exists(target .. "/index.ts") == true
	end)
	if not ok_files or present ~= true then
		return
	end
	local ok_marker, marker = pcall(tern.kv.get, OMP_SWARM_INSTALL_KV)
	if ok_marker and marker == target then
		return
	end
	run_process({ "omp", "plugin", "link", target }, { cwd = tern.plugin.data, timeout_ms = 15000 }, function(r: any)
		if type(r) == "table" and r.status == 0 then
			pcall(tern.kv.set, OMP_SWARM_INSTALL_KV, target)
		else
			pcall(tern.log.warn, "OMP /swarm plugin link failed; run: omp plugin link " .. target)
		end
	end)
end

-- launch id must be hex so the state path cannot escape the swarm dir.
local function is_safe_swarm_launch_id(id: any): boolean
	return type(id) == "string" and string.match(id, "^[0-9a-fA-F]+$") ~= nil and #id >= 8 and #id <= 64
end

local function swarm_state_path_for(launch_id: string): string?
	if not is_safe_swarm_launch_id(launch_id) then
		return nil
	end
	return swarm_data_dir() .. "/" .. launch_id .. ".json"
end

local BOARD_MAILBOX_MAX_BYTES = 4096
local BOARD_MAILBOX_POLL_MS = 250
local BOARD_RUN_LEASE_MS = 6 * 60 * 60 * 1000
local BOARD_FEEDBACK: { [string]: string } = {
	["already-attempted"] = " already had a board update attempt in this launch.",
	["already-destination"] = " is already in Doing.",
	["ambiguous-destination"] = " has multiple eligible Doing destinations.",
	["ambiguous-label"] = " has conflicting board label identities.",
	["ambiguous-status"] = " has conflicting board status identities.",
	["board-filter-conflict"] = " cannot move without removing a required board filter label.",
	["board-out-of-scope"] = " is outside the Doing board's configured filters.",
	["board-scope-unverified"] = " has no verified board scope.",
	["current-done-or-later"] = " is already in a later workflow position.",
	["current-unknown"] = " has an unknown or unverified workflow position.",
	["diverged"] = " changed during its board transition; no retry was made.",
	["group-board-unverified"] = " has no verified applicable group board.",
	["identity-mismatch"] = " could not be matched to the GitLab work item.",
	["issue-closed"] = " is closed; its board position was not changed.",
	["no-destination"] = " has no applicable Doing destination.",
	["pin-blocked"] = " is no longer allowed by the project pin.",
	["predecessor-conflict"] = " has conflicting workflow positions.",
	["predecessor-unknown"] = " is not in a verified Backlog or Ready position.",
	["project-mismatch"] = " could not be matched to the launch project.",
	["project-read-failed"] = " cannot verify the launch project on GitLab.",
	["read-failed"] = " could not be checked because its board data was unavailable.",
	["read-incomplete"] = " has incomplete board data.",
	["status-read-unavailable"] = " has no verifiable board status mapping.",
	["untrusted-host"] = " no longer has a trusted GitLab host.",
	["unverified-destination"] = " has no verified Doing destination.",
	["write-failed"] = " could not be moved to Doing.",
}

type BoardMailboxWatch = { pane: number, timer: any? }
local board_mailboxes: { [string]: BoardMailboxWatch } = {}

local function stop_board_mailbox(id: string)
	local watch = board_mailboxes[id]
	if watch ~= nil then
		board_mailboxes[id] = nil
		cancel_timer(watch.timer)
		watch.timer = nil
	end
end

local function start_board_mailbox(id: string, rec: LaunchMarkCleanup, origin: RunningEntry)
	local board = rec.board
	local started_at = tern.now()
	if board == nil or board.origin ~= origin or started_at >= board.expires_at then
		return
	end
	local name = swarm_board_mailbox.mailbox_file_name(id)
	if name == nil then
		return
	end
	local path = swarm_data_dir() .. "/" .. name
	-- The take deadline bounds the acknowledgement, not the investigation.
	local expires_at = started_at + BOARD_RUN_LEASE_MS
	local watch: BoardMailboxWatch = { pane = rec.pane }
	board_mailboxes[id] = watch

	local function is_live(): boolean
		return board_mailboxes[id] == watch and running[watch.pane] == origin and tern.now() < expires_at
	end

	local launch = {
		launch_id = id,
		host = rec.host,
		project = board.project,
		project_id = rec.project_id,
		iids = board.iids,
		is_live = is_live,
	}
	local last_raw: string? = nil
	local busy = false
	local seen: { [number]: boolean } = {}

	local function drain(snapshot: any)
		busy = true
		local iids: { number } = snapshot.iids
		local index = 0
		local function report_outcome(iid: number, reason: string, group_skip: string?)
			local detail = if reason == "ok" then "" else BOARD_FEEDBACK[reason] or " board transition was skipped."
			if group_skip == "group-board-unverified" and reason ~= group_skip then
				detail = if detail == "" then " moved on the project board; group board scope could not be verified."
					else detail .. " Group board scope could not be verified."
			end
			if detail ~= "" and origin.cx ~= nil and is_live() then
				pcall(function()
					origin.cx:toast("info", "Swarm board transition", "Issue #" .. tostring(iid) .. detail)
				end)
			end
		end
		local function next_iid(outcome: any?)
			if not is_live() then
				return
			end
			if outcome ~= nil then
				report_outcome(iids[index], outcome.reason, outcome.group_skip_reason)
			end
			while index < #iids do
				index += 1
				local iid = iids[index]
				if not seen[iid] then
					seen[iid] = true
					if auth.get_profile(launch.host) == nil then
						report_outcome(iid, "untrusted-host", nil)
					elseif not auth.is_project_allowed(launch.project, launch.project_id) then
						report_outcome(iid, "pin-blocked", nil)
					else
						board_io.apply_board_transition(launch.host, launch.project, iid, iids, launch, next_iid)
						return
					end
				end
			end
			busy = false
			if snapshot.terminal == true then
				stop_board_mailbox(id)
				pcall(tern.fs.remove, path)
			end
		end
		next_iid(nil)
	end

	local function poll()
		watch.timer = nil
		if not is_live() then
			stop_board_mailbox(id)
			return
		end
		-- Keep the expiry timer armed while an async board operation owns
		-- the drain. Its successor reads the newest monotonic snapshot.
		if not busy then
			local ok, raw = pcall(tern.fs.read, path, BOARD_MAILBOX_MAX_BYTES + 1)
			if ok and type(raw) == "string" and #raw <= BOARD_MAILBOX_MAX_BYTES and raw ~= last_raw then
				last_raw = raw
				local snapshot = swarm_board_mailbox.confirm_launch_mailbox(raw, launch)
				if snapshot ~= nil then
					drain(snapshot)
				end
			end
		end
		if board_mailboxes[id] == watch then
			local remaining = expires_at - tern.now()
			if remaining <= 0 then
				stop_board_mailbox(id)
			else
				watch.timer = tern.timer(math.min(BOARD_MAILBOX_POLL_MS, remaining), poll)
			end
		end
	end

	watch.timer = tern.timer(0, poll)
end

-- Prune only our hex launch state files: `^%x+%.json$` older than 7d or
-- unparsable; and matching `<id>.json.tmp` when the json is pruned/absent.
-- Host never creates the swarm directory (extension is the only writer).
local function prune_swarm_state_files()
	local dir = swarm_data_dir()
	local ok_list, names = pcall(tern.fs.list, dir)
	if not ok_list or type(names) ~= "table" then
		return
	end
	local cutoff = os.time() - (7 * 24 * 60 * 60)
	local kept_ids: { [string]: boolean } = {}
	local pruned_ids: { [string]: boolean } = {}
	for _, name in ipairs(names) do
		if type(name) == "string" and string.match(name, "^%x+%.json$") then
			local id = string.match(name, "^(%x+)%.json$") :: string
			local path = dir .. "/" .. name
			local ok_read, raw = pcall(tern.fs.read, path, swarm_state.STATE_MAX_BYTES)
			local remove = false
			if ok_read and type(raw) == "string" then
				local st = swarm_state.parse_draw_state(raw, swarm_state.STATE_MAX_BYTES)
				if st ~= nil and type(st.updatedAt) == "number" then
					if (st.updatedAt / 1000) < cutoff then
						remove = true
					end
				else
					-- unparsable or missing updatedAt
					remove = true
				end
			else
				remove = true
			end
			if remove then
				pcall(tern.fs.remove, path)
				pcall(tern.fs.remove, dir .. "/" .. id .. ".viewer-closed")
				pruned_ids[id] = true
			else
				kept_ids[id] = true
			end
		end
	end
	for _, name in ipairs(names) do
		if type(name) == "string" and string.match(name, "^%x+%.json%.tmp$") then
			local id = string.match(name, "^(%x+)%.json%.tmp$") :: string
			if pruned_ids[id] or not kept_ids[id] then
				pcall(tern.fs.remove, dir .. "/" .. name)
			end
		end
	end
end

-- Take-time version gate. omp of *this launch* must parse and be ≥ 19.8.14
-- (unknown never passes). Tern: refuse only when known below 1.0.4; unreadable continues.
local function check_swarm_versions(
	omp_executable: string?,
	done: (ok: boolean, err: string?, detail: string?) -> ()
)
	local exe = if type(omp_executable) == "string" and omp_executable ~= "" then omp_executable else "omp"
	local reason =
		"Swarm needs omp ≥ 19.8.14 (this launch's omp --version) and Tern ≥ 1.0.4 when the version is known."
	run_process({ exe, "--version" }, { cwd = tern.plugin.data, timeout_ms = 4000 }, function(r)
		local omp_ok = false
		if type(r) == "table" and r.status == 0 and type(r.stdout) == "string" then
			local a, b, c = parse_semver_tuple(r.stdout)
			if a ~= nil and b ~= nil and c ~= nil and semver_ge(a, b, c, SWARM_OMP_MIN) then
				omp_ok = true
			end
		end
		if not omp_ok then
			swarm_runtime_reason = reason
			done(false, "swarm_version", reason)
			return
		end
		run_process({ "tern", "--version" }, { cwd = tern.plugin.data, timeout_ms = 4000 }, function(tr)
			if type(tr) == "table" and tr.status == 0 and type(tr.stdout) == "string" then
				local a, b, c = parse_semver_tuple(tr.stdout)
				if a ~= nil and b ~= nil and c ~= nil and not semver_ge(a, b, c, SWARM_TERN_MIN) then
					swarm_runtime_reason = reason
					done(false, "swarm_version", reason)
					return
				end
			end
			-- Tern unreadable or at/above floor → continue (omp gate lives in extension too).
			swarm_runtime_reason = nil
			done(true, nil, nil)
		end)
	end)
end

-- Attach swarm paths on a successful work take when exec_mode is swarm.
-- Version was already gated before prep. Extension creates the state dir.
local function decorate_swarm_work_reply(
	value: any,
	launch_id: string,
	exec_mode: string?,
	omp_agent: boolean?
): (any, string?)
	if type(value) ~= "table" or value.ok ~= true or value.mode ~= "work" then
		return value, nil
	end
	if exec_mode ~= "swarm" then
		return value, nil
	end
	if omp_agent ~= true then
		return nil, "swarm_requires_omp"
	end
	local ext = swarm_extension_path()
	local ok_ext, exists = pcall(tern.fs.exists, ext)
	if not ok_ext or exists ~= true then
		return nil, "swarm_extension_missing"
	end
	local st_path = swarm_state_path_for(launch_id)
	if st_path == nil then
		return nil, "invalid_launch_id"
	end
	value.swarm_extension_path = ext
	value.swarm_state_path = st_path
	return value, nil
end

local function path_distance(a: string, b: string): number
	local i = 1
	while i <= #a and i <= #b and string.sub(a, i, i) == string.sub(b, i, i) do
		i += 1
	end
	return (#a - i + 1) + (#b - i + 1)
end

local function load_kv_prefs(): { [string]: any }
	local ok, v = pcall(tern.kv.get, "prefs")
	if ok and type(v) == "table" then
		return v
	end
	return {}
end

local function save_kv_prefs(state: any, save_default_host: boolean)
	local prefs = load_kv_prefs()
	if save_default_host and type(state.host) == "string" and state.host ~= "" then
		prefs.default_host = state.host
	end
	prefs.diff_mode = state.diff_mode
	prefs.diff_wrap = state.diff_wrap
	prefs.show_system_notes = state.show_system_notes_default
	prefs.refresh_secs = state.refresh_secs
	pcall(tern.kv.set, "prefs", prefs)
end

local function load_kv_recents(): { any }
	if auth.pin_project() ~= nil then
		return {}
	end
	local ok, v = pcall(tern.kv.get, "recent_contexts")
	if ok and type(v) == "table" then
		local out = {}
		for i = 1, #v do
			if type(v[i]) == "table" and auth.get_profile(v[i].host) ~= nil then
				table.insert(out, v[i])
			end
		end
		return out
	end
	return {}
end

local function record_kv_recent(host: string?, kind: string, path: string?, project_id: number?)
	if auth.pin_project() ~= nil or type(host) ~= "string" or type(path) ~= "string" or path == "" then
		return
	end
	if kind ~= "project" and kind ~= "group" then
		return
	end
	local list = load_kv_recents()
	local out = { { host = host, kind = kind, path = path, project_id = project_id } }
	for _, item in list do
		if not (item.host == host and item.kind == kind and item.path == path) then
			table.insert(out, item)
			if #out >= 15 then
				break
			end
		end
	end
	pcall(tern.kv.set, "recent_contexts", tern.json.array(out))
end

local function apply_focus(cx: any, target: string | false)
	if target == false then
		cx:frame({ { "focus", tern.json.null } })
	else
		cx:frame({ { "focus", target } })
	end
end

-- Forward declarations for mutual recursion across fetches and refresh timer.
local publish_panel: (state: any) -> ()
local fetch_active_list: (state: any, cx: any) -> ()
local fetch_list: (state: any, cx: any) -> ()
local fetch_detail: (state: any, cx: any) -> ()
local fetch_section: (state: any, cx: any, section: string) -> ()
local fetch_repo_pipelines: (state: any, cx: any) -> ()
local fetch_pipe_section: (state: any, cx: any, section: string) -> ()
local fetch_pipeline_detail: (state: any, cx: any) -> ()
local fetch_issues: (state: any, cx: any) -> ()
local fetch_issue_labels: (state: any, cx: any) -> ()
local fetch_mr_labels: (state: any, cx: any) -> ()
local merge_mr_available_labels: (state: any, extra: { string }?) -> ()
local fetch_issue_section: (state: any, cx: any, section: string) -> ()
local fetch_issue_detail: (state: any, cx: any) -> ()
local fetch_job_log: (state: any, cx: any, spec: { project_id: number | string, job_id: number }) -> ()
local open_job_link: (state: any, cx: any, host: string, project_path: string, job_id: number) -> ()
local fetch_user: (state: any, cx: any) -> ()
local fetch_version: (state: any, cx: any) -> ()
local arm_refresh_timer: (state: any, cx: any) -> ()

arm_refresh_timer = function(state: any, cx: any)
	local entry = running[state.pane]
	if entry == nil or entry.state ~= state then
		return
	end
	cancel_timer(entry.refresh_timer)
	entry.refresh_timer = nil
	if state.stopped or type(state.refresh_secs) ~= "number" or state.refresh_secs <= 0 then
		return
	end
	local ms = math.max(15000, math.floor(state.refresh_secs * 1000))
	entry.refresh_timer = tern.timer(ms, function()
		if not is_current(state, nil, nil, nil, nil, nil) then
			return
		end
		if state.overlay == nil and state.focused_field == nil and state.mutating == nil then
			if state.page_mode == "mr_detail" and state.detail ~= nil then
				if state.detail.mr.status ~= "loading" then
					fetch_detail(state, cx)
				end
			elseif state.page_mode == "pipeline_detail" and state.pipeline_detail ~= nil then
				if state.pipeline_detail.pipeline.status ~= "loading" then
					fetch_pipeline_detail(state, cx)
				end
			elseif state.page_mode == "issue_detail" and state.issue_detail ~= nil then
				if state.issue_detail.issue.status ~= "loading" then
					fetch_issue_detail(state, cx)
				end
			elseif state.host ~= nil then
				if state.view_section == "pipelines" then
					if not state.repo_pipelines.loading and state.context.kind == "project" then
						fetch_repo_pipelines(state, cx)
					end
				elseif state.view_section == "issues" then
					if not state.issues.loading then
						fetch_issues(state, cx)
					end
				elseif not state.list_loading then
					fetch_list(state, cx)
				end
			end
		end
		arm_refresh_timer(state, cx)
	end)
end

fetch_version = function(state: any, cx: any)
	local host = state.host
	if host == nil or auth.get_profile(host) == nil then
		return
	end
	local req_id = state_mod.next_req_id(state)
	state.version_req_id = req_id
	gitlab.get_version(host, function(ver, _err)
		if not is_current(state, host, "version_req_id", req_id, nil) then
			return
		end
		if ver ~= nil then
			state.server_version = ver
			cx:render()
		end
	end)
end

fetch_user = function(state: any, cx: any)
	local host = state.host
	if host == nil or auth.get_profile(host) == nil then
		return
	end
	local req_id = state_mod.next_req_id(state)
	state.user_req_id = req_id
	gitlab.get_current_user(host, function(user_data, _err)
		if not is_current(state, host, "user_req_id", req_id, nil) then
			return
		end
		if type(user_data) == "table" and type(user_data.username) == "string" then
			state.user = {
				id = user_data.id,
				username = user_data.username,
				name = tostring(user_data.name or user_data.username),
			}
			state.auth_source = auth.cached_source(host)
			if state.pending_review_requested_fetch then
				state.pending_review_requested_fetch = false
				fetch_list(state, cx)
			else
				cx:render()
			end
		elseif state.pending_review_requested_fetch then
			state.pending_review_requested_fetch = false
			state.list_loading = false
			state.list_error = "Could not load current user for review_requested filter."
			cx:render()
		end
	end)
end

fetch_list = function(state: any, cx: any)
	local host = state.host
	if host == nil then
		state.list_loading = false
		state.list_error = "No configured glab host found. Run: glab auth login --hostname <host>"
		cx:render()
		return
	end
	local profile, perr = auth.get_profile(host)
	if profile == nil then
		state.list_loading = false
		state.list_error = perr
		cx:render()
		return
	end

	-- Never broaden review_requested without reviewer_username: defer until current user resolves.
	if state.scope_filter == "review_requested" and (state.user == nil or state.user.username == nil) then
		state.list_loading = true
		state.list_error = nil
		state.pending_review_requested_fetch = true
		fetch_user(state, cx)
		cx:render()
		return
	end

	local req_id = state_mod.next_req_id(state)
	state.list_req_id = req_id
	state.list_loading = true
	state.list_error = nil
	cx:render()

	local fp = state_mod.mr_filter_params(state)
	local draft_flag: boolean? = nil
	local wip_flag: boolean? = nil
	if fp.draft == "draft" or fp.draft == "ready" then
		local want_draft = fp.draft == "draft"
		if state.server_version ~= nil and state.server_version.major >= 19 then
			draft_flag = want_draft
		else
			wip_flag = want_draft
		end
	end

	gitlab.list_mrs(
		profile.host,
		state.context,
		{
			state = state.state_filter,
			scope = state.scope_filter,
			username = if state.user ~= nil then state.user.username else nil,
			search = state.search_submitted,
			labels = fp.labels,
			not_labels = fp.not_labels,
			author_username = fp.author_username,
			not_author_username = fp.not_author_username,
			assignee_username = fp.assignee_username,
			not_assignee_username = fp.not_assignee_username,
			reviewer_username = fp.reviewer_username,
			not_reviewer_username = fp.not_reviewer_username,
			milestone = fp.milestone,
			not_milestone = fp.not_milestone,
			source_branch = fp.source_branch,
			target_branch = fp.target_branch,
			draft = draft_flag,
			wip = wip_flag,
			order_by = state.sort.col,
			sort = state.sort.dir,
			page = state.page,
			per_page = 25,
		},
		function(res, err)
			if not is_current(state, profile.host, "list_req_id", req_id, nil) then
				return
			end
			state.list_loading = false
			state.auth_source = auth.cached_source(profile.host)
			if err ~= nil or res == nil then
				state.list_error = err or "Failed to load merge requests."
				cx:render()
				return
			end
			state.list_error = nil
			state.mrs = res.items or {}
			merge_mr_available_labels(state)
			state.page = res.page or state.page
			state.next_page = res.next_page
			state.prev_page = res.prev_page
			state.total = res.total
			state.total_pages = res.total_pages

			-- Keep selected_mr_key valid or default to first item.
			local found = false
			if state.selected_mr_key ~= nil then
				for _, mr in state.mrs do
					if state_mod.mr_key(mr) == state.selected_mr_key then
						found = true
						break
					end
				end
			end
			if not found then
				state.selected_mr_key = if #state.mrs > 0 then state_mod.mr_key(state.mrs[1]) else nil
			end

			if state.context.kind == "project" and #state.mrs > 0 then
				-- Resolve a pin-by-id context: the first item carries
				-- both the numeric id and the canonical path.
				if state.context.project_id == nil and state.mrs[1].project_id ~= nil then
					state.context.project_id = state.mrs[1].project_id
				end
				if state.context.path == nil then
					local resolved = url.extract_project_path(state.mrs[1])
					if resolved ~= nil then
						state.context.path = resolved
					end
				end
				if state.context.path ~= nil then
					record_kv_recent(profile.host, "project", state.context.path, state.context.project_id)
				end
			elseif state.context.kind == "group" then
				record_kv_recent(profile.host, "group", state.context.path, nil)
			end
			cx:render()
		end
	)
end

fetch_section = function(state: any, cx: any, section: string)
	local d = state.detail
	if d == nil then
		return
	end
	local host = d.host
	local profile, perr = auth.get_profile(host)
	if profile == nil then
		if d[section] ~= nil then
			d[section].status = "error"
			d[section].error = perr
		end
		cx:render()
		return
	end

	local project_ref: string | number = d.project_id or d.project_path
	local iid = d.iid
	local req_id = state_mod.next_req_id(state)
	state.section_req_ids[section] = req_id

	local function begin_load(sec: any)
		if sec.data == nil then
			sec.status = "loading"
		end
		sec.refreshing = true
		sec.error = nil
	end

	if section == "mr" then
		begin_load(d.mr)
		local entry = running[state.pane]
		cancel_timer(entry.mr_timer)
		entry.mr_timer = nil
		local polls = 0
		local function on_mr(data: any, err: string?)
			if not is_current(state, profile.host, nil, req_id, "mr") then
				return
			end
			d.mr.refreshing = false
			local was_rebasing = d.mr.data ~= nil and d.mr.data.rebase_in_progress == true
			state.auth_source = auth.cached_source(profile.host)
			if err ~= nil or type(data) ~= "table" then
				if d.mr.data == nil then
					d.mr.status = "error"
					d.mr.error = err or "Failed to load merge request."
				elseif was_rebasing then
					cx:toast("error", "Could not check rebase. Refresh to retry.", err)
				end
				cx:render()
				return
			end
			d.mr.status = "ok"
			d.mr.data = data
			d.mr.error = nil
			if data.project_id ~= nil then
				d.project_id = data.project_id
			end
			local p = url.extract_project_path(data)
			if p ~= nil then
				d.project_path = p
			end
			if polls == 0 then
				record_kv_recent(profile.host, "project", d.project_path, d.project_id)
			end

			-- A successful PUT only queues the rebase. Poll the MR, not the entire detail view.
			if was_rebasing and data.rebase_in_progress == false then
				polls = 0 -- GitLab may still need to recompute mergeability.
				if type(data.merge_error) == "string" and data.merge_error ~= "" then
					cx:toast("error", "Rebase failed", data.merge_error)
				else
					cx:toast("success", "Rebased !" .. tostring(iid))
					for _, name in { "approvals", "discussions", "diff_version", "commits", "pipelines" } do
						if d[name].status ~= "idle" then
							fetch_section(state, cx, name)
						end
					end
				end
			end
			local elig = state_mod.merge_eligibility(data)
			if data.rebase_in_progress == true or elig.checking then
				local max_polls = if data.rebase_in_progress == true then 15 else 3
				if polls < max_polls then
					entry.mr_timer = tern.timer(2000, function()
						if not is_current(state, profile.host, nil, req_id, "mr") then
							return
						end
						polls += 1
						gitlab.get_mr(profile.host, project_ref, iid, on_mr)
					end)
				elseif data.rebase_in_progress == true then
					cx:toast("info", "Rebase still in progress", "Refresh to check again.")
				end
			elseif elig.can_rebase then
				d.can_skip_pipeline = false
				gitlab.can_skip_pipeline(profile.host, project_ref, function(allowed)
					if is_current(state, profile.host, nil, req_id, "mr") then
						d.can_skip_pipeline = allowed
						cx:render()
					end
				end)
			end
			cx:render()
		end
		gitlab.get_mr(profile.host, project_ref, iid, on_mr)
	elseif section == "approvals" then
		begin_load(d.approvals)
		gitlab.get_approvals(profile.host, project_ref, iid, function(data, err)
			if not is_current(state, profile.host, nil, req_id, "approvals") then
				return
			end
			d.approvals.refreshing = false
			if err ~= nil then
				if d.approvals.data == nil then
					d.approvals.status = "error"
					d.approvals.error = err
				end
			else
				d.approvals.status = "ok"
				d.approvals.data = data
			end
			cx:render()
		end)
	elseif section == "discussions" then
		begin_load(d.discussions)
		gitlab.get_discussions(profile.host, project_ref, iid, function(data, err)
			if not is_current(state, profile.host, nil, req_id, "discussions") then
				return
			end
			d.discussions.refreshing = false
			if err ~= nil then
				if d.discussions.data == nil then
					d.discussions.status = "error"
					d.discussions.error = err
				end
			else
				d.discussions.status = "ok"
				d.discussions.data = data
			end
			cx:render()
		end)
	elseif section == "diff_version" then
		begin_load(d.diff_version)
		gitlab.get_latest_diff_version(profile.host, project_ref, iid, function(data, err)
			if not is_current(state, profile.host, nil, req_id, "diff_version") then
				return
			end
			d.diff_version.refreshing = false
			if err ~= nil or data == nil then
				if d.diff_version.data == nil then
					d.diff_version.status = "error"
					d.diff_version.error = err or "Failed to load diff."
				end
			else
				d.diff_version.status = "ok"
				d.diff_version.data = data
				if type(d.pending_jump_path) == "string" then
					for _, f in data.files or {} do
						if f.new_path == d.pending_jump_path or f.old_path == d.pending_jump_path then
							d.selected_file_key = state_mod.file_key(f)
							break
						end
					end
					d.pending_jump_path = nil
				end
			end
			cx:render()
		end)
	elseif section == "commits" then
		begin_load(d.commits)
		gitlab.get_commits(profile.host, project_ref, iid, function(data, err)
			if not is_current(state, profile.host, nil, req_id, "commits") then
				return
			end
			d.commits.refreshing = false
			if err ~= nil then
				if d.commits.data == nil then
					d.commits.status = "error"
					d.commits.error = err
				end
			else
				d.commits.status = "ok"
				d.commits.data = data
			end
			cx:render()
		end)
	elseif section == "pipelines" then
		begin_load(d.pipelines)
		gitlab.get_pipelines(profile.host, project_ref, iid, function(data, err)
			if not is_current(state, profile.host, nil, req_id, "pipelines") then
				return
			end
			d.pipelines.refreshing = false
			if err ~= nil or data == nil then
				if d.pipelines.data == nil then
					d.pipelines.status = "error"
					d.pipelines.error = err or "Failed to load pipelines."
				end
				cx:render()
				return
			end
			d.pipelines.status = "ok"
			d.pipelines.data = data
			local items = data.items or {}
			if #items > 0 then
				local chosen = nil
				if d.selected_pipeline_id ~= nil then
					for _, p in items do
						if p.id == d.selected_pipeline_id then
							chosen = p
							break
						end
					end
				end
				if chosen == nil then
					chosen = items[1]
				end
				d.selected_pipeline_id = chosen.id
				d.selected_pipeline_project_id = chosen.project_id or d.project_id or d.project_path
				d.pipeline_select.value = tostring(chosen.id)
				fetch_section(state, cx, "jobs")
			else
				d.selected_pipeline_id = nil
				d.selected_pipeline_project_id = nil
				d.jobs.status = "ok"
				d.jobs.data = { items = {}, has_more = false }
			end
			cx:render()
		end)
	elseif section == "jobs" then
		if d.selected_pipeline_id == nil or d.selected_pipeline_project_id == nil then
			d.jobs.status = "ok"
			d.jobs.data = { items = {}, has_more = false }
			cx:render()
			return
		end
		d.jobs.status = "loading"
		d.jobs.error = nil
		gitlab.get_pipeline_jobs(
			profile.host,
			d.selected_pipeline_project_id,
			d.selected_pipeline_id,
			function(data, err)
				if not is_current(state, profile.host, nil, req_id, "jobs") then
					return
				end
				if err ~= nil then
					d.jobs.status = "error"
					d.jobs.error = err
				else
					d.jobs.status = "ok"
					d.jobs.data = data
				end
				cx:render()
			end
		)
	end
end

fetch_detail = function(state: any, cx: any)
	local d = state.detail
	if d == nil then
		return
	end
	local profile, perr = auth.get_profile(d.host)
	if profile == nil then
		d.mr.status = "error"
		d.mr.error = perr
		cx:render()
		return
	end
	state.detail_req_id = state_mod.next_req_id(state)
	fetch_section(state, cx, "mr")
	fetch_section(state, cx, "approvals")
	fetch_section(state, cx, "discussions")
	if d.tab == "changes" then
		fetch_section(state, cx, "diff_version")
	elseif d.tab == "commits" then
		fetch_section(state, cx, "commits")
	elseif d.tab == "pipelines" then
		fetch_section(state, cx, "pipelines")
	end
	cx:render()
end

fetch_repo_pipelines = function(state: any, cx: any)
	local rp = state.repo_pipelines
	if state.context.kind ~= "project" then
		rp.loading = false
		rp.error = nil
		cx:render()
		return
	end
	local host = state.host
	if host == nil then
		rp.loading = false
		rp.error = "No configured glab host found. Run: glab auth login --hostname <host>"
		cx:render()
		return
	end
	local profile, perr = auth.get_profile(host)
	if profile == nil then
		rp.loading = false
		rp.error = perr
		cx:render()
		return
	end
	local project_ref: (number | string)? = state.context.project_id or state.context.path
	if project_ref == nil or project_ref == "" then
		rp.loading = false
		rp.error = "Project path is required."
		cx:render()
		return
	end

	local req_id = state_mod.next_req_id(state)
	state.pipe_list_req_id = req_id
	rp.loading = true
	rp.error = nil
	cx:render()

	gitlab.list_project_pipelines(
		profile.host,
		project_ref,
		{
			status = rp.status_filter,
			ref = rp.ref_submitted,
			source = rp.source_select.value,
			page = rp.page,
			per_page = 25,
		},
		function(res, err)
			if not is_current(state, profile.host, "pipe_list_req_id", req_id, nil, nil) then
				return
			end
			rp.loading = false
			state.auth_source = auth.cached_source(profile.host)
			if err ~= nil or res == nil then
				rp.error = err or "Failed to load pipelines."
				cx:render()
				return
			end
			rp.error = nil
			rp.items = res.items or {}
			rp.page = res.page or rp.page
			rp.next_page = res.next_page
			rp.prev_page = res.prev_page
			rp.total = res.total
			rp.total_pages = res.total_pages

			local found = false
			if rp.selected_id ~= nil then
				for _, p in rp.items do
					if p.id == rp.selected_id then
						found = true
						break
					end
				end
			end
			if not found then
				rp.selected_id = if #rp.items > 0 then rp.items[1].id else nil
			end
			if state.context.kind == "project" and #rp.items > 0 and state.context.project_id == nil and rp.items[1].project_id ~= nil then
				state.context.project_id = rp.items[1].project_id
				record_kv_recent(profile.host, "project", state.context.path, state.context.project_id)
			end
			cx:render()
		end
	)
end

fetch_pipe_section = function(state: any, cx: any, section: string)
	local pd = state.pipeline_detail
	if pd == nil then
		return
	end
	local profile, perr = auth.get_profile(pd.host)
	if profile == nil then
		if pd[section] ~= nil then
			pd[section].status = "error"
			pd[section].error = perr
		end
		cx:render()
		return
	end
	local project_ref: string | number = pd.project_id or pd.project_path
	local req_id = state_mod.next_req_id(state)
	state.pipe_section_req_ids[section] = req_id

	local function begin_load(sec: any)
		if sec.data == nil then
			sec.status = "loading"
		end
		sec.refreshing = true
		sec.error = nil
	end

	if section == "pipeline" then
		begin_load(pd.pipeline)
		gitlab.get_pipeline(profile.host, project_ref, pd.pipeline_id, function(data, err)
			if not is_current(state, profile.host, nil, req_id, "pipeline", "pipeline") then
				return
			end
			pd.pipeline.refreshing = false
			state.auth_source = auth.cached_source(profile.host)
			if err ~= nil or type(data) ~= "table" then
				if pd.pipeline.data == nil then
					pd.pipeline.status = "error"
					pd.pipeline.error = err or "Failed to load pipeline."
				end
				cx:render()
				return
			end
			pd.pipeline.status = "ok"
			pd.pipeline.data = data
			pd.pipeline.error = nil
			if data.project_id ~= nil then
				pd.project_id = data.project_id
			end
			local p = url.extract_project_path(data)
			if p ~= nil then
				pd.project_path = p
			end
			record_kv_recent(profile.host, "project", pd.project_path, pd.project_id)
			cx:render()
		end)
	elseif section == "jobs" then
		begin_load(pd.jobs)
		gitlab.get_pipeline_jobs(profile.host, project_ref, pd.pipeline_id, function(data, err)
			if not is_current(state, profile.host, nil, req_id, "jobs", "pipeline") then
				return
			end
			pd.jobs.refreshing = false
			if err ~= nil or data == nil then
				if pd.jobs.data == nil then
					pd.jobs.status = "error"
					pd.jobs.error = err or "Failed to load jobs."
				end
			else
				pd.jobs.status = "ok"
				pd.jobs.data = data
				local ordered = state_mod.ordered_jobs(data.items)
				if pd.pending_job_id ~= nil then
					pd.selected_job_id = pd.pending_job_id
					pd.pending_job_id = nil
				end
				local found = false
				if pd.selected_job_id ~= nil then
					for _, j in ordered do
						if j.id == pd.selected_job_id then
							found = true
							break
						end
					end
				end
				if not found then
					pd.selected_job_id = if #ordered > 0 then ordered[1].id else nil
				end
			end
			cx:render()
		end)
	end
end

fetch_pipeline_detail = function(state: any, cx: any)
	local pd = state.pipeline_detail
	if pd == nil then
		return
	end
	local profile, perr = auth.get_profile(pd.host)
	if profile == nil then
		pd.pipeline.status = "error"
		pd.pipeline.error = perr
		cx:render()
		return
	end
	state.pipe_detail_req_id = state_mod.next_req_id(state)
	fetch_pipe_section(state, cx, "pipeline")
	fetch_pipe_section(state, cx, "jobs")
	cx:render()
end

open_job_link = function(state: any, cx: any, host: string, project_path: string, job_id: number)
	local profile, perr = auth.get_profile(host)
	if profile == nil then
		state.view_section = "pipelines"
		state.page_mode = "pipeline_detail"
		state.pipeline_detail = state_mod.new_pipeline_detail(host, project_path, job_id, nil)
		state.pipeline_detail.pipeline.status = "error"
		state.pipeline_detail.pipeline.error = perr
		cx:render()
		return
	end
	if not auth.is_project_allowed(project_path, nil) then
		state.view_section = "pipelines"
		state.repo_pipelines.error = "Blocked by TERN_GLAB_PIN_PROJECT."
		cx:render()
		return
	end
	-- A pin by project_id alone cannot be checked from the path; the
	-- job fetch below resolves the project_id and the pipeline
	-- detail gate re-checks it before any agent launch.
	state.view_section = "pipelines"
	state.repo_pipelines.loading = true
	state.repo_pipelines.error = nil
	local req_id = state_mod.next_req_id(state)
	state.pipe_detail_req_id = req_id
	cx:render()

	gitlab.get_job(profile.host, project_path, job_id, function(job, err)
		if not is_current(state, profile.host, "pipe_detail_req_id", req_id, nil, nil) then
			return
		end
		state.repo_pipelines.loading = false
		if err ~= nil or type(job) ~= "table" then
			state.repo_pipelines.error = err or ("Failed to load job #" .. tostring(job_id) .. ".")
			cx:render()
			return
		end
		local job_proj_id = (type(job.pipeline) == "table" and job.pipeline.project_id) or nil
		local proj_ref: number | string = job_proj_id or project_path
		if type(job.pipeline) == "table" and type(job.pipeline.id) == "number" then
			state.page_mode = "pipeline_detail"
			state.pipeline_detail = state_mod.new_pipeline_detail(profile.host, project_path, job.pipeline.id, job_proj_id)
			state.pipeline_detail.selected_job_id = job.id
			state.pipeline_detail.pending_job_id = job.id
			fetch_pipeline_detail(state, cx)
		end
		local intent = state_mod.open_job_log_overlay(state, job, proj_ref)
		if intent.fetch_job_log ~= nil then
			fetch_job_log(state, cx, intent.fetch_job_log)
		end
		cx:render()
	end)
end

local function merge_issue_available_labels(iss: any, extra: { string }?)
	local seen: { [string]: boolean } = {}
	local merged: { string } = {}
	local function add(name: any)
		if type(name) == "string" and name ~= "" and not seen[name] then
			seen[name] = true
			table.insert(merged, name)
		end
	end
	if type(extra) == "table" then
		for i = 1, #extra do
			add(extra[i])
		end
	end
	if type(iss.available_labels) == "table" then
		for i = 1, #iss.available_labels do
			add(iss.available_labels[i])
		end
	end
	if type(iss.items) == "table" then
		for i = 1, #iss.items do
			local item = iss.items[i]
			if type(item) == "table" and type(item.labels) == "table" then
				for j = 1, #item.labels do
					add(item.labels[j])
				end
			end
		end
	end
	table.sort(merged)
	iss.available_labels = merged
end

merge_mr_available_labels = function(state: any, extra: { string }?)
	local seen: { [string]: boolean } = {}
	local merged: { string } = {}
	local function add(name: any)
		if type(name) == "string" and name ~= "" and not seen[name] then
			seen[name] = true
			table.insert(merged, name)
		end
	end
	if type(extra) == "table" then
		for i = 1, #extra do
			add(extra[i])
		end
	end
	if type(state.available_labels) == "table" then
		for i = 1, #state.available_labels do
			add(state.available_labels[i])
		end
	end
	if type(state.mrs) == "table" then
		for i = 1, #state.mrs do
			local item = state.mrs[i]
			if type(item) == "table" and type(item.labels) == "table" then
				for j = 1, #item.labels do
					add(item.labels[j])
				end
			end
		end
	end
	if type(state.labels_filter) == "table" then
		for i = 1, #state.labels_filter do
			add(state.labels_filter[i])
		end
	end
	if type(state.labels_excluded) == "table" then
		for i = 1, #state.labels_excluded do
			add(state.labels_excluded[i])
		end
	end
	table.sort(merged)
	state.available_labels = merged
end

fetch_issues = function(state: any, cx: any)
	local iss = state.issues
	local host = state.host
	if host == nil then
		iss.loading = false
		iss.error = "No configured glab host found. Run: glab auth login --hostname <host>"
		cx:render()
		return
	end
	local profile, perr = auth.get_profile(host)
	if profile == nil then
		iss.loading = false
		iss.error = perr
		cx:render()
		return
	end

	local req_id = state_mod.next_req_id(state)
	state.issue_list_req_id = req_id
	iss.loading = true
	iss.error = nil
	cx:render()

	local server_sort = state_mod.issue_server_sort(iss)

	gitlab.list_issues(
		profile.host,
		state.context,
		{
			state = iss.state_filter,
			scope = iss.scope_filter,
			search = iss.search_submitted,
			labels = state_mod.issue_labels_param(iss),
			not_labels = state_mod.issue_labels_excluded_param(iss),
			order_by = server_sort.col,
			sort = server_sort.dir,
			page = iss.page,
			per_page = 25,
		},
		function(res, err)
			if not is_current(state, profile.host, "issue_list_req_id", req_id, nil, nil) then
				return
			end
			iss.loading = false
			state.auth_source = auth.cached_source(profile.host)
			if err ~= nil or res == nil then
				iss.error = err or "Failed to load issues."
				cx:render()
				return
			end
			iss.error = nil
			iss.items = state_mod.sort_issue_items(res.items or {}, iss.sort)
			merge_issue_available_labels(iss)
			iss.page = res.page or iss.page
			iss.next_page = res.next_page
			iss.prev_page = res.prev_page
			iss.total = res.total
			iss.total_pages = res.total_pages

			local found = false
			if iss.selected_key ~= nil then
				for _, it in iss.items do
					if state_mod.issue_key(it) == iss.selected_key then
						found = true
						break
					end
				end
			end
			if not found then
				iss.selected_key = if #iss.items > 0 then state_mod.issue_key(iss.items[1]) else nil
			end
			if state.context.kind == "project" and #iss.items > 0 and state.context.project_id == nil and iss.items[1].project_id ~= nil then
				state.context.project_id = iss.items[1].project_id
				record_kv_recent(profile.host, "project", state.context.path, state.context.project_id)
			elseif state.context.kind == "group" then
				record_kv_recent(profile.host, "group", state.context.path, nil)
			end
			cx:render()
		end
	)
end

fetch_issue_labels = function(state: any, cx: any)
	local host = state.host
	if type(host) ~= "string" or host == "" then
		return
	end
	if state.context.kind == "global" then
		return
	end
	local profile = auth.get_profile(host)
	if profile == nil then
		return
	end
	local ctx = { kind = state.context.kind, path = state.context.path, project_id = state.context.project_id }
	gitlab.list_labels(profile.host, ctx, function(names, err)
		if err ~= nil or type(names) ~= "table" then
			return
		end
		if not is_current(state, profile.host, nil, nil, nil, nil) then
			return
		end
		if state.context.kind ~= ctx.kind or state.context.path ~= ctx.path then
			return
		end
		if ctx.project_id ~= nil and state.context.project_id ~= nil and state.context.project_id ~= ctx.project_id then
			return
		end
		merge_issue_available_labels(state.issues, names)
		cx:render()
	end)
end

fetch_mr_labels = function(state: any, cx: any)
	local host = state.host
	if type(host) ~= "string" or host == "" then
		return
	end
	if state.context.kind == "global" then
		return
	end
	local profile = auth.get_profile(host)
	if profile == nil then
		return
	end
	local ctx = { kind = state.context.kind, path = state.context.path, project_id = state.context.project_id }
	gitlab.list_labels(profile.host, ctx, function(names, err)
		if err ~= nil or type(names) ~= "table" then
			return
		end
		if not is_current(state, profile.host, nil, nil, nil, nil) then
			return
		end
		if state.context.kind ~= ctx.kind or state.context.path ~= ctx.path then
			return
		end
		if ctx.project_id ~= nil and state.context.project_id ~= nil and state.context.project_id ~= ctx.project_id then
			return
		end
		merge_mr_available_labels(state, names)
		cx:render()
	end)
end

fetch_issue_section = function(state: any, cx: any, section: string)
	local idet = state.issue_detail
	if idet == nil then
		return
	end
	local profile, perr = auth.get_profile(idet.host)
	if profile == nil then
		if idet[section] ~= nil then
			idet[section].status = "error"
			idet[section].error = perr
		end
		cx:render()
		return
	end
	local project_ref: string | number = idet.project_id or idet.project_path
	local req_id = state_mod.next_req_id(state)
	state.issue_section_req_ids[section] = req_id

	local function begin_load(sec: any)
		if sec.data == nil then
			sec.status = "loading"
		end
		sec.refreshing = true
		sec.error = nil
	end

	if section == "issue" then
		begin_load(idet.issue)
		gitlab.get_issue(profile.host, project_ref, idet.iid, function(data, err)
			if not is_current(state, profile.host, nil, req_id, "issue", "issue") then
				return
			end
			idet.issue.refreshing = false
			state.auth_source = auth.cached_source(profile.host)
			if err ~= nil or type(data) ~= "table" then
				if idet.issue.data == nil then
					idet.issue.status = "error"
					idet.issue.error = err or "Failed to load issue."
				end
				cx:render()
				return
			end
			idet.issue.status = "ok"
			idet.issue.data = data
			idet.issue.error = nil
			if data.project_id ~= nil then
				idet.project_id = data.project_id
			end
			local p = url.extract_project_path(data)
			if p ~= nil then
				idet.project_path = p
			end
			record_kv_recent(profile.host, "project", idet.project_path, idet.project_id)
			cx:render()
		end)
	elseif section == "discussions" then
		begin_load(idet.discussions)
		gitlab.get_issue_discussions(profile.host, project_ref, idet.iid, function(data, err)
			if not is_current(state, profile.host, nil, req_id, "discussions", "issue") then
				return
			end
			idet.discussions.refreshing = false
			if err ~= nil then
				if idet.discussions.data == nil then
					idet.discussions.status = "error"
					idet.discussions.error = err
				end
			else
				idet.discussions.status = "ok"
				idet.discussions.data = data
			end
			cx:render()
		end)
	end
end

fetch_issue_detail = function(state: any, cx: any)
	local idet = state.issue_detail
	if idet == nil then
		return
	end
	local profile, perr = auth.get_profile(idet.host)
	if profile == nil then
		idet.issue.status = "error"
		idet.issue.error = perr
		cx:render()
		return
	end
	state.issue_detail_req_id = state_mod.next_req_id(state)
	fetch_issue_section(state, cx, "issue")
	fetch_issue_section(state, cx, "discussions")
	cx:render()
end

fetch_active_list = function(state: any, cx: any)
	if state.view_section == "pipelines" then
		fetch_repo_pipelines(state, cx)
	elseif state.view_section == "issues" then
		fetch_issues(state, cx)
	else
		fetch_list(state, cx)
	end
end

fetch_job_log = function(state: any, cx: any, spec: { project_id: number | string, job_id: number })
	local host = state.host
	if host == nil or auth.get_profile(host) == nil then
		return
	end
	local req_id = state_mod.next_req_id(state)
	state.log_req_id = req_id
	gitlab.get_job_trace(host, spec.project_id, spec.job_id, function(res, err)
		if not is_current(state, host, "log_req_id", req_id, nil) then
			return
		end
		local ov = state.overlay
		if ov == nil or ov.kind ~= "job_log" or ov.job_id ~= spec.job_id then
			return
		end
		ov.loading = false
		if err ~= nil or res == nil then
			ov.error = err or "Failed to stream job log."
		else
			ov.error = nil
			ov.text = res.text or ""
			ov.truncated = res.truncated == true
			ov.total_bytes = res.total_bytes or 0
			ov.not_found = res.not_found == true
		end
		cx:render()
	end)
end

local function schedule_switcher_search(state: any, cx: any, query: string)
	local entry = running[state.pane]
	if entry == nil or entry.state ~= state then
		return
	end
	cancel_timer(entry.search_timer)
	entry.search_timer = nil

	local host = state.host
	if host == nil or auth.get_profile(host) == nil or auth.pin_project() ~= nil then
		return
	end

	entry.search_timer = tern.timer(SEARCH_DEBOUNCE_MS, function()
		if not is_current(state, host, nil, nil, nil) then
			return
		end
		local ov = state.overlay
		if ov == nil or ov.kind ~= "switcher" then
			return
		end
		local req_id = state_mod.next_req_id(state)
		state.switcher_req_id = req_id
		ov.searching = true
		ov.error = nil
		cx:render()

		local done_count = 0
		local function mark_done()
			done_count += 1
			if done_count >= 2 then
				if is_current(state, host, "switcher_req_id", req_id, nil) and state.overlay ~= nil and state.overlay.kind == "switcher" then
					state.overlay.searching = false
					cx:render()
				end
			end
		end

		gitlab.search_projects(host, query, function(projects, err)
			if not is_current(state, host, "switcher_req_id", req_id, nil) then
				return
			end
			if state.overlay ~= nil and state.overlay.kind == "switcher" then
				if err ~= nil then
					state.overlay.error = err
				elseif type(projects) == "table" then
					state.overlay.remote_projects = projects
				end
				cx:render()
			end
			mark_done()
		end)

		gitlab.search_groups(host, query, function(groups, _err)
			if not is_current(state, host, "switcher_req_id", req_id, nil) then
				return
			end
			if state.overlay ~= nil and state.overlay.kind == "switcher" then
				if type(groups) == "table" then
					state.overlay.remote_groups = groups
				end
				cx:render()
			end
			mark_done()
		end)
	end)
end

local function execute_mutation(state: any, cx: any, m: { [string]: any })
	if state.mutating ~= nil or state.host == nil then
		return
	end
	local host = state.host
	if auth.get_profile(host) == nil then
		cx:toast("error", "Host not configured", host)
		return
	end

	local expected_detail_req = state.detail_req_id
	local expected_pipe_detail_req = state.pipe_detail_req_id
	local expected_issue_detail_req = state.issue_detail_req_id
	local target_key = tostring(m.discussion_id or m.job_id or m.pipeline_id or m.iid or "")
	state.mutating = { kind = m.kind, target_key = target_key }
	cx:render()

	local function finish(ok: boolean, toast_msg: string?, err: string?, on_ok: (() -> ())?, on_err: (() -> ())?)
		if not is_current(state, host, nil, nil, nil) then
			return
		end
		state.mutating = nil
		if ok then
			if on_ok ~= nil then
				on_ok()
			end
			if toast_msg ~= nil then
				cx:toast("success", toast_msg)
			end
			arm_refresh_timer(state, cx)
		else
			if on_err ~= nil then
				on_err()
			end
			cx:toast("error", m.kind .. " failed", err or "Request failed")
		end
		cx:render()
	end

	local function same_detail(): boolean
		return state.page_mode == "mr_detail" and state.detail ~= nil and state.detail_req_id == expected_detail_req
	end

	local function apply_mr_update(data: any)
		if not same_detail() then
			return
		end
		local mr = state.detail.mr
		local elig = state_mod.merge_eligibility(data)
		-- PUT responses lack rebase progress; reopening or marking ready can also reveal a new blocker.
		if type(data) ~= "table" or mr.data.rebase_in_progress == true or elig.can_rebase or elig.checking then
			fetch_section(state, cx, "mr")
		else
			mr.status = "ok"
			mr.data = data
		end
	end

	local function same_pipe_detail(): boolean
		return state.page_mode == "pipeline_detail"
			and state.pipeline_detail ~= nil
			and state.pipe_detail_req_id == expected_pipe_detail_req
	end

	local function same_issue_detail(): boolean
		return state.page_mode == "issue_detail"
			and state.issue_detail ~= nil
			and state.issue_detail_req_id == expected_issue_detail_req
	end

	if m.kind == "comment" then
		gitlab.create_discussion(host, m.project_id, m.iid, m.body, nil, function(_data, err)
			finish(err == nil, "Comment posted", err, function()
				if same_detail() then
					state.detail.drafts["comment"] = nil
				end
				if state.overlay ~= nil and state.overlay.kind == "comment" then
					state.overlay = nil
					state.focused_field = nil
					apply_focus(cx, false)
				end
				if same_detail() then
					fetch_section(state, cx, "discussions")
					fetch_section(state, cx, "mr")
				end
			end, nil)
		end)
	elseif m.kind == "reply" then
		gitlab.reply_discussion(host, m.project_id, m.iid, m.discussion_id, m.body, function(_data, err)
			finish(err == nil, "Reply posted", err, function()
				if same_detail() then
					state.detail.drafts["reply:" .. tostring(m.discussion_id)] = nil
				end
				if state.overlay ~= nil and state.overlay.kind == "reply" then
					state.overlay = nil
					state.focused_field = nil
					apply_focus(cx, false)
				end
				if same_detail() then
					fetch_section(state, cx, "discussions")
				end
			end, nil)
		end)
	elseif m.kind == "inline_comment" then
		gitlab.create_discussion(host, m.project_id, m.iid, m.body, m.position, function(_data, err)
			finish(err == nil, "Inline comment posted", err, function()
				if same_detail() and state.overlay ~= nil and state.overlay.draft_key ~= nil then
					state.detail.drafts[state.overlay.draft_key] = nil
				end
				if state.overlay ~= nil and state.overlay.kind == "inline_comment" then
					state.overlay = nil
					state.focused_field = nil
					apply_focus(cx, false)
				end
				if same_detail() then
					fetch_section(state, cx, "discussions")
					fetch_section(state, cx, "mr")
				end
			end, nil)
		end)
	elseif m.kind == "resolve_discussion" then
		gitlab.resolve_discussion(host, m.project_id, m.iid, m.discussion_id, m.resolved == true, function(_data, err)
			local msg = if m.resolved == true then "Thread resolved" else "Thread reopened"
			finish(err == nil, msg, err, function()
				if same_detail() then
					fetch_section(state, cx, "discussions")
					fetch_section(state, cx, "mr")
				end
			end, nil)
		end)
	elseif m.kind == "approve" then
		gitlab.approve_mr(host, m.project_id, m.iid, m.sha, function(_data, err)
			finish(err == nil, "Approved !" .. tostring(m.iid), err, function()
				if same_detail() then
					fetch_section(state, cx, "approvals")
					fetch_section(state, cx, "mr")
				end
			end, nil)
		end)
	elseif m.kind == "unapprove" then
		gitlab.unapprove_mr(host, m.project_id, m.iid, function(_data, err)
			finish(err == nil, "Approval removed", err, function()
				if same_detail() then
					fetch_section(state, cx, "approvals")
					fetch_section(state, cx, "mr")
				end
			end, nil)
		end)
	elseif m.kind == "toggle_draft" then
		gitlab.update_mr(host, m.project_id, m.iid, { title = m.title }, function(data, err)
			local msg = if m.was_draft then "Marked Ready" else "Marked Draft"
			finish(err == nil, msg, err, function()
				apply_mr_update(data)
			end, nil)
		end)
	elseif m.kind == "close_mr" or m.kind == "reopen_mr" then
		local ev_name = if m.kind == "close_mr" then "close" else "reopen"
		gitlab.update_mr(host, m.project_id, m.iid, { state_event = ev_name }, function(data, err)
			local msg = if m.kind == "close_mr" then ("Closed !" .. tostring(m.iid)) else ("Reopened !" .. tostring(m.iid))
			finish(err == nil, msg, err, function()
				if state.overlay ~= nil and state.overlay.kind == "confirm" then
					state.overlay = nil
				end
				apply_mr_update(data)
			end, nil)
		end)
	elseif m.kind == "rebase" then
		local d = state.detail
		gitlab.rebase_mr(host, m.project_id, m.iid, m.skip_ci, function(err)
			finish(err == nil, nil, err, function()
				if state.detail == d then
					d.mr.data.rebase_in_progress = true
					fetch_section(state, cx, "mr")
				end
			end, nil)
		end)
	elseif m.kind == "merge" then
		local payload: { [string]: any } = {
			sha = m.sha,
			squash = m.squash == true,
			should_remove_source_branch = m.should_remove_source_branch == true,
		}
		if m.auto_merge == true and state.server_version ~= nil then
			if state.server_version.supports_auto_merge then
				payload.auto_merge = true
			else
				payload.merge_when_pipeline_succeeds = true
			end
		end
		gitlab.merge_mr(host, m.project_id, m.iid, payload :: any, function(data, err, status)
			local msg = if m.auto_merge == true then ("Auto-merge set on !" .. tostring(m.iid)) else ("Merged !" .. tostring(m.iid))
			finish(err == nil, msg, err, function()
				if state.overlay ~= nil and state.overlay.kind == "merge" then
					state.overlay = nil
				end
				apply_mr_update(data)
			end, function()
				if status == 409 and state.overlay ~= nil and state.overlay.kind == "merge" then
					state.overlay.conflict_error = err or "MR head commit changed on server."
				end
			end)
		end)
	elseif m.kind == "retry_pipeline" then
		gitlab.retry_pipeline(host, m.project_id, m.pipeline_id, function(_data, err)
			finish(err == nil, "Retried pipeline #" .. tostring(m.pipeline_id), err, function()
				if same_detail() then
					fetch_section(state, cx, "pipelines")
				end
				if same_pipe_detail() then
					fetch_pipeline_detail(state, cx)
				elseif state.page_mode == "list" and state.view_section == "pipelines" then
					fetch_repo_pipelines(state, cx)
				end
			end, nil)
		end)
	elseif m.kind == "cancel_pipeline" then
		gitlab.cancel_pipeline(host, m.project_id, m.pipeline_id, function(data, err)
			finish(err == nil, "Canceled pipeline #" .. tostring(m.pipeline_id), err, function()
				if state.overlay ~= nil and state.overlay.kind == "confirm" then
					state.overlay = nil
				end
				if same_pipe_detail() then
					if type(data) == "table" then
						state.pipeline_detail.pipeline.status = "ok"
						state.pipeline_detail.pipeline.data = data
					else
						fetch_pipe_section(state, cx, "pipeline")
					end
					fetch_pipe_section(state, cx, "jobs")
				elseif state.page_mode == "list" and state.view_section == "pipelines" then
					fetch_repo_pipelines(state, cx)
				end
			end, nil)
		end)
	elseif m.kind == "create_pipeline" then
		gitlab.create_pipeline(host, m.project_ref, m.ref, m.variables, function(data, err)
			local msg = if type(data) == "table" and data.id ~= nil
				then ("Started pipeline #" .. tostring(data.id))
				else "Started pipeline"
			finish(err == nil, msg, err, function()
				if state.overlay ~= nil and state.overlay.kind == "run_pipeline" then
					state.overlay = nil
					state.focused_field = nil
					apply_focus(cx, false)
				end
				if type(data) == "table" and type(data.id) == "number" then
					local ppath = url.extract_project_path(data) or m.project_path or state.context.path or ""
					state.view_section = "pipelines"
					state.page_mode = "pipeline_detail"
					state.pipeline_detail =
						state_mod.new_pipeline_detail(host, ppath, data.id, data.project_id or state.context.project_id)
					state.pipeline_detail.pipeline.status = "ok"
					state.pipeline_detail.pipeline.data = data
					fetch_pipeline_detail(state, cx)
				else
					fetch_repo_pipelines(state, cx)
				end
			end, nil)
		end)
	elseif m.kind == "play_job" then
		gitlab.play_job(host, m.project_id, m.job_id, function(data, err)
			finish(err == nil, "Triggered job #" .. tostring(m.job_id), err, function()
				if same_detail() then
					fetch_section(state, cx, "jobs")
					fetch_section(state, cx, "pipelines")
				end
				if same_pipe_detail() then
					fetch_pipe_section(state, cx, "jobs")
					fetch_pipe_section(state, cx, "pipeline")
				end
				if state.overlay ~= nil and state.overlay.kind == "job_log" and state.overlay.job_id == m.job_id then
					state.overlay.job_status = if type(data) == "table" and type(data.status) == "string"
						then data.status
						else "pending"
					state.overlay.loading = true
					fetch_job_log(state, cx, { project_id = state.overlay.project_id, job_id = state.overlay.job_id })
				end
			end, nil)
		end)
	elseif m.kind == "retry_job" then
		gitlab.retry_job(host, m.project_id, m.job_id, function(data, err)
			finish(err == nil, "Retried job #" .. tostring(m.job_id), err, function()
				if same_detail() then
					fetch_section(state, cx, "jobs")
				end
				if same_pipe_detail() then
					fetch_pipe_section(state, cx, "jobs")
					fetch_pipe_section(state, cx, "pipeline")
				end
				if state.overlay ~= nil and state.overlay.kind == "job_log" and state.overlay.job_id == m.job_id then
					if type(data) == "table" and data.id ~= nil then
						state.overlay.job_id = data.id
						state.overlay.job_status = tostring(data.status or "pending")
					end
					state.overlay.loading = true
					fetch_job_log(state, cx, { project_id = state.overlay.project_id, job_id = state.overlay.job_id })
				end
			end, nil)
		end)
	elseif m.kind == "cancel_job" then
		gitlab.cancel_job(host, m.project_id, m.job_id, function(_data, err)
			finish(err == nil, "Canceled job #" .. tostring(m.job_id), err, function()
				if same_detail() then
					fetch_section(state, cx, "jobs")
				end
				if same_pipe_detail() then
					fetch_pipe_section(state, cx, "jobs")
					fetch_pipe_section(state, cx, "pipeline")
				end
				if state.overlay ~= nil and state.overlay.kind == "job_log" and state.overlay.job_id == m.job_id then
					state.overlay.job_status = "canceled"
				end
			end, nil)
		end)
	elseif m.kind == "create_issue" then
		gitlab.create_issue(host, m.project_ref, m.fields, function(data, err)
			local msg = if type(data) == "table" and data.iid ~= nil
				then ("Created issue #" .. tostring(data.iid))
				else "Created issue"
			finish(err == nil, msg, err, function()
				if state.overlay ~= nil and state.overlay.kind == "create_issue" then
					state.overlay = nil
					state.focused_field = nil
					apply_focus(cx, false)
				end
				if type(data) == "table" and type(data.iid) == "number" then
					local ppath = url.extract_project_path(data) or m.project_path or state.context.path or ""
					state.view_section = "issues"
					state.page_mode = "issue_detail"
					state.issue_detail =
						state_mod.new_issue_detail(host, ppath, data.iid, data.project_id or state.context.project_id)
					state.issue_detail.show_system_notes = state.show_system_notes_default
					state.issue_detail.issue.status = "ok"
					state.issue_detail.issue.data = data
					fetch_issue_detail(state, cx)
				else
					fetch_issues(state, cx)
				end
			end, nil)
		end)
	elseif m.kind == "issue_comment" then
		gitlab.create_issue_discussion(host, m.project_id, m.iid, m.body, function(_data, err)
			finish(err == nil, "Comment posted", err, function()
				if same_issue_detail() then
					state.issue_detail.drafts["comment"] = nil
				end
				if state.overlay ~= nil and state.overlay.kind == "comment" then
					state.overlay = nil
					state.focused_field = nil
					apply_focus(cx, false)
				end
				if same_issue_detail() then
					fetch_issue_section(state, cx, "discussions")
					fetch_issue_section(state, cx, "issue")
				end
			end, nil)
		end)
	elseif m.kind == "issue_reply" then
		gitlab.reply_issue_discussion(host, m.project_id, m.iid, m.discussion_id, m.body, function(_data, err)
			finish(err == nil, "Reply posted", err, function()
				if same_issue_detail() then
					state.issue_detail.drafts["reply:" .. tostring(m.discussion_id)] = nil
				end
				if state.overlay ~= nil and state.overlay.kind == "reply" then
					state.overlay = nil
					state.focused_field = nil
					apply_focus(cx, false)
				end
				if same_issue_detail() then
					fetch_issue_section(state, cx, "discussions")
				end
			end, nil)
		end)
	elseif m.kind == "close_issue" or m.kind == "reopen_issue" then
		local ev_name = if m.kind == "close_issue" then "close" else "reopen"
		gitlab.update_issue(host, m.project_id, m.iid, { state_event = ev_name }, function(data, err)
			local msg = if m.kind == "close_issue"
				then ("Closed #" .. tostring(m.iid))
				else ("Reopened #" .. tostring(m.iid))
			finish(err == nil, msg, err, function()
				if state.overlay ~= nil and state.overlay.kind == "confirm" then
					state.overlay = nil
				end
				if same_issue_detail() then
					if type(data) == "table" then
						state.issue_detail.issue.status = "ok"
						state.issue_detail.issue.data = data
					else
						fetch_issue_section(state, cx, "issue")
					end
				end
			end, nil)
		end)
	else
		state.mutating = nil
	end
end

-- Trust and pin gate for every checkout/agent path: the host must be a
-- configured profile and the target must pass the project pin, using
-- the target's project_id when known. Runs before any checkout search,
-- clone, or agent launch.
local function agent_target_allowed(spec: AgentTarget): boolean
	if type(spec.host) ~= "string" or type(spec.project_path) ~= "string" or type(spec.iid) ~= "number" then
		return false
	end
	if not state_mod.is_valid_host(spec.host) or not state_mod.is_valid_project_path(spec.project_path) then
		return false
	end
	if auth.get_profile(spec.host) == nil then
		return false
	end
	local project_id: number? = if type(spec.project_id) == "number" then spec.project_id else nil
	return auth.is_project_allowed(spec.project_path, project_id)
end

-- Shared pre-take validation for the three launch messages
-- (agent_launch_options, cancel_agent_launch, take_agent_launch):
-- the pending entry must exist and be unexpired, the caller must
-- name the originating pane, and the target must still be trusted.
-- Returns the pending entry and origin, or nil plus the error code.
-- This function never mutates launch state: expiry and cancellation
-- are released centrally by release_pending_launch, so a caller
-- that only validates (options, a refused cancel) cannot strand
-- the loading entry or the agent_pending flag.
-- `consume` is left to the take handler: options and cancel never
-- consume the launch.
local function pre_take_entry(data: any): (PendingAgentLaunch?, any?, string?)
	local entry = pending_launches[data.id]
	if entry == nil or (not entry.taking and tern.now() > entry.expires_at) then
		return nil, nil, "unknown_or_expired"
	end
	local origin = running[entry.pane]
	if origin == nil or type(data.pane) ~= "number" or data.pane ~= entry.pane then
		return nil, nil, "origin_mismatch"
	end
	if not agent_target_allowed(entry) then
		return nil, nil, "untrusted_or_pinned"
	end
	return entry, origin, nil
end

-- Loading-block state, keyed by the launch id. The window opens the
-- block; the host updates it through tern.on("message") replies and
-- closes it when the agent starts or the launch fails.
type LoadingEntry = {
	id: string,
	pane: number,
	origin_pane: number,
	kind: string,
	host: string,
	project_path: string,
	iid: number,
	sha: string?,
	project_id: number?,
	mode: "draft" | "work",
	steps: { { label: string, done: boolean, active: boolean } },
	detail: string?,
	error: string?,
	busy: boolean,
	notes: string?,
	worktree: { [string]: any }?,
	observe_fetch: issue_worktree.FetchObserver?,
	cancelled: boolean,
	closed: boolean,
	block_cx: any?,
	child: any?,
	timer: any?,
	-- Host-driven ASCII constellation (~16 ms wall-clock timer).
	anim_timer: any?,
	anim_t0: number?, -- tern.now() ms at anim start
	anim_paint_n: number?, -- paints since start (metrics)
	anim_last_paint_ms: number?,
	cols: number?,
	rows: number?,
	-- Step indices that just flipped to done (short nova burst).
	nova: { number }?,
	nova_until_ms: number?, -- tern.now() deadline for nova
	nova_t0_sec: number?, -- elapsed sec when nova started
	prev_done: { [string]: boolean }?,
	sky: string?,
	omp_agent: boolean?,
	omp_executable: string?,
	-- Full configured agent command line (for --profile etc.); never from GitLab.
	omp_agent_command: string?,
	exec_mode: string?,
	skills: { string }?,
	branch_override: string?,
	-- Multi-issue Swarm (validated ascending iids); nil = single issue.
	iids: { number }?,
	-- Launch id (entry.id) — launch-scoped verify-only worktrees.
	launch_id: string?,
	-- Admitted eligible iids after preflight (multi only).
	swarm_eligible: { number }?,
	-- Provisional verify-only iids after preflight (multi only).
	swarm_verify_only: { number }?,
	-- True when preflight reduced the marked set (triaged route).
	swarm_triaged: boolean?,
	-- Multi: verified remote DEV source; the configured default is protected only.
	swarm_base: string?,
	swarm_default: string?,
	-- Report only: never reused as an admission, worktree, or board target.
	swarm_excluded: { state_mod.SwarmExcludedIssue }?,
	-- Single/MR only: host-derived immutable review target.
	swarm_launch: shell_argv.SwarmLaunch?,
	viewer_origin: RunningEntry?,
	owner_unconfirmed: boolean?,
	-- Multi lead flag only when ensure created the branch (-b), not the wt dir alone.
	worktree_created_branch: boolean?,
	reply_ev: any?,
	replied: boolean,
	consumed: boolean,
	-- Real work completion (independent of paced visible stars).
	real_done: { [string]: boolean }?,
	-- Wall time when the current visible active star became active.
	step_active_at: number?,
	-- Successful take payload held until paced stars + arrival burst finish.
	pending_reply: any?,
	-- tern.now() deadline for the Agent arrival burst before reply.
	arrival_until: number?,
}

local loading_entries: { [string]: LoadingEntry } = {}

local function loading_target(entry: LoadingEntry): string
	local kind = if entry.kind == "issue" then "Issue #" else "MR !"
	local iid = if entry.iid ~= nil then tostring(entry.iid) else "?"
	local project = if type(entry.project_path) == "string" and entry.project_path ~= "" then entry.project_path else "?"
	local host = if type(entry.host) == "string" and entry.host ~= "" then entry.host else "?"
	return kind .. iid .. " · " .. project .. " · " .. host
end

local function loading_step(entry: LoadingEntry, label: string): { label: string, done: boolean, active: boolean }?
	for _, step in ipairs(entry.steps) do
		if step.label == label then
			return step
		end
	end
	return nil
end

local function loading_set_step_label(entry: LoadingEntry, label: string, done: boolean, active: boolean)
	local step = loading_step(entry, label)
	if step ~= nil then
		step.done = done
		step.active = active
	end
end

-- Steps this launch will actually run. Kind decides Worktree; mode=="work"
-- includes Project notes (omp generates them; non-omp marks the step done).
-- Exactly one incomplete step is active so the sky has one active star.
-- Visible done is paced later. Checkout is real-ready at open but starts
-- active (not done) and dwells ≥ LOADING_STEP_MS like every other star.
local function loading_build_steps(kind: string, mode: string): { { label: string, done: boolean, active: boolean } }
	local steps: { { label: string, done: boolean, active: boolean } } = {
		{ label = "Checkout", done = false, active = true },
	}
	if kind == "issue" then
		table.insert(steps, { label = "Worktree", done = false, active = false })
	end
	if mode == "work" then
		table.insert(steps, { label = "Project notes", done = false, active = false })
	end
	table.insert(steps, { label = "Agent", done = false, active = false })
	return steps
end

local function loading_init_real_done(entry: LoadingEntry)
	-- Checkout has no async work at open; real is ready so the pace tick
	-- can advance it after the dwell. Other steps marked as they finish.
	local real: { [string]: boolean } = { Checkout = true }
	entry.real_done = real
	entry.step_active_at = tern.now()
	entry.pending_reply = nil
	entry.arrival_until = nil
end

local function viewer_trusted(source: any): boolean
	local project_id = if type(source.project_id) == "number" then source.project_id else nil
	return state_mod.is_valid_host(source.host) and state_mod.is_valid_project_path(source.project)
		and auth.get_profile(source.host) ~= nil and (project_id ~= nil or auth.pin_project_id() == nil)
		and auth.is_project_allowed(source.project, project_id)
end

-- Answer the pending take exactly once. The take handler returns nil
-- while preparation runs and replies here when it finishes; a cancel
-- (loading block closed) replies through the same stored event. The
-- reply is a method on the event (`ev:reply(value)`, see
-- `tern docs reference/api-host`): storing `ev.reply` and calling it
-- without `self` raises inside the pcall and the window's
-- `cx.hosts:send` awaitable never resolves, so the worktree is built
-- but no agent ever opens.
local function loading_reply_once(entry: LoadingEntry, value: any)
	if entry.replied then
		return
	end
	entry.replied = true
	local rec = launch_mark_cleanup[entry.id]
	local eligible = entry.swarm_eligible
	if rec ~= nil and eligible ~= nil and #eligible > 0 and value.ok == true and type(value.swarm_state_path) == "string" then
		local origin = running[rec.pane]
		if origin ~= nil then
			-- The mark record includes verify-only IDs; the mailbox must not.
			rec.board = {
				project = entry.project_path,
				iids = eligible,
				origin = origin,
				expires_at = tern.now() + AGENT_LAUNCH_TTL_MS,
			}
		end
	end
	if entry.reply_ev ~= nil then
		reply_managed_launch(entry.id, value, function(reply)
			if reply.ok ~= true then launch_mark_cleanup[entry.id] = nil end
			local sent = pcall(function()
				entry.reply_ev:reply(reply)
			end)
			local origin = entry.viewer_origin
			if sent and origin ~= nil and reply.ok == true and type(reply.swarm_state_path) == "string" then
				local source = { host = entry.host, project = entry.project_path, project_id = entry.project_id }
				local pane = entry.origin_pane
				goal_viewer.register(entry.reply_ev, entry.id, reply.swarm_state_path, pane, AGENT_LAUNCH_TTL_MS, function()
					return running[pane] == origin and not origin.state.stopped and origin.state.host == source.host
				end, source, viewer_trusted)
			end
		end)
	end
end

-- Canvas size for the ASCII constellation from the block's cols/rows.
local function loading_canvas_size(entry: LoadingEntry): (number, number)
	local chrome = view_loading.chrome_rows(entry)
	return constellation_ansi.canvas_size(entry.cols, entry.rows, chrome)
end

local function loading_elapsed_sec(entry: LoadingEntry): number
	local t0 = entry.anim_t0
	if type(t0) ~= "number" then
		return 0
	end
	return math.max(0, (tern.now() - t0) / 1000)
end

-- Detect stars that just completed so the sky can fire a short nova burst.
local function loading_update_nova(entry: LoadingEntry)
	local prev = entry.prev_done
	if type(prev) ~= "table" then
		prev = {}
	end
	local nova: { number } = {}
	local next_done: { [string]: boolean } = {}
	for i, step in ipairs(entry.steps) do
		local key = tostring(step.label or i)
		if step.done then
			next_done[key] = true
			if prev[key] ~= true then
				table.insert(nova, i)
			end
		end
	end
	entry.prev_done = next_done
	local now = tern.now()
	if #nova > 0 then
		entry.nova = nova
		-- ~0.9 s shockwave in wall time
		entry.nova_until_ms = now + 900
		entry.nova_t0_sec = loading_elapsed_sec(entry)
	elseif type(entry.nova_until_ms) == "number" and now >= entry.nova_until_ms then
		entry.nova = nil
		entry.nova_until_ms = nil
		entry.nova_t0_sec = nil
	end
end

-- Build one ANSI sky frame into entry.sky (wall-clock t; cheap paint).
local function loading_paint_sky(entry: LoadingEntry)
	loading_update_nova(entry)
	local w, h = loading_canvas_size(entry)
	local failed = type(entry.error) == "string" and entry.error ~= ""
	local steps_for_sky: { constellation_ansi.Step } = {}
	for _, st in ipairs(entry.steps) do
		table.insert(steps_for_sky, {
			label = if type(st.label) == "string" then st.label else "",
			done = st.done == true,
			active = st.active == true,
		})
	end
	local t_sec = loading_elapsed_sec(entry)
	entry.sky = constellation_ansi.render({
		cols = w,
		rows = h,
		t = t_sec,
		steps = steps_for_sky,
		failed = failed,
		nova = entry.nova,
		nova_t0 = entry.nova_t0_sec,
	})
	entry.anim_paint_n = (if type(entry.anim_paint_n) == "number" then entry.anim_paint_n else 0) + 1
	entry.anim_last_paint_ms = tern.now()
end

-- Re-render the loading block through the BlockCx captured at init.
-- Host timer/process/fetch callbacks get no cx, so the block keeps its
-- own; rendering is best-effort and never raises into the work loop.
local function loading_render(entry: LoadingEntry)
	if not entry.closed then
		loading_paint_sky(entry)
	end
	if entry.block_cx ~= nil then
		pcall(function()
			entry.block_cx:render()
		end)
	end
end

local function loading_stop_anim(entry: LoadingEntry)
	if entry.anim_timer ~= nil then
		cancel_timer(entry.anim_timer)
		entry.anim_timer = nil
	end
end

-- Loading sky motion + paced step hold (one place for timing).
local LOADING_FRAME_MS = 1000 / 60
-- Each visible star stays active at least this long before turning done.
local LOADING_STEP_MS = 1000
-- After the Agent star is reached, arrival burst then take reply.
local LOADING_ARRIVAL_MS = 800

-- Forward: pace tick may finish a held take.
local loading_pace_tick: (LoadingEntry) -> () = nil
local loading_release_held: (LoadingEntry) -> () = nil

local function loading_start_anim(entry: LoadingEntry)
	loading_stop_anim(entry)
	entry.anim_t0 = tern.now()
	entry.anim_paint_n = 0
	if entry.real_done == nil then
		loading_init_real_done(entry)
	end
	if entry.step_active_at == nil then
		entry.step_active_at = entry.anim_t0
	end
	-- Absolute timeline: advance by period; re-anchor only if >1 frame late.
	local next_deadline = tern.now() + LOADING_FRAME_MS
	loading_paint_sky(entry)
	local function tick()
		if entry.cancelled or entry.closed then
			entry.anim_timer = nil
			return
		end
		if type(entry.error) == "string" and entry.error ~= "" then
			entry.anim_timer = nil
			return
		end
		local now = tern.now()
		if now + 0.5 < next_deadline then
			local wait = math.max(1, math.floor(next_deadline - now))
			local ok_early, timer_early = pcall(tern.timer, wait, tick)
			if ok_early then
				entry.anim_timer = timer_early
			else
				entry.anim_timer = nil
			end
			return
		end
		-- Skip missed frames without bursting; keep phase on the grid.
		next_deadline += LOADING_FRAME_MS
		if now > next_deadline + LOADING_FRAME_MS then
			next_deadline = now + LOADING_FRAME_MS
		end
		loading_pace_tick(entry)
		loading_render(entry)
		local after = tern.now()
		local wait = math.max(1, math.floor(next_deadline - after))
		local ok, timer = pcall(tern.timer, wait, tick)
		if ok then
			entry.anim_timer = timer
		else
			entry.anim_timer = nil
		end
	end
	local ok, timer = pcall(tern.timer, math.max(1, math.floor(LOADING_FRAME_MS)), tick)
	if ok then
		entry.anim_timer = timer
	end
end

local function loading_fail(entry: LoadingEntry, msg: string)
	if entry.closed then
		return
	end
	entry.pending_reply = nil
	entry.arrival_until = nil
	entry.error = msg
	entry.busy = false
	loading_stop_anim(entry)
	loading_paint_sky(entry)
	loading_render(entry)
end

loading_alive = function(entry: LoadingEntry): boolean
	return not entry.cancelled and not entry.closed
end

-- Mark real work complete for a step. Visible stars catch up via pace;
-- never forces the sky ahead of real work.
local function loading_mark_real(entry: LoadingEntry, label: string)
	if entry.real_done == nil then
		loading_init_real_done(entry)
	end
	local real = entry.real_done
	if real ~= nil then
		real[label] = true
	end
end

-- Release a held successful take after paced stars + Agent arrival burst.
loading_release_held = function(entry: LoadingEntry)
	if entry.cancelled or entry.closed or entry.replied then
		return
	end
	local value = entry.pending_reply
	if value == nil then
		return
	end
	entry.pending_reply = nil
	entry.arrival_until = nil
	entry.busy = false
	loading_stop_anim(entry)
	entry.closed = true
	if loading_entries[entry.id] == entry then
		loading_entries[entry.id] = nil
	end
	-- Pending flag stays set through the hold so a second click cannot
	-- start another launch before this take replies.
	if running[entry.origin_pane] ~= nil then
		running[entry.origin_pane].state.agent_pending = false
	end
	loading_reply_once(entry, value)
end

-- Advance visible stars: done only when real is done and the star has
-- been active ≥ LOADING_STEP_MS. Agent (last) starts an arrival burst
-- once real prep is ready and the star is active; then release hold.
loading_pace_tick = function(entry: LoadingEntry)
	if entry.cancelled or entry.closed then
		return
	end
	if type(entry.error) == "string" and entry.error ~= "" then
		return
	end
	if entry.real_done == nil then
		loading_init_real_done(entry)
	end
	local real = entry.real_done
	if real == nil then
		return
	end
	local now = tern.now()
	local steps = entry.steps
	local n = #steps
	local i = 1
	while i <= n do
		local step = steps[i]
		if step.done then
			i += 1
		else
			if not step.active then
				step.active = true
				entry.step_active_at = now
			end
			local since = entry.step_active_at
			if type(since) ~= "number" then
				since = now
				entry.step_active_at = now
			end
			local elapsed = now - since
			local real_ok = real[step.label] == true
			local is_last = i == n
			if is_last then
				-- Agent star: dwell ≥ LOADING_STEP_MS active like every other
				-- star, then the arrival burst; release the take after both.
				if entry.pending_reply ~= nil and real_ok and elapsed >= LOADING_STEP_MS then
					if entry.arrival_until == nil then
						entry.arrival_until = now + LOADING_ARRIVAL_MS
						-- Nova flash on the Agent star for the arrival burst.
						entry.nova = { i }
						entry.nova_until_ms = entry.arrival_until
						entry.nova_t0_sec = loading_elapsed_sec(entry)
					end
					if now >= entry.arrival_until then
						loading_release_held(entry)
					end
				end
				return
			end
			-- Intermediate: never ahead of real; dwell at least LOADING_STEP_MS.
			if real_ok and elapsed >= LOADING_STEP_MS then
				step.done = true
				step.active = false
				local next_step = steps[i + 1]
				if next_step ~= nil then
					next_step.active = true
					next_step.done = false
					entry.step_active_at = now
				end
			end
			return
		end
	end
end

-- Hold a successful take until paced constellation reaches Agent + burst.
-- Forward declare: loading_finish_ok may refuse a swarm take via finish_err.
local loading_finish_err: (LoadingEntry, any) -> ()

-- Multi work reply must carry full swarm flags or refuse (no half-swarm).
-- Admitted IDs only: the full admitted set (eligible ∪ verify-only)
-- travels in --swarm-issues; verify-only is the positive subset flag.
-- Held/existing never cross the seam. Mark cleanup binds to admitted.
local function attach_multi_swarm_reply_flags(entry: LoadingEntry, value: any): string?
	if type(value) ~= "table" or value.ok ~= true or value.mode ~= "work" then
		return nil
	end
	local admitted = entry.iids
	if type(admitted) ~= "table" or #admitted < 1 then
		return nil
	end
	local csv = state_mod.swarm_issues_csv(admitted, entry.swarm_triaged == true)
	local base = entry.swarm_base
	if type(csv) ~= "string" or type(base) ~= "string" or base == "" then
		return "swarm_flags_incomplete"
	end
	if type(entry.project_id) ~= "number" then
		return "swarm_flags_incomplete"
	end
	value.swarm_issues = csv
	value.swarm_base = base
	if entry.exec_mode == "swarm" then
		if not shell_argv.is_safe_swarm_branch(entry.swarm_default) then
			return "swarm_flags_incomplete"
		end
		value.swarm_default = entry.swarm_default
	end
	if entry.swarm_triaged == true then
		value.swarm_triaged = true
	end
	if type(entry.swarm_verify_only) == "table" and #entry.swarm_verify_only > 0 then
		local vo_csv = state_mod.swarm_verify_only_csv(entry.swarm_verify_only)
		if vo_csv ~= nil then
			value.swarm_verify_only = vo_csv
		end
	end
	if entry.worktree_created_branch == true and type(entry.branch_override) == "string"
		and state_mod.valid_worktree_branch_name(entry.branch_override) then
		value.swarm_lead_branch = entry.branch_override
	end
	-- Drop any prior cleanup for this pane before recording this launch.
	for id, rec in pairs(launch_mark_cleanup) do
		if type(rec) == "table" and rec.pane == entry.origin_pane then
			launch_mark_cleanup[id] = nil
		end
	end
	launch_mark_cleanup[entry.id] = {
		host = entry.host,
		project_id = entry.project_id,
		iids = admitted,
		pane = entry.origin_pane,
	}
	return nil
end

local function clear_launch_mark_cleanup_for_pane(pane: number)
	for id, rec in pairs(launch_mark_cleanup) do
		if type(rec) == "table" and rec.pane == pane then
			launch_mark_cleanup[id] = nil
		end
	end
end

local function loading_finish_ok(entry: LoadingEntry, value: any)
	if entry.cancelled or entry.replied then
		return
	end
	local multi_flag_err = attach_multi_swarm_reply_flags(entry, value)
	if multi_flag_err ~= nil then
		loading_finish_err(entry, { ok = false, error = multi_flag_err })
		return
	end
	if entry.exec_mode == "swarm" and value.mode == "work" and value.swarm_issues == nil then
		local binding = entry.swarm_launch
		local mode = if entry.kind == "issue" then "single-issue" else "mr"
		if binding == nil or binding.mode ~= mode or binding.iid ~= entry.iid then
			loading_finish_err(entry, { ok = false, error = "swarm_review_context" })
			return
		end
		value.swarm_launch = binding
	end
	local decorated, swarm_err = decorate_swarm_work_reply(
		value,
		entry.id,
		entry.exec_mode,
		entry.omp_agent
	)
	if swarm_err ~= nil then
		loading_finish_err(entry, {
			ok = false,
			error = swarm_err,
			detail = if swarm_err == "swarm_version" then swarm_runtime_reason else nil,
		})
		return
	end
	value = decorated
	if entry.closed then
		loading_reply_once(entry, value)
		return
	end
	if entry.real_done == nil then
		loading_init_real_done(entry)
	end
	-- All real work is done; Agent is ready to launch after the hold.
	for _, step in ipairs(entry.steps) do
		loading_mark_real(entry, step.label)
	end
	entry.pending_reply = value
	loading_pace_tick(entry)
	if entry.replied or entry.closed then
		return
	end
	loading_render(entry)
	-- Hold timer independent of the 60 fps paint loop so a missed anim
	-- tick cannot leave the take hanging after prep is done.
	local function hold_tick()
		if entry.cancelled or entry.closed or entry.replied then
			return
		end
		if entry.pending_reply == nil then
			return
		end
		loading_pace_tick(entry)
		if entry.replied or entry.closed or entry.pending_reply == nil then
			return
		end
		loading_render(entry)
		pcall(function()
			tern.timer(50, hold_tick)
		end)
	end
	pcall(function()
		tern.timer(50, hold_tick)
	end)
end

-- Failures never wait on the constellation.
loading_finish_err = function(entry: LoadingEntry, value: any)
	if type(entry.id) == "string" then
		launch_mark_cleanup[entry.id] = nil
		cancel_managed_launch(entry.id, false)
	end
	entry.pending_reply = nil
	entry.arrival_until = nil
	loading_stop_anim(entry)
	if not entry.closed then
		entry.busy = false
		entry.closed = true
	end
	if loading_entries[entry.id] == entry then
		if type(entry.origin_pane) == "number" and running[entry.origin_pane] ~= nil then
			running[entry.origin_pane].state.agent_pending = false
		end
		loading_entries[entry.id] = nil
	end
	loading_reply_once(entry, value)
end

local function loading_kill_child(entry: LoadingEntry)
	if entry.child ~= nil then
		local child = entry.child
		entry.child = nil
		pcall(function()
			child:kill("kill")
		end)
	end
end

local function loading_cancel(entry: LoadingEntry, owner_unconfirmed: boolean?)
	if entry.closed then
		return
	end
	entry.cancelled = true
	entry.owner_unconfirmed = owner_unconfirmed
	if not owner_unconfirmed then cancel_managed_launch(entry.id, false) end
	entry.pending_reply = nil
	entry.arrival_until = nil
	if type(entry.id) == "string" and entry.id ~= "" then
		launch_mark_cleanup[entry.id] = nil
	end
	if entry.timer ~= nil then
		cancel_timer(entry.timer)
		entry.timer = nil
	end
	loading_stop_anim(entry)
	loading_kill_child(entry)
	if type(entry.id) == "string" and entry.id ~= "" then
		loading_entries[entry.id] = nil
		pending_launches[entry.id] = nil
	end
	if type(entry.origin_pane) == "number" and running[entry.origin_pane] ~= nil then
		running[entry.origin_pane].state.agent_pending = false
	end
	-- Unblock the waiting take so the window can close the loading
	-- block and report the cancellation instead of hanging. No agent.
	loading_reply_once(entry, { ok = false, error = "cancelled" })
end

-- Central, idempotent release of a never-taken launch: cancel any
-- in-flight catalog query, drop the pending entry, cancel the
-- loading block (which kills its child and timer and replies to a
-- waiting take), and clear the origin's agent_pending flag. Safe
-- to call for an unknown or already-released id, and never touches
-- a launch that was already taken: a consumed loading entry is
-- left to its own completion, so a late expiry or cancel cannot
-- kill a preparation that is already running.
release_pending_launch = function(id: string)
	local handle = agent_launch_options_in_flight[id]
	if handle ~= nil then
		agent_launch_options_in_flight[id] = nil
		pcall(function()
			handle.cancel()
		end)
	end
	local pending = pending_launches[id]
	pending_launches[id] = nil
	local loading = loading_entries[id]
	if loading ~= nil and (not loading.consumed or loading.replied) then
		-- Never cancel a take still preparing (consumed, unreplied);
		-- a finished one is stale and safe to drop.
		loading_cancel(loading)
		if loading_entries[id] == loading then
			loading_entries[id] = nil
		end
		return
	end
	if loading ~= nil then
		-- A take is still preparing: its own completion paths clear
		-- agent_pending; releasing it here would allow a second
		-- launch while the first is still running.
		return
	end
	if pending ~= nil then
		local origin = running[pending.pane]
		if origin ~= nil then
			origin.state.agent_pending = false
		end
	end
end



-- Title/description already in origin panel memory (never fetched for
-- prep). Cap and control-strip happen inside build_agent_prep_request.
-- Detail first; then the in-memory list (Shift+T from the issue/MR list
-- still has the row title). Never put these strings in the agent prompt.
local function origin_issue_text(origin: any?, kind: string, host: string, project_path: string, iid: number): (string?, string?)
	if origin == nil or type(origin.state) ~= "table" then
		return nil, nil
	end
	local st = origin.state
	local function from_fields(title: any, description: any): (string?, string?)
		local t = if type(title) == "string" and title ~= "" then title else nil
		local d = if type(description) == "string" and description ~= "" then description else nil
		return t, d
	end
	local function item_matches(it: any): boolean
		if type(it) ~= "table" or type(it.iid) ~= "number" or it.iid ~= iid then
			return false
		end
		-- Prefer path when the list item carries one; else accept the
		-- same host's list under the launch's project path.
		local it_path = url.extract_project_path(it)
		if type(it_path) == "string" and it_path ~= "" then
			return it_path == project_path
		end
		-- Project-scoped lists share state.context.path / host.
		if type(st.host) == "string" and st.host == host
			and type(st.context) == "table"
			and type(st.context.path) == "string"
			and st.context.path == project_path then
			return true
		end
		return false
	end
	if kind == "issue" then
		local idet = st.issue_detail
		if type(idet) == "table"
			and idet.host == host
			and idet.project_path == project_path
			and idet.iid == iid
			and type(idet.issue) == "table"
			and idet.issue.status == "ok"
			and type(idet.issue.data) == "table" then
			local data = idet.issue.data
			return from_fields(data.title, data.description)
		end
		local items = if type(st.issues) == "table" then st.issues.items else nil
		if type(items) == "table" then
			for _, it in items do
				if item_matches(it) then
					return from_fields(it.title, it.description)
				end
			end
		end
		return nil, nil
	end
	if kind == "mr" then
		local detail = st.detail
		if type(detail) == "table"
			and detail.host == host
			and detail.project_path == project_path
			and detail.iid == iid
			and type(detail.mr) == "table"
			and detail.mr.status == "ok"
			and type(detail.mr.data) == "table" then
			local data = detail.mr.data
			return from_fields(data.title, data.description)
		end
		if type(st.mrs) == "table" then
			for _, mr in st.mrs do
				if item_matches(mr) then
					return from_fields(mr.title, mr.description)
				end
			end
		end
	end
	return nil, nil
end

-- Second @smol call for branch slug + installed skills. Never merges with notes.
-- Non-omp agents get no skills (they do not understand skill://).
-- `checkout_cwd` is the resolved checkout the take already validated
-- (AgentTarget.cwd). Issue worktrees do not exist yet at prep time, so
-- project skill roots are scanned on that checkout; the agent later
-- runs in the worktree beside it.
local function run_agent_prep(entry: LoadingEntry, origin: any?, checkout_cwd: string?, done: () -> ())
	if entry.mode ~= "work" or not entry.omp_agent then
		entry.skills = nil
		done()
		return
	end
	local title, description = origin_issue_text(origin, entry.kind, entry.host, entry.project_path, entry.iid)
	local multi_titles: { string }? = nil
	-- Triaged: a single admitted issue still runs the multi prep path.
	if type(entry.iids) == "table" and (#entry.iids >= 2 or entry.swarm_triaged == true) then
		multi_titles = {}
		-- Titles from marks store only (never GitLab fetch). Cap like single title.
		local store = if origin ~= nil and type(origin.state) == "table" and type(origin.state.issues) == "table"
			then origin.state.issues.marks
			else nil
		if store ~= nil then
			local snaps = issue_marks.list(store)
			local titles = state_mod.multi_prep_titles_from_snaps(
				snaps,
				entry.host,
				entry.project_id,
				entry.iids,
				entry.swarm_triaged == true
			)
			for _, st in ipairs(titles) do
				table.insert(multi_titles, st)
			end
		end
		-- Keep empty table: multi mode must not fall back to single-issue prep.
	end
	-- Issues name a branch + skills; MR review only chooses skills.
	entry.detail = if entry.kind == "mr" then "Choosing skills…" else "Naming branch and skills…"
	loading_render(entry)
	local project_cwd: string? = nil
	if type(checkout_cwd) == "string" and checkout_cwd ~= "" and string.sub(checkout_cwd, 1, 1) == "/" then
		project_cwd = checkout_cwd
	end
	set_managed_preparing(entry.id, true)
	agent_prep.prepare(
		entry,
		entry.omp_executable or "omp",
		entry.kind,
		title,
		description,
		function(result)
			set_managed_preparing(entry.id, false)
			if not loading_alive(entry) then
				return
			end
			if type(result) == "table" then
				if type(result.branch) == "string" and state_mod.valid_worktree_branch_name(result.branch) then
					-- Issues only: MR review never renames or creates a worktree.
					-- Multi-issue: BRANCH is already nil from prep.
					if entry.kind == "issue" and (entry.iids == nil or #entry.iids < 2) then
						entry.branch_override = result.branch
					end
				end
				if type(result.skills) == "table" then
					entry.skills = result.skills
				end
			end
			if entry.skills == nil then
				entry.skills = {}
			end
			done()
		end,
		project_cwd,
		entry.omp_agent_command,
		multi_titles
	)
end

local function cache_notice(prompt: string?, storage: CheckoutStorage?): string?
	if prompt and storage == "managed" then
		return prompt .. "\n\nThis checkout is in the managed cache and may be removed after inactivity. Remind the user to save work that was not pushed."
	end
	return prompt
end

local function build_work_prompt(entry: LoadingEntry, locale: string?, storage: CheckoutStorage?, worktree: { [string]: any }?, notes: string?): string?
	local prompt: string?
	if type(entry.iids) == "table" and (#entry.iids >= 2 or entry.swarm_triaged == true) then
		prompt = state_mod.build_multi_issue_prompt(
			entry.host,
			entry.project_path,
			entry.iids,
			locale,
			storage == "legacy",
			worktree,
			notes,
			entry.skills,
			entry.swarm_triaged == true,
			entry.swarm_verify_only,
			entry.swarm_excluded
		)
	else
		prompt = state_mod.build_agent_prompt(
			entry.kind,
			entry.host,
			entry.project_path,
			entry.iid,
			entry.sha,
			locale,
			storage == "legacy",
			worktree,
			notes,
			entry.exec_mode,
			entry.skills,
			entry.swarm_launch
		)
	end
	return cache_notice(prompt, storage)
end

-- Only fixed descriptions and a checked issue number can reach the
-- loading block / failure toast. Do not forward Git or repository text.
local WORKTREE_FAILURES: { [string]: string } = {
	loading_missing = "The worktree preparation pane is unavailable.",
	default_metadata = "Could not verify the project's default branch.",
	invalid_request = "Invalid issue or worktree request.",
	main_checkout = "Could not verify the main checkout.",
	remote = "Could not verify a fetch remote for this project.",
	dev_unavailable = "Remote dev is unavailable. Check the remote and fetch access.",
	default_unavailable = "The remote default branch is unavailable.",
	protected_branch = "The issue branch is protected.",
	protected_upstream = "The branch has a protected or unverified upstream.",
	upstream = "Could not verify the branch upstream.",
	not_on_dev = "The existing branch does not contain the verified dev tip.",
	ancestry = "Could not verify branch ancestry against dev.",
	checkout_identity = "Could not verify the worktree and its checkout.",
	occupied = "The worktree location is occupied but not registered here.",
	detached = "The issue worktree has a detached HEAD.",
	verify_request = "Could not validate the verification launch.",
	verify_fetch = "Verification requires a fresh fetch of remote dev.",
	verify_reuse = "Verification needs a clean, detached checkout at the dev tip.",
	checkout_write = "Git could not write a checkout file. Check free space, quota and permissions, then retry.",
	add_timeout = "Git timed out adding the worktree.",
	add_failed = "Git could not add a worktree for a new branch.",
	attach_failed = "Git could not attach the existing issue branch.",
	verify_add_failed = "Git could not add the detached verification worktree.",
}

local function worktree_failure(iid: number, reason: string?)
	local prefix = if shell_argv.is_safe_swarm_iid(iid) then string.format("#%.0f: ", iid) else ""
	local message = WORKTREE_FAILURES[reason or ""] or "Could not prepare the issue worktree."
	return { ok = false, error = "worktree_failed", detail = prefix .. message }
end

-- Prepare an issue launch: resolve the project's default branch, then
-- create or reuse the isolated worktree. issue_worktree.ensure picks
-- the source by entry.exec_mode: swarm sources `<remote>/dev` (no
-- default/PRD fallback), every other mode sources
-- `<remote>/<default_branch>`. The leader-only verify-only route
-- (entry.iid in the typed swarm_verify_only subset) instead opens a
-- detached DEV verify worktree via ensure_verify_only. Only a successful
-- take continues to `done`; failures end the pending launch here.
local function generate_project_notes(entry: LoadingEntry, root: string, done: (string?) -> ())
	set_managed_preparing(entry.id, true)
	project_notes.generate(entry, root, entry.omp_executable or "omp", function(notes)
		set_managed_preparing(entry.id, false)
		done(notes)
	end, entry.omp_agent_command)
end

local function prepare_issue_worktree(entry: LoadingEntry, root: string, done: (string) -> ())
	local function fail(reason: string?)
		local reply = worktree_failure(entry.iid, reason)
		pending_launches[entry.id] = nil
		loading_fail(entry, reply.detail)
		loading_finish_err(entry, reply)
	end
	local leader_is_verify_only = entry.exec_mode == "swarm"
		and type(entry.swarm_verify_only) == "table"
		and entry.iid ~= nil
		and table.find(entry.swarm_verify_only, entry.iid) ~= nil
	local function with_project(project: any?)
		if not loading_alive(entry) then
			return
		end
		local default_branch = if type(project) == "table" and type(project.default_branch) == "string" and project.default_branch ~= "" then project.default_branch else nil
		if default_branch == nil then
			fail("default_metadata")
			return
		end
		local override = if type(entry.branch_override) == "string" and state_mod.valid_worktree_branch_name(entry.branch_override) then entry.branch_override else nil
		-- Triaged launches stay multi even when only one issue is
		-- admitted (remote_base + fetch_on_reuse), so a single-issue
		-- triaged lead still reports the source base, not a local branch.
		local multi = (type(entry.iids) == "table" and #entry.iids >= 2) or entry.swarm_triaged == true
		if multi and entry.exec_mode == "swarm" then
			if not shell_argv.is_safe_swarm_branch(default_branch) then
				fail("default_metadata")
				return
			end
			entry.swarm_default = default_branch
		end
		local ensure_opts = if multi then { fetch_on_reuse = true } else nil
		-- Both ensure entry points report the same (info, reason) to
		-- finish_worktree below; verify-only takes no override/opts.
		local function ensure_worktree(cb: (any?, string?) -> ())
			if leader_is_verify_only then
				issue_worktree.ensure_verify_only(entry, root, "dev", cb)
			else
				issue_worktree.ensure(entry, root, default_branch, cb, override, ensure_opts)
			end
		end
		local function finish_worktree(info: any?, reason: string?)
			set_managed_preparing(entry.id, false)
			if not loading_alive(entry) then
				return
			end
			local launch = pending_launches[entry.id]
			if launch and launch.storage == "legacy" and launch.cwd == root then
				local identity = checkout_identity(launch.host, launch.project_path, launch.cache_repo or root)
				legacy_nonwrite_refusals[identity] = if info == nil and reason ~= "checkout_write" then true else nil
			end
			if info == nil then
				fail(reason)
				return
			end
			local wt = info.path
			loading_mark_real(entry, "Worktree")
			entry.worktree = info
			-- Multi flags/prompt require remote_base only. Never fall back to
			-- info.base (may be the user's existing branch name) — leave
			-- swarm_base empty so attach_multi refuses the half-swarm.
			if multi then
				entry.swarm_base = if type(info.remote_base) == "string" and info.remote_base ~= ""
					then info.remote_base
					else nil
			else
				entry.swarm_base = if type(info.base) == "string" then info.base else nil
			end
			entry.worktree_created_branch = info.created_branch == true
			-- Boot box / status must show the branch actually checked out
			-- (reuse may keep an older slug than this launch's prep).
			-- A detached verify worktree has no branch: never adopt "".
			if type(info.branch) == "string" and info.branch ~= "" and state_mod.valid_worktree_branch_name(info.branch) then
				entry.branch_override = info.branch
			end
			entry.detail = if info.created == true
				then ("Created worktree " .. wt .. " on " .. info.branch)
				else ("Reusing worktree " .. wt .. " on " .. info.branch)
			-- Notes only in Work mode, and only for omp. Drafts never
			-- ask @smol. Facts come from the ready worktree (`wt`),
			-- never from the main checkout. Visible stars pace separately.
			if entry.mode == "work" and entry.omp_agent then
				loading_render(entry)
				generate_project_notes(entry, wt, function(notes)
					if not loading_alive(entry) then
						return
					end
					entry.notes = notes
					loading_mark_real(entry, "Project notes")
					entry.detail = "Starting agent in " .. wt
					loading_render(entry)
					done(wt)
				end)
			else
				-- No notes step on drafts; mark real if present (work non-omp).
				loading_mark_real(entry, "Project notes")
				entry.detail = "Starting agent in " .. wt
				loading_render(entry)
				done(wt)
			end
		end
		local lease = managed_launches[entry.id]
		if lease then
			entry.observe_fetch = managed_checkout.observe_fetch(lease.unit, function()
				return loading_alive(entry) and managed_launches[entry.id] == lease
					and lease.unit.host == entry.host and lease.unit.project == entry.project_path
					and auth.get_profile(entry.host) ~= nil and auth.is_project_allowed(entry.project_path, entry.project_id)
			end)
		end
		set_managed_preparing(entry.id, true)
		ensure_worktree(finish_worktree)
	end

	local cached = preflight_projects[entry]
	preflight_projects[entry] = nil
	if cached ~= nil then
		with_project(if gitlab.profile_for_project(entry.host, cached) ~= nil then cached else nil)
	elseif entry.exec_mode == "swarm" or auth.pin_project() ~= nil or auth.pin_project_id() ~= nil then
		gitlab.resolve_project_identity(entry.host, entry.project_path, entry.project_id, with_project, function()
			return loading_alive(entry)
		end)
	else
		gitlab.get_project(entry.host, entry.project_id or entry.project_path, with_project)
	end
end

local function launch_agent(state: any, cx: any, spec: AgentTarget, cwd: string, storage: CheckoutStorage?, cache_repo: string?, unit: managed_checkout.Unit?)
	if not agent_target_allowed(spec) then
		state.agent_pending = false
		cx:toast("error", "Could not start agent", "The GitLab target is not trusted or is blocked by the project pin.")
		cx:render()
		return
	end
	local draft = state_mod.build_agent_draft(spec.kind, spec.host, spec.project_path, spec.iid)
	if draft == nil then
		state.agent_pending = false
		cx:toast("error", "Could not start agent", "Invalid GitLab target.")
		cx:render()
		return
	end
	local id = agent_hex_random()
	local multi_iids = if type(spec.iids) == "table" then state_mod.normalize_swarm_issue_iids(spec.iids) else nil
	if type(spec.iids) == "table" and multi_iids == nil then
		state.agent_pending = false
		cx:toast("error", "Could not start agent", "The GitLab target is not valid.")
		cx:render()
		return
	end
	if multi_iids ~= nil and type(spec.project_id) ~= "number" then
		state.agent_pending = false
		cx:toast("error", "Could not start agent", "The GitLab target is not valid.")
		cx:render()
		return
	end
	local entry: LoadingEntry = {
		id = id,
		launch_id = id,
		pane = 0,
		origin_pane = state.pane,
		kind = spec.kind,
		host = spec.host,
		project_path = spec.project_path,
		iid = if multi_iids ~= nil then multi_iids[1] else spec.iid,
		sha = spec.sha,
		project_id = spec.project_id,
		mode = spec.mode,
		iids = multi_iids,
		steps = loading_build_steps(spec.kind, spec.mode),
		detail = "Checkout ready at " .. cwd,
		busy = true,
		cancelled = false,
		closed = false,
		replied = false,
		consumed = false,
	}
	loading_init_real_done(entry)
	loading_entries[id] = entry
	pending_launches[id] = {
		mode = spec.mode,
		kind = spec.kind,
		host = spec.host,
		project_path = spec.project_path,
		iid = if multi_iids ~= nil then multi_iids[1] else spec.iid,
		sha = spec.sha,
		project_id = spec.project_id,
		iids = multi_iids,
		cwd = cwd,
		storage = storage,
		cache_repo = cache_repo,
		unit = unit,
		expires_at = tern.now() + AGENT_LAUNCH_TTL_MS,
		pane = state.pane,
	}
	local url = "https://" .. spec.host .. "/" .. spec.project_path .. "/-/"
		.. (if spec.kind == "issue" then "issues" else "merge_requests") .. "/" .. tostring(spec.iid)
		.. "#tern-glab-agent=" .. id
	-- Opening the launch is the last step before the TTL timer arms:
	-- if it raises, release the pending flag and report instead of
	-- leaving agent_pending stuck until the pane is reopened.
	local ok_open = pcall(function()
		cx:open(url)
	end)
	if not ok_open then
		release_pending_launch(id)
		cx:toast("error", "Could not start agent", "The agent launch could not be opened.")
		cx:render()
		return
	end
	tern.timer(AGENT_LAUNCH_TTL_MS + 1000, function()
		local entry2 = pending_launches[id]
		if entry2 == nil or entry2.taking or entry2.pane ~= state.pane or not agent_state_current(state) then
			return
		end
		-- Already taken: preparation may still be running under a consumed
		-- loading entry. Do not toast "expired before it was taken".
		local loading = loading_entries[id]
		if loading ~= nil and loading.consumed then
			return
		end
		release_pending_launch(id)
		cx:toast("error", "Agent launch expired", "The launch request expired before it was taken.")
		cx:render()
	end)
end

-- A partial scan can still provide candidates that Git validates, but a
-- missing hit is never evidence about the contents of a remembered path.
local function search_disk(state: any, spec: AgentTarget, op: CheckoutOp, home: string, done: (string?, boolean) -> ())
	if home == "" then done(nil, false); return end
	local argv: { string } = { "find", home, "-maxdepth", "8", "(" }
	for i, name in CHECKOUT_PRUNE_NAMES do
		if i > 1 then table.insert(argv, "-o") end
		table.insert(argv, "-type")
		table.insert(argv, "d")
		table.insert(argv, "-name")
		table.insert(argv, name)
	end
	for _, arg in { ")", "-prune", "-o", "-type", "d", "-name", ".git", "-print0", "-prune" } do
		table.insert(argv, arg)
	end
	local opts = { cwd = tern.plugin.data, timeout_ms = CHECKOUT_SEARCH_TIMEOUT_MS }
	run_process(argv, opts, function(r)
		if not is_checkout_live(state, op) then return end
		local output = r.stdout or ""
		local complete = not r.timed_out and r.status == 0 and r.stderr == "" and #output < CHECKOUT_SEARCH_MAX_BYTES
		if #output > CHECKOUT_SEARCH_MAX_BYTES then output = string.sub(output, 1, CHECKOUT_SEARCH_MAX_BYTES) end
		local grep_argv = { "grep", "-F", "-l", "-e", spec.host .. "/" .. spec.project_path, "-e", spec.host .. ":" .. spec.project_path, "--" }
		local seen: { [string]: boolean } = {}
		local config_count = 0
		for entry in string.gmatch(output, "([^\0]+)%z") do
			local parent = string.match(entry, "^(.+)/%.git$")
			if parent and not seen[parent] then
				seen[parent] = true
				config_count += 1
				table.insert(grep_argv, parent .. "/.git/config")
			end
		end
		if config_count == 0 then done(nil, complete); return end
		run_process(grep_argv, opts, function(gr)
			if not is_checkout_live(state, op) then return end
			local listed = gr.stdout or ""
			complete = complete and not gr.timed_out and (gr.status == 0 or gr.status == 1)
				and gr.stderr == "" and #listed < CHECKOUT_SEARCH_MAX_BYTES
			if #listed > CHECKOUT_SEARCH_MAX_BYTES then listed = string.sub(listed, 1, CHECKOUT_SEARCH_MAX_BYTES) end
			local hits: { string } = {}
			for line in string.gmatch(listed, "([^\r\n]+)\r?\n") do
				local repo = string.match(line, "^(.+)/%.git/config$")
				if repo and seen[repo] then
					seen[repo] = nil
					table.insert(hits, repo)
				end
			end
			local cwd = state.cwd or ""
			table.sort(hits, function(a, b)
				local da, db = path_distance(a, cwd), path_distance(b, cwd)
				return if da ~= db then da < db else #a < #b
			end)
			local hit_idx = 0
			local function next_hit()
				if not is_checkout_live(state, op) then return end
				hit_idx += 1
				local hit = hits[hit_idx]
				if not hit then done(nil, complete); return end
				validate_checkout(hit, spec.host, spec.project_path, function(checkout, uncertain)
					if not is_checkout_live(state, op) then return end
					complete = complete and not uncertain
					if checkout and not managed_checkout.contains(home, checkout.root)
						and not managed_checkout.contains(home, checkout.common)
						and not legacy_identity(spec.host, spec.project_path, checkout) then
						done(checkout.root, complete)
					else
						next_hit()
					end
				end)
			end
			next_hit()
		end)
	end)
end

-- Watch the entire cancellable operation, not just the Git child. An
-- unreported exit or failed asynchronous check must not lock the pane.
local function clone_stage(state: any, cx: any, op: CheckoutOp, fail: (string) -> (), label: string, transfer: boolean?)
	local meter = op.meter or clone_progress.new()
	op.meter = meter
	clone_progress.stage(meter, label, transfer)
	local function tick()
		if not is_checkout_live(state, op) then return end
		local text, expired = clone_progress.display(meter)
		if expired then
			op.timer = nil
			if op.child then
				-- An exit callback, even a late one, is the only proof that
				-- Git has stopped writing to its private reservation.
				pcall(function() op.child:kill("kill") end)
			else
				discard_checkout_unit(op)
			end
			op.notice = if meter.transferring then "No progress for 10 min · Check connection and retry" else "Verification stalled · Check storage and retry"
			fail(if meter.transferring then "Clone stopped after 10 minutes without progress. Check the connection and retry."
				else "Checkout verification stopped responding. Check storage and retry.")
			return
		end
		op.timer = tern.timer(1000, tick)
		if state.clone_status ~= text then
			state.clone_status = text
			cx:render()
		end
	end
	cancel_timer(op.timer)
	tick()
end

local CLEANUP_INTERRUPTED = "Home checkout cleanup was interrupted. Save or export remaining work before manual recovery, or choose an existing local checkout."

local function clone_checkout(state: any, cx: any, spec: AgentTarget, op: CheckoutOp, home: string, finish: () -> (), fail: (string) -> ())
	if not is_checkout_live(state, op) then return end
	if not agent_target_allowed(spec) then
		fail("Blocked by TERN_GLAB_PIN_PROJECT or untrusted host.")
		return
	end
	local profile, perr = auth.get_profile(spec.host)
	if profile == nil then
		fail(perr or ("Host '" .. spec.host .. "' is not configured in glab."))
		return
	end
	local glab_bin = auth.glab_bin()
	if glab_bin == nil then
		fail("glab was not found. Run: glab auth login --hostname " .. spec.host)
		return
	end
	local previous = op.previous
	local home_error = "Could not write checkout storage in your home. Check space, quota or permissions, or choose an existing local checkout."
		.. (if previous then " The remembered checkout was kept." else "")
	local function live(): boolean
		return is_checkout_live(state, op)
	end
	local function may_publish(): boolean
		return live() and agent_target_allowed(spec)
			and (previous == nil or not is_checkout_approved(spec.host, spec.project_path, previous))
	end
	clone_stage(state, cx, op, fail, "Preparing checkout storage")
	set_checkout_status(cx, "working", "Preparing checkout storage…")
	managed_checkout.reserve(home, spec.host, spec.project_path, may_publish, function(unit, reason)
		if not live() then
			if unit then managed_checkout.discard(unit) end
			cleanup_checkout_op(op)
			return
		end
		if not unit then
			if reason == "cleanup_interrupted" then
				fail(CLEANUP_INTERRUPTED)
			elseif op.reuse_legacy and agent_target_allowed(spec) then
				op.reuse_legacy()
			else
				fail(if reason == "identity_unknown" then "Could not verify the home checkout cache. Choose an existing local checkout." else home_error)
			end
			return
		end
		op.unit = unit
		local dest = managed_checkout.repo_path(unit)
		local url = "https://" .. spec.host .. "/" .. spec.project_path .. ".git"
		local helper = "!" .. glab_bin .. " auth git-credential"
		-- Scope the helper to the original trusted HTTPS host. Rewrites
		-- and redirects must not receive its credential.
		local args = {
			"clone", "--progress", "--no-local", "--no-hardlinks",
			"--config", "http.followRedirects=false",
			"--config", "credential.helper=",
			"--config", "credential.https://" .. spec.host .. ".helper=" .. helper,
		}
		set_checkout_status(cx, "working", "Cloning " .. spec.project_path .. " on " .. spec.host .. "…")
		cx:toast("info", "Cloning " .. spec.project_path, if previous
			then "Cloning into the home cache and keeping the previous checkout in place."
			else "No local checkout was chosen. Cloning into the home cache.")
		local meter = op.meter :: clone_progress.Meter
		local function clone_failed(status: number?)
			discard_checkout_unit(op)
			local kind = meter.failure
			if status == -1 then
				op.notice = "Clone interrupted · Retry"
				fail("Git was interrupted before the checkout finished. Check the connection and retry.")
			elseif kind == "disk" then
				op.notice = "Clone write failed · Check space and permissions"
				if op.reuse_legacy then op.reuse_legacy() else fail(home_error) end
			elseif kind == "auth" then
				op.notice = "Authentication failed · Sign in with glab"
				fail("Authentication failed for " .. spec.host .. ". Run: glab auth login --hostname " .. spec.host)
			elseif kind == "missing" then
				op.notice = "Project not found · Check access"
				fail("Project " .. spec.project_path .. " was not found on " .. spec.host .. ".")
			elseif kind == "transport" then
				op.notice = "Transfer interrupted · Check connection and retry"
				fail("Clone connection interrupted. Check the network and retry.")
			elseif kind then
				op.notice = "Clone: " .. kind .. " · Check GitLab and retry"
				fail("Clone failed (" .. kind .. "). Check GitLab access and retry.")
			else
				op.notice = "Clone failed · Check access and retry"
				fail("Clone failed for " .. spec.project_path .. " on " .. spec.host .. ".")
			end
		end
		local function guarded(fn: (...any) -> ())
			return function(...: any)
				if not live() then cleanup_checkout_op(op); return end
				if not pcall(fn, ...) then
					discard_checkout_unit(op)
					fail("Could not finish the checkout. Check storage and retry.")
				end
			end
		end
		local registered = guarded(function(saved, why)
			if not saved then
				discard_checkout_unit(op)
				if why == "cleanup_interrupted" then
					fail(CLEANUP_INTERRUPTED)
				elseif why == "legacy_changed" then
					if op.reuse_legacy then op.reuse_legacy()
					else fail("Could not verify the previous checkout. It was kept; choose an existing local checkout and retry.") end
				else
					fail("Could not register the home checkout. The previous checkout was not changed.")
				end
				return
			end
			op.unit = nil
			launch_agent(state, cx, spec, dest, "managed", dest, unit)
			cx:toast("info", "Managed checkout cache", if previous
				then "The previous checkout was kept. Save any work you want to keep."
				else "Inactive cached checkouts may be removed. Save any work you want to keep.")
			finish()
		end)
		local direct_origin = false
		local verified = guarded(function(checkout)
			if not checkout or checkout.root ~= dest or checkout.common ~= dest .. "/.git" or not may_publish()
				or tern.fs.exists(dest .. "/.git/objects/info/alternates") then
				discard_checkout_unit(op)
				fail("Could not verify the cloned checkout. The previous checkout was not changed.")
				return
			end
			clone_stage(state, cx, op, fail, if previous then "Rechecking previous checkout" else "Registering checkout")
			if not direct_origin then
				managed_checkout.register(unit, previous, registered)
				return
			end
			checkout_disposal.capture_clone(unit, guarded(function(snapshot, gitIdentity)
				managed_checkout.register(unit, previous, registered, snapshot, gitIdentity)
			end))
		end)
		local exited = guarded(function(status)
			clone_progress.feed(meter, "\n")
			if status ~= 0 then clone_failed(status); return end
			clone_stage(state, cx, op, fail, "Verifying checkout")
			validate_checkout(dest, spec.host, spec.project_path, verified)
		end)
		local function start(borrow: boolean)
			if not live() then cleanup_checkout_op(op); return end
			if not may_publish() then discard_checkout_unit(op); fail("The checkout target changed. Please retry."); return end
			if borrow and previous then
				table.insert(args, "--reference-if-able")
				table.insert(args, previous)
				table.insert(args, "--dissociate")
			end
			table.insert(args, url)
			table.insert(args, dest)
			clone_stage(state, cx, op, fail, if borrow then "Cloning with local objects" else "Connecting to GitLab", true)
			local argv = if direct_origin then git_argv.trusted_argv else git_argv.argv
			local ok, child = pcall(tern.process.spawn, argv(AGENT_GIT_BINS[1], args), {
				cwd = tern.plugin.data,
				env = { GIT_TERMINAL_PROMPT = "0", GIT_ASKPASS = "", SSH_ASKPASS = "", GIT_NO_LAZY_FETCH = "1", LC_ALL = "C" },
				split = "chunks",
				stderr = function(data)
					if live() then clone_progress.feed(meter, data) end
				end,
				exit = function(result)
					op.child = nil
					exited(result.status)
				end,
			})
			if not ok then clone_failed(nil); return end
			op.child = child
			pcall(function() child:close_stdin() end)
		end
		checkout_disposal.before_clone(guarded(function(bound)
			direct_origin = bound
			if bound and previous and op.borrow_legacy then
				temporary_checkout.can_lend(previous, url, guarded(start))
			else
				start(false)
			end
		end))
	end)
end

local function find_checkout(state: any, cx: any, spec: AgentTarget)
	if not agent_target_allowed(spec) then
		state.agent_pending = false
		cx:toast("error", "Could not start agent", "The GitLab target is not trusted or is blocked by the project pin.")
		return
	end
	local host, project = spec.host, spec.project_path
	local home = managed_checkout.home_path(trim_env("HOME")) or ""
	if home ~= "" and not tern.fs.exists(home) then home = "" end
	local op: CheckoutOp = { host = state.host, cancelled = false, done = false }
	local entry = running[state.pane]
	if entry ~= nil then entry.checkout_op = op end
	active_ops[op] = true
	local function live(): boolean
		return is_checkout_live(state, op)
	end
	local function finish()
		if op.done then return end
		op.done = true
		cancel_timer(op.timer)
		op.timer = nil
		active_ops[op] = nil
		if entry == nil or entry.checkout_op ~= op then return end
		entry.checkout_op = nil
		state.clone_status = nil
		if agent_state_current(state) then
			clear_checkout_status(cx)
			cx:render()
		end
	end
	local function fail(msg: string)
		if not live() then return end
		state.agent_pending = false
		if op.meter then
			state.clone_notice = {
				text = op.notice or "Checkout unavailable · Check storage and retry",
				host = state.host, context = state.context,
			}
		end
		finish()
		cx:toast("error", "Could not start agent", msg)
	end
	local function use(root: string, storage: CheckoutStorage?, cache_repo: string?, unit: managed_checkout.Unit?)
		launch_agent(state, cx, spec, root, storage, cache_repo, unit)
		finish()
	end
	local function use_legacy(root: string, selected: string?, discovery_complete: boolean?)
		local cwd = selected or root
		local function refuse()
			fail("The remembered checkout may contain local work. Free space or quota there, or choose an existing local checkout.")
		end
		local function reuse()
			if not selected and not discovery_complete then
				fail("Checkout discovery is incomplete. The remembered checkout was kept. Choose an existing local checkout and retry.")
				return
			end
			if spec.kind ~= "issue" then use(cwd, "legacy", root); return end
			temporary_checkout.check_cached(root, live, function(writable)
				if not live() then return end
				if not writable then refuse(); return end
				validate_checkout(cwd, host, project, function(current)
					if not live() then return end
					if current and current.root == cwd and legacy_identity(host, project, current) == root
						and (selected or managed_checkout.legacy_path(host, project) == root) then
						use(cwd, "legacy", root)
					else
						refuse()
					end
				end)
			end)
		end
		if selected or (spec.kind ~= "issue" and discovery_complete) or is_checkout_approved(host, project, root)
			or legacy_nonwrite_refusals[checkout_identity(host, project, root)] then reuse(); return end

		-- A small write in legacy storage says nothing about a full
		-- worktree. Prefer home on the first take if the legacy checkout
		-- is provably disposable, regardless of a prior error or restart.
		local url = "https://" .. host .. "/" .. project .. ".git"
		clone_stage(state, cx, op, fail, "Checking previous checkout")
		temporary_checkout.disposable(root, url, live, function(safe)
			if not live() then return end
			if managed_checkout.legacy_path(host, project) ~= root then refuse(); return end
			if not safe then reuse(); return end
			op.previous = root
			op.borrow_legacy = true
			if discovery_complete then op.reuse_legacy = reuse end
			clone_checkout(state, cx, spec, op, home, finish, fail)
		end)
	end
	local function confirm(root: string, source: string, done: () -> ())
		if source == "origin" or is_checkout_approved(host, project, root) then use(root); return end
		state.checkout_confirm = { op = op, spec = spec, root = root, finish = finish }
		local intent = state_mod.open_confirm_checkout(state, host, project, root, source)
		if not intent.handled then
			state.checkout_confirm = nil
			done()
			return
		end
		cx:render()
	end
	local cache_error = "Could not verify the remembered home checkout. Choose an existing local checkout or check the cache and retry."
	local discovery_uncertain = false
	local function use_managed(unit: managed_checkout.Unit)
		local repo = managed_checkout.repo_path(unit)
		validate_checkout(repo, host, project, function(checkout)
			if not live() then return end
			if checkout and checkout.root == repo and checkout.common == repo .. "/.git" then
				use(repo, "managed", repo, unit)
			else
				fail(cache_error)
			end
		end)
	end
	local function try_path(path: string, source: string, done: () -> ())
		if not live() then return end
		validate_checkout(path, host, project, function(checkout, uncertain)
			if not live() then return end
			if not checkout then
				discovery_uncertain = discovery_uncertain or uncertain
				done()
				return
			end
			local legacy = legacy_identity(host, project, checkout)
			if source ~= "origin" then
				if legacy or managed_checkout.contains(home, path) or managed_checkout.contains(home, checkout.root)
					or managed_checkout.contains(home, checkout.common) then done(); return end
			elseif legacy then
				use_legacy(legacy, checkout.root)
				return
			else
				local repo = managed_checkout.repo_from_common(home, checkout.common)
				if repo then
					managed_checkout.lookup(host, project, function(unit, reason)
						if not live() then return end
						if unit and managed_checkout.repo_path(unit) == repo then
							use(checkout.root, "managed", repo, unit)
						else
							fail(if reason == "cleanup_interrupted" then CLEANUP_INTERRUPTED else cache_error)
						end
					end)
					return
				end
				-- A quarantined repo can still pass ordinary Git remote
				-- validation. Reject reserved storage, not ordinary explicit
				-- checkouts under the broader discovery exclusion.
				if managed_checkout.contains_reserved(home, checkout.root)
					or managed_checkout.contains_reserved(home, checkout.common) then
					fail(CLEANUP_INTERRUPTED)
					return
				end
			end
			confirm(checkout.root, source, done)
		end)
	end
	local function try_candidates(candidates: { string }, idx: number, source: string, done: () -> ())
		if not live() then return end
		if idx > #candidates then done(); return end
		try_path(candidates[idx], source, function()
			try_candidates(candidates, idx + 1, source, done)
		end)
	end
	local function try_cache(discovery_complete: boolean)
		managed_checkout.lookup(host, project, function(unit, reason)
			if not live() then return end
			if unit then use_managed(unit); return end
			if reason then fail(if reason == "cleanup_interrupted" then CLEANUP_INTERRUPTED else cache_error); return end
			local remembered = managed_checkout.legacy_path(host, project)
			if remembered then
				validate_checkout(remembered, host, project, function(checkout)
					if not live() then return end
					if checkout and checkout.root == remembered then
						use_legacy(remembered, nil, discovery_complete)
						return
					end
					temporary_checkout.absent(remembered, live, function(missing)
						if not live() then return end
						if not missing then
							fail("Could not verify the remembered checkout. Choose an existing local checkout; the remembered path was kept.")
							return
						end
						op.previous = remembered
						clone_checkout(state, cx, spec, op, home, finish, fail)
					end)
				end)
			else
				clone_checkout(state, cx, spec, op, home, finish, fail)
			end
		end)
	end
	local function try_disk()
		if not live() then return end
		search_disk(state, spec, op, home, function(root, complete)
			complete = complete and not discovery_uncertain
			if not complete and home ~= "" then
				cx:toast("info", "Checkout discovery incomplete", "Part of the home directory could not be searched. You can choose an existing local checkout directly.")
			end
			if root then
				confirm(root, "disk search", function() try_cache(complete) end)
			else
				try_cache(complete)
			end
		end)
	end
	local function try_panes()
		if not live() then return end
		local candidates: { string } = {}
		local seen: { [string]: boolean } = {}
		local ok, panes = pcall(tern.pane.list)
		if ok and type(panes) == "table" then
			for _, p in panes do
				if type(p) == "table" and type(p.cwd) == "string" and p.cwd ~= "" and not seen[p.cwd] then
					seen[p.cwd] = true
					if p.cwd ~= state.cwd then table.insert(candidates, p.cwd) end
				end
			end
		end
		try_candidates(candidates, 1, "other pane", try_disk)
	end
	local function try_recents()
		if not live() then return end
		if trim_env("TERN_GLAB_DISABLE_RECENTS") == "1" then try_panes(); return end
		local candidates: { string } = {}
		for _, r in state.recent_repos do
			if r.host == host and r.project_path == project and type(r.local_path) == "string" and r.local_path ~= "" then
				table.insert(candidates, r.local_path)
			end
		end
		try_candidates(candidates, 1, "recent repo", try_panes)
	end
	if type(state.cwd) == "string" and state.cwd ~= "" then
		try_path(state.cwd, "origin", try_recents)
	else
		try_recents()
	end
end

local last_published: { [number]: string? } = {}

local function load_panels_kv(): { [string]: any }
	local ok, v = pcall(tern.kv.get, "panels")
	if ok and type(v) == "table" then
		return v
	end
	return {}
end

-- Write or clear one pane in `panels`. Cache updates only after a successful
-- kv.set so failed writes retry. When the pane has nothing to store (or is
-- already absent), drop any stale last_published entry without a write.
local function set_panel_kv(pane_id: number, entry: any?, encoded: string?)
	local key = tostring(pane_id)
	local panels = load_panels_kv()
	if entry == nil then
		if panels[key] == nil then
			last_published[pane_id] = nil
			return
		end
		panels[key] = nil
	else
		panels[key] = entry
	end
	local ok_set = pcall(tern.kv.set, "panels", panels)
	if ok_set then
		last_published[pane_id] = encoded
	end
end

publish_panel = function(state: any)
	if state.stopped then
		return
	end
	-- Publish only for a trusted host: an untrusted or invalid host
	-- must not leak panel context to the skill/agent.
	if type(state.host) ~= "string" or auth.get_profile(state.host) == nil then
		set_panel_kv(state.pane, nil, nil)
		return
	end
	local entry = state_mod.panel_entry(state)
	local encoded = if entry ~= nil then tern.json.encode(entry) else nil
	if last_published[state.pane] == encoded then
		return
	end
	set_panel_kv(state.pane, entry, encoded)
end

local function remove_panel(pane_id: number)
	set_panel_kv(pane_id, nil, nil)
end

-- Detach the pane before cancelling. A running clone cleans its own root
-- on exit; during either read-only safety check it can be removed now.
local function cancel_pane_checkout(state: any, cx: any, host_change: boolean)
	local entry = running[state.pane]
	if not entry then return end
	local op = entry.checkout_op
	if not op or op.cancelled or op.done or (not host_change and not op.meter) then
		return
	end
	entry.checkout_op = nil
	state.clone_status = nil
	state.checkout_confirm = nil
	state.agent_pending = false
	cancel_checkout_op(op)
	clear_checkout_status(cx)
	cx:render()
end

local function execute_intent(state: any, cx: any, intent: state_mod.Intent)
	if intent.focus_node ~= nil then
		apply_focus(cx, intent.focus_node)
	end
	if intent.copy ~= nil then
		cx:copy(intent.copy.text)
		cx:toast("success", intent.copy.label)
	end
	if intent.open_browser ~= nil then
		cx:open(intent.open_browser .. BROWSER_BYPASS_SUFFIX)
	end
	if intent.toast ~= nil then
		cx:toast(intent.toast.level, intent.toast.text, intent.toast.sub)
	end
	if intent.save_prefs_kv then
		save_kv_prefs(state, intent.switch_host ~= nil and intent.switch_host.save_default)
		arm_refresh_timer(state, cx)
	end
	if intent.switch_host ~= nil then
		local profile, perr = auth.get_profile(intent.switch_host.host)
		if profile == nil then
			cx:toast("error", "Untrusted host", perr)
		else
			if state.host ~= profile.host then
				cancel_pane_checkout(state, cx, true)
			end
			state.host = profile.host
			state.user = nil
			state.server_version = nil
			state.auth_source = auth.cached_source(profile.host)
			state.context = { kind = "global", path = nil, project_id = nil }
			state.scope_filter = "created_by_me"
			state.page_mode = "list"
			state.detail = nil
			state.pipeline_detail = nil
			state.issue_detail = nil
			state.page = 1
			state.mrs = {}
			state.selected_mr_key = nil
			state.repo_pipelines.page = 1
			state.repo_pipelines.items = {}
			state.repo_pipelines.selected_id = nil
			state.issues.page = 1
			state.issues.items = {}
			state.issues.selected_key = nil
			state_mod.reset_mr_context_state(state)
			if type(state.issues) == "table" then
				state.issues.labels_filter = {}
				state.issues.labels_excluded = {}
				state.issues.available_labels = {}
				state.issues.sort = { col = "updated", dir = "desc" }
				state.issues.server_sort = { col = "updated", dir = "desc" }
			end
			fetch_user(state, cx)
			fetch_version(state, cx)
			fetch_active_list(state, cx)
		end
	end
	if intent.fetch_active_list then
		fetch_active_list(state, cx)
	end
	if intent.fetch_list then
		fetch_list(state, cx)
	end
	if intent.fetch_detail then
		fetch_detail(state, cx)
	end
	if intent.fetch_section ~= nil then
		fetch_section(state, cx, intent.fetch_section)
	end
	if intent.fetch_pipe_list then
		fetch_repo_pipelines(state, cx)
	end
	if intent.fetch_pipe_detail then
		fetch_pipeline_detail(state, cx)
	end
	if intent.fetch_issue_list then
		fetch_issues(state, cx)
	end
	if intent.fetch_labels then
		if state.view_section == "issues" or (state.overlay ~= nil and state.overlay.kind == "issue_labels") then
			fetch_issue_labels(state, cx)
		else
			fetch_mr_labels(state, cx)
		end
	end
	if intent.fetch_issue_detail then
		fetch_issue_detail(state, cx)
	end
	if intent.fetch_job_log ~= nil then
		fetch_job_log(state, cx, intent.fetch_job_log)
	end
	if intent.switcher_search ~= nil then
		schedule_switcher_search(state, cx, intent.switcher_search)
	end
	if intent.cancel_clone then
		cancel_pane_checkout(state, cx, false)
	end
	if intent.agent_launch ~= nil then
		if state.agent_pending then
			return
		end
		state.clone_notice = nil
		if not agent_target_allowed(intent.agent_launch) then
			cx:toast("error", "Could not start agent", "The GitLab target is not trusted or is blocked by the project pin.")
			return
		end
		state.agent_pending = true
		local ok_launch = pcall(find_checkout, state, cx, intent.agent_launch)
		if not ok_launch then
			cancel_pane_checkout(state, cx, true)
			state.agent_pending = false
			cx:toast("error", "Could not start agent", "Could not prepare the checkout. Choose an existing local checkout and retry.")
			cx:render()
		end
	end
	-- Checkout confirmation: the overlay was shown by find_checkout and
	-- the pending op/spec/root are kept on state.checkout_confirm. A
	-- confirm launches the agent; a dismissal (overlay cleared without
	-- a confirm intent) aborts the pending op instead of launching.
	local pending_confirm = if type(state.checkout_confirm) == "table" then state.checkout_confirm else nil
	if intent.confirm_checkout ~= nil then
		if pending_confirm ~= nil and type(pending_confirm.op) == "table" and type(pending_confirm.spec) == "table"
			and type(pending_confirm.root) == "string" and pending_confirm.root ~= ""
			and is_checkout_live(state, pending_confirm.op)
			and agent_target_allowed(pending_confirm.spec)
		then
			approve_checkout(pending_confirm.spec.host, pending_confirm.spec.project_path, pending_confirm.root)
			state.checkout_confirm = nil
			state_mod.clear_checkout_confirm(state)
			launch_agent(state, cx, pending_confirm.spec, pending_confirm.root)
			if type(pending_confirm.finish) == "function" then
				pending_confirm.finish()
			end
			cx:render()
		else
			state.checkout_confirm = nil
			state_mod.clear_checkout_confirm(state)
			if pending_confirm ~= nil and type(pending_confirm.op) == "table" then
				cancel_checkout_op(pending_confirm.op)
			end
			state.agent_pending = false
			cx:toast("error", "Could not use checkout", "The checkout target is not trusted or is blocked by the project pin.")
			cx:render()
		end
	elseif pending_confirm ~= nil and state.overlay == nil then
		state.checkout_confirm = nil
		cancel_checkout_op(pending_confirm.op)
		state.agent_pending = false
		if type(pending_confirm.finish) == "function" then
			pending_confirm.finish()
		end
		cx:render()
	end
	if intent.mutate ~= nil then
		execute_mutation(state, cx, intent.mutate)
	end
end

local function parse_launch_args(args: { string }?): { host: string, project_path: string?, iid: number?, tab: string?, kind: string }?
	if type(args) ~= "table" or #args == 0 then
		return nil
	end
	if #args == 1 and type(args[1]) == "string" then
		local parsed_url = url.parse_gitlab_url(args[1])
		if parsed_url ~= nil then
			return {
				host = parsed_url.host,
				project_path = parsed_url.project_path,
				iid = parsed_url.iid,
				tab = parsed_url.tab,
				kind = parsed_url.kind,
			}
		end
		return { host = args[1], kind = "mr" }
	end
	local h = if type(args[1]) == "string" then args[1] else nil
	local p = if type(args[2]) == "string" and args[2] ~= "" then args[2] else nil
	local iid = if type(args[3]) == "string" then tonumber(args[3]) else nil
	local tab = if type(args[4]) == "string" and args[4] ~= "" then args[4] else nil
	local kind = if type(args[5]) == "string" and args[5] ~= "" then args[5] else "mr"
	if h == nil then
		return nil
	end
	return { host = h, project_path = p, iid = iid, tab = tab, kind = kind }
end

-- Idempotent pane teardown: stop the GitLab block (so publish_panel cannot
-- rewrite kv), drop panels[pane], and cancel launches tied to this pane.
-- Safe from gitlab unmount and pane_exited (second call is a cheap no-op).
local function cleanup_pane(pane_id: number)
	for id, watch in pairs(board_mailboxes) do
		if watch.pane == pane_id then
			stop_board_mailbox(id)
		end
	end
	-- Stop callbacks and in-flight checkout before clearing kv so a late
	-- publish_panel cannot restore a stale panels entry.
	retire(pane_id)
	remove_panel(pane_id)
	-- Loading / pending: only allocate when this pane still owns any.
	local to_cancel: { LoadingEntry }? = nil
	for _, entry in pairs(loading_entries) do
		if entry.pane == pane_id or entry.origin_pane == pane_id then
			if to_cancel == nil then
				to_cancel = {}
			end
			table.insert(to_cancel, entry)
		end
	end
	if to_cancel ~= nil then
		for _, entry in ipairs(to_cancel) do
			loading_cancel(entry, entry.origin_pane == pane_id)
		end
	end
	clear_launch_mark_cleanup_for_pane(pane_id)
	for id, entry in pending_launches do
		if entry.pane == pane_id then
			local handle = agent_launch_options_in_flight[id]
			if handle ~= nil then
				agent_launch_options_in_flight[id] = nil
				pcall(function()
					handle.cancel()
				end)
			end
			pending_launches[id] = nil
			launch_mark_cleanup[id] = nil
		end
	end
end

tern.block.define("gitlab", {
	font = "sans",
	features = { "edit", "undo" },

	init = function(cx, args, saved)
		retire(cx.pane)
		auth.refresh_profiles()

		local kv_prefs = load_kv_prefs()
		local default_h = auth.default_host(kv_prefs.default_host)
		local state = state_mod.new_state(cx.pane, cx.cwd, default_h, kv_prefs)
		state.trusted_hosts = auth.list_trusted_hosts()
		local recents = auth.load_glab_tui_recents()
		state.recent_repos = recents.repos
		state.recent_groups = recents.groups
		state.kv_recents = load_kv_recents()

		running[cx.pane] = {
			state = state,
			cx = cx,
			refresh_timer = nil,
			search_timer = nil,
		}

		local launch = parse_launch_args(args)
		local pin_proj = auth.pin_project()
		local pin_id = auth.pin_project_id()

		-- Precedence: 1) saved (reload/restart) -> 2) args -> 3) pin -> 4) cwd git repo -> 5) global fallback
		if type(saved) == "table" and saved.host ~= nil then
			if type(saved.diff_mode) == "string" then
				state.diff_mode = saved.diff_mode
			end
			if type(saved.diff_wrap) == "boolean" then
				state.diff_wrap = saved.diff_wrap
			end
			if type(saved.show_system_notes) == "boolean" then
				state.show_system_notes_default = saved.show_system_notes
			end
			if type(saved.refresh_secs) == "number" then
				state.refresh_secs = saved.refresh_secs
			end
			if saved.view_section == "mrs" or saved.view_section == "pipelines" or saved.view_section == "issues" then
				state.view_section = saved.view_section
			end
			if type(saved.state_filter) == "string" then
				state.state_filter = saved.state_filter
			end
			if type(saved.scope_filter) == "string" then
				state.scope_filter = saved.scope_filter
			end
			if type(saved.search_submitted) == "string" then
				state.search_submitted = saved.search_submitted
				state.search = state_mod.new_field(saved.search_submitted)
			end
			if type(saved.sort) == "table" and type(saved.sort.col) == "string" then
				state.sort = { col = saved.sort.col, dir = if saved.sort.dir == "asc" then "asc" else "desc" }
			end
			if type(saved.page) == "number" and saved.page >= 1 then
				state.page = math.floor(saved.page)
			end
			if type(saved.context) == "table" and type(saved.context.kind) == "string" then
				state.context = {
					kind = saved.context.kind,
					path = saved.context.path,
					project_id = saved.context.project_id,
				}
			end

			local profile, perr = auth.get_profile(saved.host)
			if profile == nil then
				state.host = tostring(saved.host)
				state.list_error = perr
				return state
			end
			state.host = profile.host
			state.auth_source = auth.cached_source(profile.host)

			if pin_proj ~= nil or pin_id ~= nil then
				state.context = { kind = "project", path = pin_proj, project_id = pin_id }
			end

			fetch_user(state, cx)
			fetch_version(state, cx)

			if type(saved.open_mr) == "table" and saved.open_mr.iid ~= nil and saved.open_mr.project_path ~= nil then
				local mr_host = saved.open_mr.host or profile.host
				local mr_prof, mr_perr = auth.get_profile(mr_host)
				state.view_section = "mrs"
				state.page_mode = "mr_detail"
				state.detail = state_mod.new_detail(
					if mr_prof ~= nil then mr_prof.host else tostring(mr_host),
					tostring(saved.open_mr.project_path),
					tonumber(saved.open_mr.iid) or 0,
					saved.open_mr.project_id,
					saved.open_mr.tab
				)
				state.detail.show_system_notes = state.show_system_notes_default
				if mr_prof == nil then
					state.detail.mr.status = "error"
					state.detail.mr.error = mr_perr
				elseif not auth.is_project_allowed(state.detail.project_path, state.detail.project_id) then
					state.detail.mr.status = "error"
					state.detail.mr.error = "Blocked by TERN_GLAB_PIN_PROJECT."
				else
					fetch_detail(state, cx)
				end
			elseif
				type(saved.open_pipeline) == "table"
				and saved.open_pipeline.pipeline_id ~= nil
				and saved.open_pipeline.project_path ~= nil
			then
				local p_host = saved.open_pipeline.host or profile.host
				local p_prof, p_perr = auth.get_profile(p_host)
				state.view_section = "pipelines"
				state.page_mode = "pipeline_detail"
				state.pipeline_detail = state_mod.new_pipeline_detail(
					if p_prof ~= nil then p_prof.host else tostring(p_host),
					tostring(saved.open_pipeline.project_path),
					tonumber(saved.open_pipeline.pipeline_id) or 0,
					saved.open_pipeline.project_id
				)
				if p_prof == nil then
					state.pipeline_detail.pipeline.status = "error"
					state.pipeline_detail.pipeline.error = p_perr
				elseif not auth.is_project_allowed(state.pipeline_detail.project_path, state.pipeline_detail.project_id) then
					state.pipeline_detail.pipeline.status = "error"
					state.pipeline_detail.pipeline.error = "Blocked by TERN_GLAB_PIN_PROJECT."
				else
					fetch_pipeline_detail(state, cx)
				end
			elseif
				type(saved.open_issue) == "table"
				and saved.open_issue.iid ~= nil
				and saved.open_issue.project_path ~= nil
			then
				local i_host = saved.open_issue.host or profile.host
				local i_prof, i_perr = auth.get_profile(i_host)
				state.view_section = "issues"
				state.page_mode = "issue_detail"
				state.issue_detail = state_mod.new_issue_detail(
					if i_prof ~= nil then i_prof.host else tostring(i_host),
					tostring(saved.open_issue.project_path),
					tonumber(saved.open_issue.iid) or 0,
					saved.open_issue.project_id
				)
				state.issue_detail.show_system_notes = state.show_system_notes_default
				if i_prof == nil then
					state.issue_detail.issue.status = "error"
					state.issue_detail.issue.error = i_perr
				elseif not auth.is_project_allowed(state.issue_detail.project_path, state.issue_detail.project_id) then
					state.issue_detail.issue.status = "error"
					state.issue_detail.issue.error = "Blocked by TERN_GLAB_PIN_PROJECT."
				else
					fetch_issue_detail(state, cx)
				end
			else
				fetch_active_list(state, cx)
			end
			arm_refresh_timer(state, cx)
			return state
		end

		if launch ~= nil then
			local profile, perr = auth.get_profile(launch.host)
			if profile == nil then
				-- Untrusted host: ZERO network calls, immediate clear configuration guidance.
				state.host = launch.host
				if launch.project_path ~= nil and launch.iid ~= nil then
					if launch.kind == "issue" then
						state.view_section = "issues"
						state.page_mode = "issue_detail"
						state.issue_detail = state_mod.new_issue_detail(launch.host, launch.project_path, launch.iid, nil)
						state.issue_detail.issue.status = "error"
						state.issue_detail.issue.error = perr
					elseif launch.kind == "pipeline" or launch.kind == "job" then
						state.view_section = "pipelines"
						state.page_mode = "pipeline_detail"
						state.pipeline_detail = state_mod.new_pipeline_detail(launch.host, launch.project_path, launch.iid, nil)
						state.pipeline_detail.pipeline.status = "error"
						state.pipeline_detail.pipeline.error = perr
					else
						state.view_section = "mrs"
						state.page_mode = "mr_detail"
						state.detail = state_mod.new_detail(launch.host, launch.project_path, launch.iid, nil, "overview")
						state.detail.mr.status = "error"
						state.detail.mr.error = perr
					end
				else
					state.list_loading = false
					state.list_error = perr
				end
				return state
			end
			state.host = profile.host
			state.auth_source = auth.cached_source(profile.host)
			if launch.project_path ~= nil then
				-- Pin by path is checked now; a pin by project_id alone
				-- is enforced by gitlab.request and by the detail
				-- gates once the response carries the project_id.
				if not auth.is_project_allowed(launch.project_path, nil) then
					state.list_error = "Blocked by TERN_GLAB_PIN_PROJECT."
					return state
				end
				state.context = { kind = "project", path = launch.project_path, project_id = nil }
				state.scope_filter = "all"
			end
			fetch_user(state, cx)
			fetch_version(state, cx)
			if launch.project_path ~= nil and launch.iid ~= nil then
				if launch.kind == "issue" then
					state.view_section = "issues"
					state.page_mode = "issue_detail"
					state.issue_detail = state_mod.new_issue_detail(profile.host, launch.project_path, launch.iid, nil)
					state.issue_detail.show_system_notes = state.show_system_notes_default
					fetch_issue_detail(state, cx)
				elseif launch.kind == "pipeline" then
					state.view_section = "pipelines"
					state.page_mode = "pipeline_detail"
					state.pipeline_detail = state_mod.new_pipeline_detail(profile.host, launch.project_path, launch.iid, nil)
					fetch_pipeline_detail(state, cx)
				elseif launch.kind == "job" then
					open_job_link(state, cx, profile.host, launch.project_path, launch.iid)
				else
					state.view_section = "mrs"
					state.page_mode = "mr_detail"
					state.detail = state_mod.new_detail(profile.host, launch.project_path, launch.iid, nil, launch.tab or "overview")
					state.detail.show_system_notes = state.show_system_notes_default
					fetch_detail(state, cx)
				end
			else
				fetch_active_list(state, cx)
			end
			arm_refresh_timer(state, cx)
			return state
		end

		if pin_proj ~= nil or pin_id ~= nil then
			-- Pin by path and/or id: with only an id, the context is
			-- project-scoped by id and the first list resolves the
			-- path from the returned items (fetch_list records it).
			state.context = { kind = "project", path = pin_proj, project_id = pin_id }
			state.scope_filter = "all"
			if state.host ~= nil then
				fetch_user(state, cx)
				fetch_version(state, cx)
				fetch_list(state, cx)
			else
				state.list_error = "No configured glab host found. Run: glab auth login --hostname <host>"
			end
			arm_refresh_timer(state, cx)
			return state
		end

		-- Detect git repo from cwd BEFORE issuing first list_mrs.
		state.list_loading = true
		local detect_req = state_mod.next_req_id(state)
		state.list_req_id = detect_req
		auth.detect_cwd_repo(cx.cwd, function(detected)
			if not is_current(state, nil, "list_req_id", detect_req, nil) then
				return
			end
			if detected ~= nil then
				if state.host ~= detected.host then
					cancel_pane_checkout(state, cx, true)
				end
				state.host = detected.host
				state.context = { kind = "project", path = detected.project_path, project_id = nil }
				state.scope_filter = "all"
			else
				state.context = { kind = "global", path = nil, project_id = nil }
				state.scope_filter = "created_by_me"
			end
			if state.host ~= nil then
				state.auth_source = auth.cached_source(state.host)
				fetch_user(state, cx)
				fetch_version(state, cx)
				fetch_list(state, cx)
			else
				state.list_loading = false
				state.list_error = "No configured glab host found. Run: glab auth login --hostname <host>"
				cx:render()
			end
			arm_refresh_timer(state, cx)
		end)

		return state
	end,

	view = function(state, cx)
		-- Single publication point: view runs after every key, event, and
		-- async callback, so pure selection changes (j/k) publish too.
		publish_panel(state)
		local notice = state.clone_notice
		if notice and (notice.host ~= state.host or notice.context ~= state.context) then state.clone_notice = nil end
		local v: { main: any, dock: any }
		if state.page_mode == "mr_detail" and state.detail ~= nil then
			v = view_detail.render(state, cx)
		elseif state.page_mode == "pipeline_detail" and state.pipeline_detail ~= nil then
			v = view_pipelines.render_detail(state, cx)
		elseif state.page_mode == "issue_detail" and state.issue_detail ~= nil then
			v = view_issues.render_detail(state, cx)
		elseif state.view_section == "pipelines" then
			v = view_pipelines.render_list(state, cx)
		elseif state.view_section == "issues" then
			v = view_issues.render_list(state, cx)
		else
			v = view_list.render(state, cx)
		end
		-- Keep cancellation available if the user navigates mid-transfer.
		if (state.clone_status or state.clone_notice) and (state.view_section == "pipelines"
			or (state.page_mode == "mr_detail" and state.detail.mr.status ~= "ok")
			or (state.page_mode == "issue_detail" and state.issue_detail.issue.status ~= "ok")) then
			local dock = { v.dock }
			view_list.checkout_controls(state, dock, 1)
			v.dock = tern.ui.col(dock)
		end
		local layer = view_overlays.render(state)
		return {
			main = v.main,
			dock = v.dock,
			layer = layer,
		}
	end,

	title = function(state)
		if state.page_mode == "mr_detail" and state.detail ~= nil then
			local d = state.detail
			if d.mr.status == "error" then
				return "!" .. tostring(d.iid) .. " · Error"
			elseif d.mr.status == "ok" and type(d.mr.data) == "table" then
				local full = "!" .. tostring(d.iid) .. " · " .. tostring(d.mr.data.title or "")
				if #full > 48 then
					return string.sub(full, 1, 47) .. "…"
				end
				return full
			end
			return "!" .. tostring(d.iid) .. " · Loading…"
		elseif state.page_mode == "pipeline_detail" and state.pipeline_detail ~= nil then
			local pd = state.pipeline_detail
			if pd.pipeline.status == "error" then
				return "#" .. tostring(pd.pipeline_id) .. " · Error"
			elseif pd.pipeline.status == "ok" then
				return "#" .. tostring(pd.pipeline_id) .. " · Pipeline"
			end
			return "#" .. tostring(pd.pipeline_id) .. " · Loading…"
		elseif state.page_mode == "issue_detail" and state.issue_detail ~= nil then
			local idet = state.issue_detail
			if idet.issue.status == "error" then
				return "#" .. tostring(idet.iid) .. " · Error"
			elseif idet.issue.status == "ok" and type(idet.issue.data) == "table" then
				local full = "#" .. tostring(idet.iid) .. " · " .. tostring(idet.issue.data.title or "")
				if #full > 48 then
					return string.sub(full, 1, 47) .. "…"
				end
				return full
			end
			return "#" .. tostring(idet.iid) .. " · Loading…"
		end
		local path = if state.context ~= nil and type(state.context.path) == "string" and state.context.path ~= ""
			then state.context.path
			else nil
		if state.view_section == "pipelines" then
			return if path ~= nil then ("Pipelines · " .. path) else "Pipelines"
		elseif state.view_section == "issues" then
			return if path ~= nil then ("Issues · " .. path) else "Issues · Mine"
		end
		return if path ~= nil then ("MRs · " .. path) else "MRs · Mine"
	end,

	key = function(state, key, cx)
		local intent = state_mod.handle_key(state, key)
		execute_intent(state, cx, intent)
		if intent.handled == false then
			return false
		end
		return true
	end,

	event = function(state, ev, cx)
		local intent = state_mod.handle_event(state, ev)
		execute_intent(state, cx, intent)
	end,

	save = function(state)
		return state_mod.serialize_saved(state)
	end,

	unmount = function(state, _cx)
		-- Skip if this pane already hosts a newer block instance; still
		-- clean up when we were retired early (running entry gone).
		local entry = running[state.pane]
		if entry == nil or entry.state == state then
			cleanup_pane(state.pane)
		end
	end,
})

local function agent_message(ev: any, data: any): any?
	if data.type == "loading_register" then
		local entry = loading_entries[data.id]
		if entry == nil or entry.closed then
			return { ok = false, error = "unknown" }
		end
		entry.pane = data.pane
		-- The block's own init registered itself; the host re-renders
		-- through the retained BlockCx captured there.
		loading_render(entry)
		return { ok = true }
	end
	if data.type == "loading_cancel" then
		local entry = loading_entries[data.id]
		if entry ~= nil then
			loading_cancel(entry)
		end
		return { ok = true }
	end
	if data.type == "agent_launch_options" then
		-- Pre-take model query: validate the pending entry exactly as
		-- the take does, without consuming it, reserving a loading
		-- block, or starting anything. Drafts never fetch a catalog.
		local entry, _origin, err = pre_take_entry(data)
		if entry == nil then
			return { ok = false, error = err }
		end
		if entry.mode == "draft" then
			return { ok = true, mode = "draft" }
		end
		if agent_launch_options_in_flight[data.id] ~= nil then
			return { ok = false, error = "catalog_in_flight" }
		end
		local exe = if type(data.omp_executable) == "string" then data.omp_executable else "omp"
		if not agent_models.is_valid_executable(exe) then
			return { ok = false, error = "invalid_executable" }
		end
		local replied = false
		local swarm_only = type(entry.iids) == "table" and state_mod.normalize_swarm_issue_iids(entry.iids) ~= nil
		local handle = agent_models.fetch_models(exe, function(models, catalog_error)
			replied = true
			agent_launch_options_in_flight[data.id] = nil
			local reply: any = { ok = true, mode = "work", models = tern.json.array(models) }
			if catalog_error ~= nil then
				reply.catalog_error = catalog_error
			end
			if swarm_only then
				reply.swarm_only = true
			end
			pcall(function()
				ev:reply(reply)
			end)
		end, state_mod.profile_from_command(data.agent_command))
		-- A synchronous failure (spawn raised, invalid executable)
		-- already replied; only track a handle that is still in
		-- flight, or the id would stay blocked forever.
		if not replied then
			agent_launch_options_in_flight[data.id] = handle
		end
		return nil
	end
	if data.type == "cancel_agent_launch" then
		-- Pre-take cancel (Esc in the picker): release the pending
		-- launch and any in-flight catalog query without consuming
		-- anything, so the next click starts cleanly. A cancel from
		-- a foreign pane is refused before any release, and a
		-- consumed launch is never cancelled: the take owns it.
		local entry, _origin, err = pre_take_entry(data)
		if entry == nil then
			if err == "unknown_or_expired" or err == "untrusted_or_pinned" then
				-- Expired, unknown, or now-untrusted: release whatever
				-- is left so a stale loading entry or flag cannot
				-- block the next launch. A foreign-pane cancel never
				-- reaches here with a live entry, so this cannot
				-- release a launch another pane still owns.
				release_pending_launch(data.id)
			end
			return { ok = false, error = err }
		end
		if entry.taking then
			return { ok = false, error = "already_taken" }
		end
		release_pending_launch(data.id)
		return { ok = true }
	end
	if data.type == "standalone_viewer_authorize" then
		return goal_viewer.standalone(ev)
	end
	if data.type == "goal_viewer_resume" then
		return goal_viewer.resume(ev, viewer_trusted)
	end
	if data.type == "goal_viewer_open" or data.type == "goal_viewer_close" or data.type == "goal_viewer_status" then
		return goal_viewer.request(ev, viewer_trusted)
	end
	if data.type == "agent_started" or data.type == "agent_start_failed" then
		managed_agent_event(ev)
	end
	if data.type == "agent_start_failed" then
		goal_viewer.agent_event(ev)
		-- Start failed after take: drop cleanup so a later agent_started cannot match.
		-- Require the origin pane so a foreign pane cannot disarm another launch.
		local rec = launch_mark_cleanup[data.id]
		if rec ~= nil and type(data.pane) == "number" and data.pane == rec.pane then
			launch_mark_cleanup[data.id] = nil
		end
		return { ok = true }
	end
	if data.type == "agent_started" then
		-- The CLI start and viewer authorization are independent. Observer
		-- failure must not invalidate a real launch or its board handoff.
		local reply = { ok = true, viewer = goal_viewer.agent_event(ev) }
		local rec = launch_mark_cleanup[data.id]
		if rec == nil or type(data.pane) ~= "number" or data.pane ~= rec.pane then
			-- Wrong or missing pane: leave record (real origin can still succeed once).
			return reply
		end
		launch_mark_cleanup[data.id] = nil
		local origin = running[rec.pane]
		if origin == nil or type(origin.state) ~= "table" then
			return reply
		end
		start_board_mailbox(data.id, rec, origin)
		local marks = if type(origin.state.issues) == "table" then origin.state.issues.marks else nil
		if marks ~= nil then
			issue_marks.remove_iids(marks, rec.host, rec.project_id, rec.iids)
			pcall(function()
				if origin.cx ~= nil then
					origin.cx:render()
				end
			end)
		end
		return reply
	end
	return nil
end

local function prepare_take(ev: any, data: any, entry: PendingAgentLaunch, origin: RunningEntry, loading: LoadingEntry?): any?
	local locale = if type(data.locale) == "string" then data.locale else nil
	if loading ~= nil and type(data.omp_agent) == "boolean" then
		loading.omp_agent = data.omp_agent
	end
	-- The executable comes only from the window's read of Tern's own
	-- agent_command setting, never from a GitLab link. Accept exactly
	-- `omp` or an absolute path whose basename is `omp`; anything else
	-- (a wrapper, a relative path, a different program) leaves the
	-- bare `omp` default in place.
	if loading ~= nil and type(data.omp_executable) == "string" then
		local exe = data.omp_executable
		if exe == "omp" or (string.sub(exe, 1, 1) == "/" and string.match(exe, "([^/]+)$") == "omp") then
			loading.omp_executable = exe
		end
	end
	-- Full agent command line (may include --profile); window-only source.
	if loading ~= nil and type(data.agent_command) == "string" and data.agent_command ~= "" then
		-- Keep argv boundaries, including a tab before --profile.
		local cmd = string.gsub(data.agent_command, "[%z\1-\31\127]", " ")
		if #cmd > 0 and #cmd <= 1024 then
			loading.omp_agent_command = cmd
		end
	end
	-- Execution mode enum from the window; anything else becomes default.
	if loading ~= nil then
		loading.exec_mode = state_mod.normalize_exec_mode(data.exec_mode)
		-- Carry multi iids from pending onto loading (re-validate).
		if type(entry.iids) == "table" then
			local norm = state_mod.normalize_swarm_issue_iids(entry.iids)
			if norm == nil then
				pending_launches[data.id] = nil
				loading.reply_ev = ev
				loading_finish_err(loading, { ok = false, error = "invalid_target" })
				return nil
			end
			loading.iids = norm
			loading.iid = norm[1]
			-- Multi-issue is always Swarm.
			loading.exec_mode = "swarm"
		end
	end
	-- Multi-issue: refuse non-omp and missing project_id before prep/fetch/wt/model.
	if type(entry.iids) == "table" and #entry.iids >= 2 then
		local omp = if loading ~= nil then loading.omp_agent == true else data.omp_agent == true
		if not omp then
			pending_launches[data.id] = nil
			origin.state.agent_pending = false
			if loading ~= nil then
				loading.reply_ev = ev
				loading_finish_err(loading, { ok = false, error = "swarm_needs_omp" })
				return nil
			end
			return { ok = false, error = "swarm_needs_omp" }
		end
		local pid = if loading ~= nil then loading.project_id else entry.project_id
		if type(pid) ~= "number" then
			pending_launches[data.id] = nil
			origin.state.agent_pending = false
			if loading ~= nil then
				loading.reply_ev = ev
				loading_finish_err(loading, { ok = false, error = "invalid_target" })
				return nil
			end
			return { ok = false, error = "invalid_target" }
		end
		if loading ~= nil then
			loading.project_id = pid
		end
	end
	if entry.mode == "draft" then
		local draft = state_mod.build_agent_draft(entry.kind, entry.host, entry.project_path, entry.iid)
		if draft == nil or not state_mod.is_safe_draft(draft) then
			pending_launches[data.id] = nil
			origin.state.agent_pending = false
			return { ok = false, error = "invalid_target" }
		end
		if entry.kind == "issue" and loading ~= nil then
			-- Issue drafts also run in the isolated worktree. Hold the
			-- take until it exists; a failure opens no agent. Drafts
			-- never generate project notes: only Work mode asks @smol.
			loading.reply_ev = ev
			prepare_issue_worktree(loading, entry.cwd, function(wt)
				pending_launches[data.id] = nil
				-- agent_pending cleared in loading_release_held after pace.
				loading_finish_ok(loading, { ok = true, mode = "draft", draft = draft, cwd = wt })
			end)
			return nil
		end
		if entry.kind == "issue" then
			-- An issue draft without a loading block cannot be held
			-- for the worktree, so it must not fall through to the
			-- main-checkout return below.
			pending_launches[data.id] = nil
			origin.state.agent_pending = false
			return worktree_failure(entry.iid, "loading_missing")
		end
		pending_launches[data.id] = nil
		origin.state.agent_pending = false
		-- MR draft with a loading block still waits for the paced stars.
		if loading ~= nil then
			loading.reply_ev = ev
			-- agent_pending cleared in loading_release_held after pace.
			loading_finish_ok(loading, { ok = true, mode = "draft", draft = draft, cwd = entry.cwd })
			return nil
		end
		return { ok = true, mode = "draft", draft = draft, cwd = entry.cwd }
	end
	if entry.mode ~= "work" then
		pending_launches[data.id] = nil
		origin.state.agent_pending = false
		return { ok = false, error = "invalid_target" }
	end
	-- Swarm take always needs a loading entry (constellation hold + version gate).
	local take_exec_mode = state_mod.normalize_exec_mode(if loading ~= nil then loading.exec_mode else data.exec_mode)
	if take_exec_mode == "swarm" and loading == nil then
		pending_launches[data.id] = nil
		origin.state.agent_pending = false
		return { ok = false, error = "swarm_requires_loading" }
	end
	-- Version gate before any prep / worktree / model when swarm.
	if take_exec_mode == "swarm" and loading ~= nil then
		loading.reply_ev = ev
		loading.viewer_origin = origin
		check_swarm_versions(loading.omp_executable, function(ok, err, detail)
			if not loading_alive(loading) then
				return
			end
			if not ok then
				pending_launches[data.id] = nil
				loading_finish_err(loading, { ok = false, error = err or "swarm_version", detail = detail })
				return
			end
			-- Preflight after version gate, before prep and first
			-- worktree. Multi only; ordinary draft/Work never reach it.
			if type(loading.iids) == "table" and #loading.iids >= 2 then
				run_swarm_preflight(loading, function(selection)
					if not loading_alive(loading) then
						return
					end
					if selection == nil or #selection.admitted == 0 then
						pending_launches[data.id] = nil
						loading_finish_err(loading, {
							ok = false,
							error = if selection == nil then "swarm_preflight_failed" else "swarm_no_eligible",
							detail = if selection ~= nil then swarm_preflight.exclusion_summary(selection.excluded, true) else nil,
						})
						return
					end
					if #selection.excluded > 0 and is_current(origin.state, loading.host, nil, nil, nil, nil) then
						pcall(function()
							origin.cx:toast("info", "Swarm preflight: excluded issues", swarm_preflight.exclusion_summary(selection.excluded))
						end)
					end
					local admitted = selection.admitted
					loading.swarm_eligible = selection.eligible
					loading.swarm_verify_only = selection.verify_only
					loading.swarm_triaged = #admitted < #loading.iids or #selection.verify_only > 0
					loading.iids = admitted
					loading.iid = admitted[1]
					run_agent_prep(loading, origin, entry.cwd, function()
						if not loading_alive(loading) then
							return
						end
						prepare_issue_worktree(loading, entry.cwd, function(wt)
							local prompt = build_work_prompt(loading, locale, entry.storage, loading.worktree, loading.notes)
							if prompt == nil then
								pending_launches[data.id] = nil
								loading_finish_err(loading, { ok = false, error = "invalid_target" })
								return
							end
							pending_launches[data.id] = nil
							loading_finish_ok(loading, { ok = true, mode = "work", prompt = prompt, cwd = wt })
						end)
					end)
				end)
				return
			end
			if not loading.omp_agent then
				pending_launches[data.id] = nil
				loading_finish_err(loading, { ok = false, error = "swarm_requires_omp" })
				return
			end
			if entry.kind == "issue" then
				run_agent_prep(loading, origin, entry.cwd, function()
					if not loading_alive(loading) then
						return
					end
					prepare_issue_worktree(loading, entry.cwd, function(wt)
						local worktree = loading.worktree
						if worktree == nil or worktree.path ~= wt or not shell_argv.is_safe_swarm_branch(worktree.branch)
							or not shell_argv.is_git_object_id(worktree.dev_sha) then
							pending_launches[data.id] = nil
							loading_finish_err(loading, { ok = false, error = "swarm_review_context" })
							return
						end
						loading.swarm_launch = { mode = "single-issue", iid = loading.iid, branch = worktree.branch, base = worktree.dev_sha }
						local prompt = build_work_prompt(loading, locale, entry.storage, worktree, loading.notes)
						if prompt == nil then
							pending_launches[data.id] = nil
							loading_finish_err(loading, { ok = false, error = "invalid_target" })
							return
						end
						pending_launches[data.id] = nil
						loading_finish_ok(loading, { ok = true, mode = "work", prompt = prompt, cwd = wt })
					end)
				end)
				return
			end
			if entry.kind == "mr" then
				local project_ref = if auth.pin_project() ~= nil and auth.pin_project_id() == nil
					then loading.project_path else loading.project_id or loading.project_path
				gitlab.get_mr(loading.host, project_ref, loading.iid, function(mr, err)
					if not loading_alive(loading) then
						return
					end
					local binding = if err == nil then state_mod.swarm_mr_launch(loading.iid, loading.project_id, loading.sha, mr) else nil
					if binding == nil then
						pending_launches[data.id] = nil
						loading_finish_err(loading, { ok = false, error = "swarm_review_context" })
						return
					end
					loading.swarm_launch = binding
					loading_render(loading)
					run_agent_prep(loading, origin, entry.cwd, function()
						if not loading_alive(loading) then
							return
						end
						generate_project_notes(loading, entry.cwd, function(notes)
							if not loading_alive(loading) then
								return
							end
							loading.notes = notes
							loading_mark_real(loading, "Project notes")
							loading_render(loading)
							local prompt = build_work_prompt(loading, locale, entry.storage, nil, loading.notes)
							if prompt == nil then
								pending_launches[data.id] = nil
								loading_finish_err(loading, { ok = false, error = "invalid_target" })
								return
							end
							pending_launches[data.id] = nil
							loading_finish_ok(loading, { ok = true, mode = "work", prompt = prompt, cwd = entry.cwd })
						end)
					end)
				end)
				return
			end
			pending_launches[data.id] = nil
			loading_finish_err(loading, { ok = false, error = "invalid_target" })
		end)
		return nil
	end
	if entry.kind == "issue" and loading ~= nil then
		-- Work mode: prep (branch/skills), worktree, then notes.
		loading.reply_ev = ev
		run_agent_prep(loading, origin, entry.cwd, function()
			if not loading_alive(loading) then
				return
			end
			prepare_issue_worktree(loading, entry.cwd, function(wt)
				local prompt = build_work_prompt(loading, locale, entry.storage, loading.worktree, loading.notes)
				if prompt == nil then
					pending_launches[data.id] = nil
					loading_finish_err(loading, { ok = false, error = "invalid_target" })
					return
				end
				pending_launches[data.id] = nil
				loading_finish_ok(loading, { ok = true, mode = "work", prompt = prompt, cwd = wt })
			end)
		end)
		return nil
	end
	if entry.kind == "issue" then
		-- An issue launch without a loading block cannot be held
		-- for the worktree, so it must not fall through to the
		-- main-checkout return below.
		pending_launches[data.id] = nil
		origin.state.agent_pending = false
		return worktree_failure(entry.iid, "loading_missing")
	end
	if entry.kind == "mr" and loading ~= nil and loading.omp_agent then
		-- MR work: skills prep + project notes; no worktree rename.
		loading.reply_ev = ev
		loading_render(loading)
		run_agent_prep(loading, origin, entry.cwd, function()
			if not loading_alive(loading) then
				return
			end
			generate_project_notes(loading, entry.cwd, function(notes)
				if not loading_alive(loading) then
					return
				end
				loading.notes = notes
				loading_mark_real(loading, "Project notes")
				loading_render(loading)
				local prompt = build_work_prompt(loading, locale, entry.storage, nil, loading.notes)
				if prompt == nil then
					pending_launches[data.id] = nil
					loading_finish_err(loading, { ok = false, error = "invalid_target" })
					return
				end
				pending_launches[data.id] = nil
				loading_finish_ok(loading, { ok = true, mode = "work", prompt = prompt, cwd = entry.cwd })
			end)
		end)
		return nil
	end
	local exec_mode = state_mod.normalize_exec_mode(if loading ~= nil then loading.exec_mode else data.exec_mode)
	-- Skills only for omp work launches that completed prep; never invent
	-- defaults for non-omp agents (no skill:// support).
	local skills: { string }? = nil
	if loading ~= nil and loading.omp_agent and type(loading.skills) == "table" then
		skills = loading.skills
	end
	local prompt = cache_notice(state_mod.build_agent_prompt(
		entry.kind,
		entry.host,
		entry.project_path,
		entry.iid,
		entry.sha,
		locale,
		entry.storage == "legacy",
		nil,
		nil,
		exec_mode,
		skills
	), entry.storage)
	if prompt == nil then
		pending_launches[data.id] = nil
		origin.state.agent_pending = false
		if loading ~= nil then
			loading.reply_ev = ev
			loading_finish_err(loading, { ok = false, error = "invalid_target" })
			return nil
		end
		return { ok = false, error = "invalid_target" }
	end
	pending_launches[data.id] = nil
	-- Non-omp / no-notes MR (and any leftover loading path): still hold
	-- the constellation when a loading block is on screen.
	if loading ~= nil then
		loading.reply_ev = ev
		loading_mark_real(loading, "Project notes")
		loading_finish_ok(loading, { ok = true, mode = "work", prompt = prompt, cwd = entry.cwd })
		return nil
	end
	origin.state.agent_pending = false
	local reply: any = { ok = true, mode = "work", prompt = prompt, cwd = entry.cwd }
	local decorated, swarm_err = decorate_swarm_work_reply(reply, data.id, exec_mode, data.omp_agent == true)
	if swarm_err ~= nil then
		return {
			ok = false,
			error = swarm_err,
			detail = if swarm_err == "swarm_version" then swarm_runtime_reason else nil,
		}
	end
	return decorated
end

tern.on("message", function(ev: any)
	local data = if type(ev) == "table" then ev.data else nil
	if type(data) ~= "table" or type(data.id) ~= "string" then return nil end
	if data.type ~= "take_agent_launch" then return agent_message(ev, data) end

	local entry, origin, err = pre_take_entry(data)
	if not entry then
		if err == "unknown_or_expired" or err == "untrusted_or_pinned" then release_pending_launch(data.id) end
		return { ok = false, error = err }
	end
	if entry.taking then return { ok = false, error = "already_taken" } end
	entry.taking = true
	local loading = loading_entries[data.id]
	if loading then loading.consumed = true end
	local unit = entry.unit
	if not unit then return prepare_take(ev, data, entry, origin, loading) end

	local id, window, client = data.id, ev.window, ev.client
	if loading then loading.reply_ev = ev end
	local function refuse(reason: string)
		pending_launches[id] = nil
		local value = { ok = false, error = reason }
		if loading then
			loading_finish_err(loading, value)
		else
			origin.state.agent_pending = false
			pcall(function() ev:reply(value) end)
		end
	end
	if (window ~= nil or client ~= nil) and (type(window) ~= "string" or type(client) ~= "number") then
		refuse("managed_checkout_unavailable")
		return nil
	end
	managed_checkout.begin_use(unit, id, entry.pane, function(acquired)
		local current_origin = running[entry.pane] == origin
		if not acquired then
			refuse(if not current_origin or (loading and loading.cancelled) then "cancelled" else "managed_checkout_unavailable")
			return
		end
		managed_launches[id] = { unit = unit, origin = entry.pane, window = window, client = client, token = agent_hex_random() }
		if not current_origin or (loading and loading.owner_unconfirmed) then
			-- No host/window correlation survives this lost origin.
			managed_launches[id] = nil
			refuse("cancelled")
			return
		end
		if pending_launches[id] ~= entry or (loading and not loading_alive(loading)) then
			cancel_managed_launch(id, false)
			refuse("cancelled")
			return
		end
		if not agent_target_allowed(entry) then
			cancel_managed_launch(id, false)
			refuse("untrusted_or_pinned")
			return
		end
		local value = prepare_take(ev, data, entry, origin, loading)
		if value ~= nil then
			if value.ok ~= true then cancel_managed_launch(id, false) end
			if loading then
				if value.ok == true then loading_reply_once(loading, value) else loading_finish_err(loading, value) end
			else
				reply_managed_launch(id, value, function(reply) pcall(function() ev:reply(reply) end) end)
			end
		end
	end)
	return nil
end)

tern.block.define("loading", {
	font = "mono",
	init = function(cx, args, _saved)
		local id = if type(args[1]) == "string" then args[1] else nil
		local entry = if id ~= nil then loading_entries[id] else nil
		if entry == nil or entry.closed then
			cx:exit(1)
			return {}
		end
		entry.block_cx = cx
		entry.pane = cx.pane
		entry.cols = cx.cols
		entry.rows = cx.rows
		loading_start_anim(entry)
		return entry
	end,
	view = function(state, _cx)
		return view_loading.render(state)
	end,
	title = function(state)
		if type(state) == "table" and type(state.iids) == "table" and #state.iids >= 2 then
			return "Preparing agent · " .. tostring(#state.iids) .. " issues"
		end
		return "Preparing agent · " .. loading_target(state)
	end,
	resize = function(state, cols, rows, _cx)
		if type(state) ~= "table" then
			return
		end
		state.cols = cols
		state.rows = rows
		-- Repaint immediately so resize is not stuck on the previous canvas size.
		loading_paint_sky(state)
	end,
	event = function(state, ev, cx)
		if type(ev) == "table" and ev.ev == "action" and ev.act == "cancel" then
			loading_cancel(state)
			cx:exit(0)
		end
	end,
	unmount = function(state, _cx)
		loading_stop_anim(state)
		if not state.closed then
			loading_cancel(state)
		end
	end,
})

tern.on("pane_exited", function(ev: any)
	if type(ev) == "table" and type(ev.pane) == "number" then
		local id = managed_agent_panes[ev.pane]
		local lease = if id then managed_launches[id] else nil
		if id and lease then
			lease.exited = true
			settle_managed_launch(id, lease)
		end
		-- Fallback when unmount did not run (e.g. loading pane, host
		-- exit). cleanup_pane is idempotent with gitlab unmount.
		cleanup_pane(ev.pane)
	end
end)

tern.on("unload", function()
	require("./lib/checkout_cleanup").stop()
	goal_viewer.unload()
	for id in pairs(board_mailboxes) do
		stop_board_mailbox(id)
	end
	-- Kill in-flight catalog queries first: their callbacks may
	-- never fire again, so the child must be killed now.
	for _, handle in pairs(agent_launch_options_in_flight) do
		handle.cancel()
	end
	agent_launch_options_in_flight = {}
	pending_launches = {}
	launch_mark_cleanup = {}
	managed_launches = {}
	managed_agent_panes = {}
	managed_spawn_tokens = {}
	for _, entry in pairs(loading_entries) do
		loading_cancel(entry)
	end
	loading_entries = {}
	-- Kill in-flight clones, but retain their reservations on unload:
	-- the child can outlive this VM and its exit cannot be confirmed here.
	local ops = {}
	for op in active_ops do
		table.insert(ops, op)
	end
	for _, op in ops do cancel_checkout_op(op) end
	local ids = {}
	for pane_id in running do
		table.insert(ids, pane_id)
	end
	for _, pane_id in ids do
		remove_panel(pane_id)
		retire(pane_id)
	end
end)

-- Prune stale entries left by a crashed or unloaded host.
local function prune_stale_panels()
	local panels = load_panels_kv()
	local changed = false
	for key in panels do
		local pane_id = tonumber(key)
		if pane_id == nil or running[pane_id] == nil then
			panels[key] = nil
			changed = true
		end
	end
	if changed then
		pcall(tern.kv.set, "panels", panels)
	end
end
prune_stale_panels()
-- Extension creates swarm/; host only prunes known state filenames when present.
prune_swarm_state_files()
ensure_omp_swarm_plugin()

-- Opportunistic and launch-independent. Do not run through a pending
-- picker, loading/preparation, unconfirmed session, or unresolved ID pin.
require("./lib/checkout_cleanup").start(function(unit)
	if next(active_ops) or next(pending_launches) or next(loading_entries) then return false end
	for _, lease in managed_launches do
		if lease.unit.id == unit.id then return false end
	end
	return state_mod.is_valid_host(unit.host) and state_mod.is_valid_project_path(unit.project)
		and auth.get_profile(unit.host) ~= nil and auth.pin_project_id() == nil and auth.is_project_allowed(unit.project, nil)
end)
