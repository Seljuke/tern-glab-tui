--!strict
-- Pre-take OMP model catalog: run `omp [--profile P] models --json` and
-- return validated chat selectors with their highest advertised effort.
-- No catalog refresh, model call or direct read of user settings.

local shell_argv = require("./shell_argv")
local M = {}
type ModelChoice = shell_argv.ModelChoice

local CATALOG_TIMEOUT_MS = 8000
-- 8 MiB: catalogs from installations with many providers must not
-- be dropped whole; overflow is reported as `catalog_too_large`,
-- never truncated silently.
local MAX_CATALOG_BYTES = 8 * 1024 * 1024

-- Only the bare `omp` name or an absolute path to a binary named `omp`
-- may be executed; anything else (a wrapper, a relative path, another
-- program) is rejected before any spawn.
function M.is_valid_executable(exe: any): boolean
	if type(exe) ~= "string" then
		return false
	end
	if exe == "omp" then
		return true
	end
	return string.sub(exe, 1, 1) == "/" and string.match(exe, "([^/]+)$") == "omp"
end

-- "fixed" describes the kind of price, not whether a model costs money.
-- Free, unknown and other explicit non-paid statuses override any cost.
local function is_paid_openrouter(entry: { [string]: any }): boolean
	local status = if type(entry.pricingStatus) == "string" then string.lower(entry.pricingStatus) else ""
	if status ~= "" and status ~= "paid" and status ~= "fixed" then
		return false
	end
	local cost = entry.cost
	if type(cost) == "number" then
		return cost > 0
	end
	if type(cost) == "table" and type(cost.input) == "number" and type(cost.output) == "number" then
		return cost.input > 0 and cost.output > 0
	end
	return status == "paid"
end

local function highest_effort(entry: { [string]: any }): string?
	if entry.reasoning == false or type(entry.thinking) ~= "table" then
		return nil
	end
	local effort: string? = nil
	local best = 0
	for _, level in ipairs(entry.thinking) do
		local rank = shell_argv.effort_rank(level)
		if rank ~= nil and rank > best then
			effort = level
			best = rank
		end
	end
	return effort
end

-- Sorted, deduplicated chat choices; absent effort means omp did not
-- advertise a supported level for that model.
function M.filter_models(parsed: any): { ModelChoice }?
	if type(parsed) ~= "table" or type(parsed.models) ~= "table" then
		return nil
	end
	local seen: { [string]: ModelChoice } = {}
	local out: { ModelChoice } = {}
	for i = 1, #parsed.models do
		local entry = parsed.models[i]
		if type(entry) == "table" then
			local kind = entry.kind
			if kind == nil or (type(kind) == "string" and kind == "chat") then
				local sel: string? = nil
				if type(entry.selector) == "string" then
					sel = entry.selector
				elseif type(entry.provider) == "string" and type(entry.id) == "string" then
					sel = entry.provider .. "/" .. entry.id
				end
				if sel == nil then continue end
				local provider = shell_argv.model_provider(sel)
				if not provider or (provider == "openrouter" and not is_paid_openrouter(entry)) then continue end
				local effort = highest_effort(entry)
				local previous = seen[sel]
				if not previous then
					local choice = { selector = sel, effort = effort }
					seen[sel] = choice
					table.insert(out, choice)
				elseif (shell_argv.effort_rank(effort) or 0) > (shell_argv.effort_rank(previous.effort) or 0) then
					previous.effort = effort
				end
			end
		end
	end
	table.sort(out, function(a, b)
		return a.selector < b.selector
	end)
	return out
end

-- Query once, with the validated profile from the launch command if present.
-- `done(models, catalog_error)` fires exactly once and never after
-- `cancel()`; failures carry a short code and no raw stdout/stderr.
function M.fetch_models(executable: string, done: ({ ModelChoice }, string?) -> (), profile: string?): { cancel: () -> () }
	local cancelled = false
	local finished = false
	local child: any? = nil
	local timer: any? = nil
	local function finish(models: { ModelChoice }, catalog_error: string?)
		if finished or cancelled then
			return
		end
		finished = true
		done(models, catalog_error)
	end
	local function cancel()
		if finished or cancelled then
			return
		end
		cancelled = true
		if timer ~= nil then
			pcall(function()
				timer:cancel()
			end)
			timer = nil
		end
		if child ~= nil then
			pcall(function()
				child:kill("kill")
			end)
			child = nil
		end
	end
	if not M.is_valid_executable(executable) then
		finish({}, "catalog_unavailable")
		return { cancel = cancel }
	end
	local chunks: { string } = {}
	local total = 0
	local timed_out = false
	local overflow = false
	local argv = if profile == nil
		then { executable, "models", "--json" }
		else { executable, "--profile", profile, "models", "--json" }
	local ok_spawn, spawned = pcall(function()
		return tern.process.spawn(argv, {
			cwd = tern.plugin.data,
			env = { LC_ALL = "C" },
			split = "chunks",
			stdout = function(data)
				if overflow then
					return
				end
				if total + #data > MAX_CATALOG_BYTES then
					overflow = true
					if child ~= nil then
						pcall(function()
							child:kill("kill")
						end)
					end
					return
				end
				table.insert(chunks, data)
				total += #data
			end,
			stderr = function() end,
			exit = function(r)
				if timer ~= nil then
					pcall(function()
						timer:cancel()
					end)
					timer = nil
				end
				child = nil
				if timed_out then
					finish({}, "catalog_unavailable")
					return
				end
				if overflow then
					finish({}, "catalog_too_large")
					return
				end
				if r.status ~= 0 then
					finish({}, "catalog_unavailable")
					return
				end
				local ok_dec, parsed = pcall(tern.json.decode, table.concat(chunks))
				if not ok_dec then
					finish({}, "catalog_invalid")
					return
				end
				local models = M.filter_models(parsed)
				if models == nil then
					finish({}, "catalog_invalid")
					return
				end
				if #models == 0 then
					finish({}, "catalog_empty")
					return
				end
				finish(models, nil)
			end,
		})
	end)
	if not ok_spawn then
		finish({}, "catalog_unavailable")
		return { cancel = cancel }
	end
	child = spawned
	pcall(function()
		spawned:close_stdin()
	end)
	local ok_timer, t = pcall(tern.timer, CATALOG_TIMEOUT_MS, function()
		timed_out = true
		timer = nil
		if child == spawned then
			pcall(function()
				spawned:kill("kill")
			end)
		end
	end)
	if not ok_timer then
		pcall(function()
			spawned:kill("kill")
		end)
		finish({}, "catalog_unavailable")
		return { cancel = cancel }
	end
	timer = t
	return { cancel = cancel }
end

return M
