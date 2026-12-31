--!strict
-- Agent launch prep: list installed skills via `omp skill list --json`,
-- then a non-interactive `@smol` call that names an issue branch and up
-- to four skill ids from that catalog. Stdin for @smol is a marked PREP
-- request wrapping untrusted title/description already in memory plus
-- the candidate list; nothing else from GitLab is sent. Output is
-- discarded except BRANCH and SKILLS. omp activates a skill only when
-- the agent reads `skill://<name>`.

local state_mod = require("./state")

local M = {}

export type LoadingEntry = {
	cancelled: boolean,
	closed: boolean,
	child: any?,
	timer: any?,
}

export type SkillCandidate = {
	name: string,
	description: string,
}

local OMP_TIMEOUT_MS = 60000
-- Prep @smol stdout is tiny (two lines).
local MAX_PREP_OUTPUT_BYTES = 8192
-- skill list --json for a few hundred skills; real catalogs are ~7 KiB
-- for 15–21 entries. Oversize → treat as no candidates (never decode a
-- truncated document).
local MAX_LIST_OUTPUT_BYTES = 262144
local MAX_DISCOVERED_SKILLS = 200
local MAX_DESC_CHARS = 120

local function alive(entry: LoadingEntry): boolean
	return not entry.cancelled and not entry.closed
end

local function valid_executable(exe: any): boolean
	if type(exe) ~= "string" then
		return false
	end
	if exe == "omp" then
		return true
	end
	return string.sub(exe, 1, 1) == "/" and string.match(exe, "([^/]+)$") == "omp"
end

local function env_str(name: string): string?
	local ok, value = pcall(tern.getenv, name)
	if not ok or type(value) ~= "string" then
		return nil
	end
	local trimmed = string.match(value, "^%s*(.-)%s*$") or ""
	if trimmed == "" then
		return nil
	end
	return trimmed
end

local function abs_existing_dir(path: string?): string?
	if type(path) ~= "string" or path == "" then
		return nil
	end
	if string.sub(path, 1, 1) ~= "/" then
		return nil
	end
	local ok, exists = pcall(tern.fs.exists, path)
	if not ok or not exists then
		return nil
	end
	return path
end

-- Same as project_notes: tern.getenv via pcall, absolute existing path, else /tmp.
local function tmp_dir(): string
	local value = env_str("TMPDIR")
	if value ~= nil then
		local dir = abs_existing_dir(value)
		if dir ~= nil then
			return dir
		end
	end
	return "/tmp"
end

local function skill_list_argv(executable: string, agent_command: string?): { string }
	local argv: { string } = { executable }
	local profile = state_mod.profile_from_command(agent_command)
	if profile ~= nil then
		table.insert(argv, "--profile")
		table.insert(argv, profile)
	end
	table.insert(argv, "skill")
	table.insert(argv, "list")
	table.insert(argv, "--json")
	return argv
end

local function truncate_desc(text: string): string
	local cleaned = string.gsub(text, "[%z\1-\31\127]", " ")
	cleaned = string.gsub(cleaned, "%s+", " ")
	cleaned = string.match(cleaned, "^%s*(.-)%s*$") or ""
	return state_mod.utf8_prefix(cleaned, MAX_DESC_CHARS)
end

-- Parse `omp skill list --json`. Drop hide==true (manual). Keep valid
-- names with a non-empty description. Iterate arrays; never table.clone.
function M.parse_skill_list_json(text: any): { SkillCandidate }
	local out: { SkillCandidate } = {}
	if type(text) ~= "string" or text == "" then
		return out
	end
	local ok, doc = pcall(tern.json.decode, text)
	if not ok or type(doc) ~= "table" then
		return out
	end
	local skills = (doc :: any).skills
	if type(skills) ~= "table" then
		return out
	end
	local seen: { [string]: boolean } = {}
	for _, row in ipairs(skills) do
		if #out >= MAX_DISCOVERED_SKILLS then
			break
		end
		if type(row) == "table" and row.hide ~= true then
			-- Manual / hidden skills stay out of the @smol pick list.
			local name = row.name
			local desc = row.description
			if type(name) == "string" and state_mod.is_valid_skill_id(name) and not seen[name] then
				if type(desc) == "string" and desc ~= "" then
					seen[name] = true
					table.insert(out, {
						name = name,
						description = truncate_desc(desc),
					})
				end
			end
		end
	end
	return out
end

function M.candidate_names(candidates: { SkillCandidate }?): { string }
	local names: { string } = {}
	if type(candidates) ~= "table" then
		return names
	end
	for _, c in ipairs(candidates) do
		if type(c) == "table" and type(c.name) == "string" then
			table.insert(names, c.name)
		end
	end
	return names
end

-- One child + timeout owned on entry.child / entry.timer. `on_done` fires
-- exactly once with (ok, stdout). Oversize stdout → ok=false and empty
-- stdout (never a truncated decode). Cancel/close skips on_done.
local function spawn_capture(
	entry: LoadingEntry,
	argv: { string },
	cwd: string,
	stdin_text: string?,
	max_stdout: number,
	timeout_ms: number,
	on_done: (boolean, string) -> ()
)
	if not alive(entry) then
		return
	end
	local finished = false
	local function complete(ok: boolean, stdout: string)
		if finished then
			return
		end
		finished = true
		if not alive(entry) then
			return
		end
		on_done(ok, stdout)
	end
	local out_acc: { string } = {}
	local total = 0
	local overflow = false
	local timed_out = false
	local my_child: any? = nil
	local my_timer: any? = nil
	local function release_mine()
		if entry.child == my_child then
			entry.child = nil
		end
		if entry.timer == my_timer then
			entry.timer = nil
		end
		if my_timer ~= nil then
			local t = my_timer
			my_timer = nil
			pcall(function()
				t:cancel()
			end)
		end
	end
	local ok_spawn, child = pcall(function()
		return tern.process.spawn(argv, {
			cwd = cwd,
			env = { LC_ALL = "C" },
			split = "chunks",
			stdout = function(data)
				if overflow then
					return
				end
				if total + #data > max_stdout then
					overflow = true
					out_acc = {}
					total = 0
					return
				end
				table.insert(out_acc, data)
				total += #data
			end,
			stderr = function() end,
			exit = function(r)
				release_mine()
				if timed_out or overflow or r.status ~= 0 then
					complete(false, "")
					return
				end
				complete(true, table.concat(out_acc))
			end,
		})
	end)
	if not ok_spawn then
		complete(false, "")
		return
	end
	my_child = child
	entry.child = child
	local ok_timer, timer = pcall(tern.timer, timeout_ms, function()
		timed_out = true
		local target = if entry.child == my_child then child else my_child
		if target ~= nil then
			pcall(function()
				(target :: any):kill("kill")
			end)
		end
	end)
	if not ok_timer then
		pcall(function()
			child:kill("kill")
		end)
		my_child = nil
		if entry.child == child then
			entry.child = nil
		end
		complete(false, "")
		return
	end
	my_timer = timer
	entry.timer = timer
	if type(stdin_text) == "string" then
		local ok_write = pcall(function()
			child:write(stdin_text)
			child:close_stdin()
		end)
		if not ok_write then
			pcall(function()
				child:kill("kill")
			end)
			release_mine()
			my_child = nil
			complete(false, "")
		end
	else
		pcall(function()
			child:close_stdin()
		end)
	end
end

-- Run skill list, then @smol for branch/skills. `done` fires once with
-- optional branch and skills, or empty on failure; never after
-- cancelled/closed. Listing and prep are separate spawns sharing one
-- child/timer ownership pattern.
function M.prepare(
	entry: LoadingEntry,
	executable: string,
	kind: string,
	title: string?,
	description: string?,
	done: ({ branch: string?, skills: { string } }) -> (),
	project_cwd: string?,
	agent_command: string?,
	-- Multi-issue: titles only (already capped upstream). BRANCH reply ignored.
	multi_titles: { string }?
)
	if not alive(entry) then
		return
	end

	local function finish(branch: string?, skills: { string }?, candidates: { SkillCandidate }?)
		if not alive(entry) then
			return
		end
		local names = M.candidate_names(candidates)
		local defaults = state_mod.default_agent_skills(kind, names)
		local final_skills = if type(skills) == "table" and #skills > 0 then skills else defaults
		done({
			branch = branch,
			skills = final_skills,
		})
	end

	if not valid_executable(executable) then
		finish(nil, nil, {})
		return
	end

	local ok_tmp, tmpdir_or_err = pcall(tmp_dir)
	local tmpdir = if ok_tmp and type(tmpdir_or_err) == "string" then tmpdir_or_err else "/tmp"
	-- List with the agent's checkout cwd so project-level skills appear.
	local list_cwd = tmpdir
	if type(project_cwd) == "string" and project_cwd ~= "" and string.sub(project_cwd, 1, 1) == "/" then
		local abs = abs_existing_dir(project_cwd)
		if abs ~= nil then
			list_cwd = abs
		end
	end

	local list_argv = skill_list_argv(executable, agent_command)
	spawn_capture(entry, list_argv, list_cwd, nil, MAX_LIST_OUTPUT_BYTES, OMP_TIMEOUT_MS, function(list_ok, list_out)
		if not alive(entry) then
			return
		end
		local candidates: { SkillCandidate } = if list_ok then M.parse_skill_list_json(list_out) else {}
		local names = M.candidate_names(candidates)

		-- multi_titles as a table (even empty) means multi-issue mode: never
		-- fall back to single-issue prep (description would leak). Empty titles
		-- skip @smol and use kind defaults only.
		local multi_mode = type(multi_titles) == "table"
		local multi = multi_mode and #multi_titles > 0
		local request: string? = nil
		if multi_mode then
			if multi then
				request = state_mod.build_multi_issue_prep_request(multi_titles, candidates)
			else
				finish(nil, nil, candidates)
				return
			end
		elseif type(title) == "string" and title ~= "" then
			request = state_mod.build_agent_prep_request(kind, title, description, candidates)
		else
			-- No title in memory: skip @smol; finish applies kind defaults.
			finish(nil, nil, candidates)
			return
		end
		if request == nil then
			finish(nil, nil, candidates)
			return
		end

		local argv = state_mod.omp_smol_argv(tmpdir, executable, agent_command)
		spawn_capture(entry, argv, tmpdir, request, MAX_PREP_OUTPUT_BYTES, OMP_TIMEOUT_MS, function(prep_ok, prep_out)
			if not alive(entry) then
				return
			end
			if not prep_ok then
				finish(nil, nil, candidates)
				return
			end
			local parsed = state_mod.parse_agent_prep_output(prep_out, kind, names)
			-- Multi-issue: never apply BRANCH (worktree uses issue/<min> / existing).
			local branch = if multi then nil else parsed.branch
			finish(branch, parsed.skills, candidates)
		end)
	end)
end

return M

