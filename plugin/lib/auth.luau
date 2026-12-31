--!strict
-- Trusted host profiles, glab credential lookup (host-VM RAM cache only), git repo detection, and pin guard.

local url = require("./url")
local git_argv = require("./git_argv")

local M = {}

export type TrustedProfile = {
	host: string,
	api_origin: string,
	mode: "glab" | "mock",
	mock_token: string?,
	mock_token_file: string?,
	ssh_host: string?,
}

export type TokenInfo = {
	token: string,
	gen: number,
	source: "glab" | "mock",
}

export type RecentRepo = {
	host: string,
	project_path: string,
	local_path: string,
}

local TTL_MS = 300000
local GLAB_BINS = { "glab", "/opt/homebrew/bin/glab", "/usr/local/bin/glab", "/usr/bin/glab" }
local GIT_BINS = { "git", "/usr/bin/git", "/opt/homebrew/bin/git", "/usr/local/bin/git" }

local profiles_by_host: { [string]: TrustedProfile } = {}
local profile_order: { string } = {}
local ssh_host_map: { [string]: string } = {}
local profiles_loaded = false

local token_cache: { [string]: { token: string, gen: number, source: "glab" | "mock", expires_at: number } } = {}
local in_flight: { [string]: { cbs: { (TokenInfo?, string?) -> () } } } = {}
local token_gen_seq = 0

local function trim(s: string?): string
	if type(s) ~= "string" then
		return ""
	end
	return string.match(s, "^%s*(.-)%s*$") or ""
end

local function unquote_yaml(s: string): string
	local t = trim(s)
	if #t >= 2 then
		local first = string.sub(t, 1, 1)
		local last = string.sub(t, -1)
		if (first == '"' and last == '"') or (first == "'" and last == "'") then
			return string.sub(t, 2, -2)
		end
	end
	return t
end

local function sanitize_subfolder(raw: string?): string?
	local s = unquote_yaml(raw or "")
	s = string.gsub(s, "^/+", "")
	s = string.gsub(s, "/+$", "")
	if s == "" then
		return nil
	end
	if string.find(s, "[%s%?#@\\]") ~= nil or string.find(s, "..", 1, true) ~= nil then
		return nil
	end
	return s
end

local function glab_config_paths(): { string }
	local out: { string } = {}
	local cfg_dir = trim(tern.getenv("GLAB_CONFIG_DIR"))
	if cfg_dir ~= "" then
		table.insert(out, cfg_dir .. "/config.yml")
	end
	local home = trim(tern.getenv("HOME"))
	local xdg = trim(tern.getenv("XDG_CONFIG_HOME"))
	if tern.runtime.os == "macos" then
		if home ~= "" then
			table.insert(out, home .. "/Library/Application Support/glab-cli/config.yml")
		end
		if xdg ~= "" then
			table.insert(out, xdg .. "/glab-cli/config.yml")
		end
		if home ~= "" then
			table.insert(out, home .. "/.config/glab-cli/config.yml")
		end
	else
		if xdg ~= "" then
			table.insert(out, xdg .. "/glab-cli/config.yml")
		end
		if home ~= "" then
			table.insert(out, home .. "/.config/glab-cli/config.yml")
			table.insert(out, home .. "/Library/Application Support/glab-cli/config.yml")
		end
	end
	return out
end

-- Parses ONLY host names and non-secret connection fields (api_host, api_protocol, subfolder, ssh_host)
-- from glab's config.yml. Never reads or stores token fields from YAML.
local function parse_glab_hosts_yaml(content: string): { { host: string, api_host: string?, api_protocol: string?, subfolder: string?, ssh_host: string? } }
	local entries = {}
	local in_hosts = false
	local host_indent: number? = nil
	local current: { host: string, api_host: string?, api_protocol: string?, subfolder: string?, ssh_host: string? }? = nil

	local i = 1
	local n = #content
	while i <= n do
		local nl = string.find(content, "\n", i, true)
		local raw_line: string
		if nl ~= nil then
			raw_line = string.sub(content, i, nl - 1)
			i = nl + 1
		else
			raw_line = string.sub(content, i)
			i = n + 1
		end
		local line = string.gsub(raw_line, "\r$", "")
		local stripped = trim(line)

		if stripped ~= "" and string.sub(stripped, 1, 1) ~= "#" then
			local spaces = string.match(line, "^( *)") or ""
			local indent = #spaces

			if not in_hosts then
				if indent == 0 and string.match(stripped, "^hosts%s*:") ~= nil then
					in_hosts = true
				end
			else
				if indent == 0 then
					-- Left the top-level hosts: block.
					break
				end
				if host_indent == nil then
					host_indent = indent
				end
				if indent == host_indent then
					local hkey = string.match(stripped, "^([^:]+):%s*$")
					if hkey ~= nil then
						local h = url.canonical_host(unquote_yaml(hkey))
						if h ~= nil then
							current = { host = h }
							table.insert(entries, current)
						else
							current = nil
						end
					else
						current = nil
					end
				elseif current ~= nil and host_indent ~= nil and indent > host_indent then
					local k, v = string.match(stripped, "^([A-Za-z0-9_%-]+)%s*:%s*(.*)$")
					if k ~= nil and v ~= nil then
						-- Deliberately ignore token/secret keys; only read safe routing metadata.
						if k == "api_host" then
							local val = unquote_yaml(v)
							if val ~= "" then
								current.api_host = val
							end
						elseif k == "api_protocol" then
							local val = string.lower(unquote_yaml(v))
							if val ~= "" then
								current.api_protocol = val
							end
						elseif k == "subfolder" then
							current.subfolder = sanitize_subfolder(v)
						elseif k == "ssh_host" then
							local sh = url.canonical_host(unquote_yaml(v))
							if sh ~= nil then
								current.ssh_host = sh
							end
						end
					end
				end
			end
		end
	end

	return entries
end

local function register_profile(profile: TrustedProfile)
	if profiles_by_host[profile.host] == nil then
		table.insert(profile_order, profile.host)
	end
	profiles_by_host[profile.host] = profile
	if profile.ssh_host ~= nil and profile.ssh_host ~= profile.host then
		ssh_host_map[profile.ssh_host] = profile.host
	end
end

function M.refresh_profiles()
	profiles_by_host = {}
	profile_order = {}
	ssh_host_map = {}

	-- Test-only mock profile: requires ALL three env vars AND strict loopback origin.
	local mock_host = url.canonical_host(trim(tern.getenv("TERN_GLAB_MOCK_HOST")))
	local mock_origin = trim(tern.getenv("TERN_GLAB_MOCK_ORIGIN"))
	local mock_token = trim(tern.getenv("TERN_GLAB_MOCK_TOKEN"))
	local mock_token_file = trim(tern.getenv("TERN_GLAB_MOCK_TOKEN_FILE"))
	if
		mock_host ~= nil
		and mock_token ~= ""
		and string.match(mock_origin, "^http://127%.0%.0%.1:%d+$") ~= nil
	then
		register_profile({
			host = mock_host,
			api_origin = mock_origin,
			mode = "mock",
			mock_token = mock_token,
			mock_token_file = if mock_token_file ~= "" then mock_token_file else nil,
		})
	end

	-- Load configured glab hostnames from config.yml (first existing config wins, like glab).
	for _, cfg_path in glab_config_paths() do
		local ok_exists, exists = pcall(tern.fs.exists, cfg_path)
		if ok_exists and exists then
			local ok_read, raw = pcall(tern.fs.read, cfg_path, 262144)
			if not ok_read and type(raw) == "string" and string.find(string.lower(raw), "symlink", 1, true) ~= nil then
				ok_read, raw = pcall(tern.fs.read, cfg_path)
			end
			if ok_read and type(raw) == "string" then
				local entries = parse_glab_hosts_yaml(raw)
				for _, entry in entries do
					-- Enforce HTTPS for every glab profile.
					if entry.api_protocol == nil or entry.api_protocol == "https" then
						local api_host = if entry.api_host ~= nil
							then url.canonical_host(entry.api_host)
							else entry.host
						if api_host ~= nil and profiles_by_host[entry.host] == nil then
							local origin = "https://" .. api_host
							if entry.subfolder ~= nil then
								origin = origin .. "/" .. entry.subfolder
							end
							register_profile({
								host = entry.host,
								api_origin = origin,
								mode = "glab",
								ssh_host = entry.ssh_host,
							})
						end
					end
				end
			end
			break
		end
	end

	profiles_loaded = true
end

local function ensure_profiles()
	if not profiles_loaded then
		M.refresh_profiles()
	end
end

function M.get_profile(raw_host: string?): (TrustedProfile?, string?)
	ensure_profiles()
	local canon = url.canonical_host(raw_host)
	if canon == nil then
		local display = if type(raw_host) == "string" and raw_host ~= "" then raw_host else "(empty)"
		return nil, "Invalid GitLab hostname '" .. display .. "'."
	end
	local profile = profiles_by_host[canon]
	if profile == nil then
		local mapped = ssh_host_map[canon]
		if mapped ~= nil then
			profile = profiles_by_host[mapped]
		end
	end
	if profile == nil then
		return nil,
			"Host '" .. canon .. "' is not configured in glab. Run: glab auth login --hostname " .. canon
	end
	return profile, nil
end

function M.list_trusted_hosts(): { string }
	ensure_profiles()
	local mocks: { string } = {}
	local corporate: { string } = {}
	local dotcom: { string } = {}
	for _, h in profile_order do
		local p = profiles_by_host[h]
		if p ~= nil then
			if p.mode == "mock" then
				table.insert(mocks, h)
			elseif h == "gitlab.com" then
				table.insert(dotcom, h)
			else
				table.insert(corporate, h)
			end
		end
	end
	local out: { string } = {}
	for _, h in mocks do
		table.insert(out, h)
	end
	for _, h in corporate do
		table.insert(out, h)
	end
	for _, h in dotcom do
		table.insert(out, h)
	end
	return out
end

function M.default_host(saved_kv_host: string?): string?
	ensure_profiles()
	local mock_host = url.canonical_host(trim(tern.getenv("TERN_GLAB_MOCK_HOST")))
	if mock_host ~= nil and profiles_by_host[mock_host] ~= nil and profiles_by_host[mock_host].mode == "mock" then
		return mock_host
	end

	local env_host = url.canonical_host(trim(tern.getenv("TERN_GLAB_HOST")))
	if env_host ~= nil and profiles_by_host[env_host] ~= nil then
		return env_host
	end

	local kv_host = url.canonical_host(saved_kv_host)
	if kv_host ~= nil and profiles_by_host[kv_host] ~= nil then
		return kv_host
	end

	local ordered = M.list_trusted_hosts()
	if #ordered > 0 then
		return ordered[1]
	end
	return nil
end

function M.pin_project(): string?
	local p = trim(tern.getenv("TERN_GLAB_PIN_PROJECT"))
	if p == "" then
		return nil
	end
	p = string.gsub(p, "^/+", "")
	p = string.gsub(p, "/+$", "")
	return if p ~= "" then p else nil
end

function M.pin_project_id(): number?
	local raw = trim(tern.getenv("TERN_GLAB_PIN_PROJECT_ID"))
	if raw == "" then
		return nil
	end
	return tonumber(raw)
end

function M.is_project_allowed(project_path: string?, project_id: number?): boolean
	local pin_path = M.pin_project()
	local pin_id = M.pin_project_id()
	if pin_path == nil and pin_id == nil then
		return true
	end
	if project_path == nil and project_id == nil then
		return false
	end
	if pin_id ~= nil and project_id ~= nil and tonumber(project_id) ~= pin_id then
		return false
	end
	if pin_path ~= nil and project_path ~= nil then
		local clean = string.gsub(string.gsub(project_path, "^/+", ""), "/+$", "")
		if string.lower(clean) ~= string.lower(pin_path) then
			return false
		end
	end
	if pin_id ~= nil and project_id == nil and project_path == nil then
		return false
	end
	if pin_path ~= nil and project_path == nil and (pin_id == nil or tonumber(project_id) ~= pin_id) then
		return false
	end
	return true
end

function M.invalidate_if_gen(host: string, used_gen: number)
	local canon = url.canonical_host(host)
	if canon == nil then
		return
	end
	local cached = token_cache[canon]
	if cached ~= nil and cached.gen == used_gen then
		token_cache[canon] = nil
	end
end

function M.cached_source(host: string?): string?
	local canon = url.canonical_host(host)
	if canon == nil then
		return nil
	end
	local cached = token_cache[canon]
	if cached ~= nil then
		return cached.source
	end
	local profile = profiles_by_host[canon]
	return if profile ~= nil then profile.mode else nil
end

local function deliver_in_flight(host: string, info: TokenInfo?, err: string?)
	local pending = in_flight[host]
	in_flight[host] = nil
	if pending == nil then
		return
	end
	for _, fn in pending.cbs do
		pcall(fn, info, err)
	end
end

-- The glab binary that works on this machine, discovered the same way the
-- token lookup discovers it: first candidate that runs. nil when none does.
function M.glab_bin(): string?
	for _, bin in GLAB_BINS do
		local ok = pcall(function()
			tern.process.run({ bin, "--version" }, { timeout_ms = 2000 }, function() end)
		end)
		if ok then
			return bin
		end
	end
	return nil
end

local function spawn_glab_token(host: string, bin_idx: number)
	local bin = GLAB_BINS[bin_idx]
	if bin == nil then
		deliver_in_flight(host, nil, "glab CLI not found in PATH. Install glab and run: glab auth login --hostname " .. host)
		return
	end

	local ok = pcall(function()
		tern.process.run(
			{ bin, "config", "get", "token", "--host", host },
			{
				cwd = tern.plugin.data,
				timeout_ms = 5000,
				env = {
					NO_COLOR = "1",
					GLAB_CHECK_UPDATE = "0",
				},
			},
			function(r)
				if r.timed_out then
					deliver_in_flight(host, nil, "Timed out reading glab token for " .. host .. ".")
					return
				end
				if r.status ~= 0 then
					deliver_in_flight(
						host,
						nil,
						"No glab token for " .. host .. ". Run: glab auth login --hostname " .. host
					)
					return
				end
				local tok = trim(r.stdout)
				if tok == "" or string.find(tok, "[\r\n]") ~= nil then
					deliver_in_flight(
						host,
						nil,
						"No glab token for " .. host .. ". Run: glab auth login --hostname " .. host
					)
					return
				end
				token_gen_seq += 1
				local gen = token_gen_seq
				token_cache[host] = {
					token = tok,
					gen = gen,
					source = "glab",
					expires_at = tern.now() + TTL_MS,
				}
				deliver_in_flight(host, { token = tok, gen = gen, source = "glab" }, nil)
			end
		)
	end)

	if not ok then
		spawn_glab_token(host, bin_idx + 1)
	end
end

function M.resolve_token(host: string, force_refresh: boolean, cb: (TokenInfo?, string?) -> ())
	local profile, perr = M.get_profile(host)
	if profile == nil then
		cb(nil, perr)
		return
	end

	local h = profile.host
	local now_ms = tern.now()
	if not force_refresh then
		local cached = token_cache[h]
		if cached ~= nil and now_ms < cached.expires_at then
			cb({ token = cached.token, gen = cached.gen, source = cached.source }, nil)
			return
		end
	end

	if profile.mode == "mock" then
		local tok = profile.mock_token or ""
		if profile.mock_token_file ~= nil then
			local ok_r, raw = pcall(tern.fs.read, profile.mock_token_file, 4096)
			if ok_r and type(raw) == "string" then
				local first_line = trim(string.match(raw, "^([^\r\n]+)") or "")
				if first_line ~= "" then
					tok = first_line
				end
			end
		end
		if tok == "" then
			cb(nil, "Mock token is empty for " .. h .. ".")
			return
		end
		token_gen_seq += 1
		local gen = token_gen_seq
		token_cache[h] = {
			token = tok,
			gen = gen,
			source = "mock",
			expires_at = now_ms + TTL_MS,
		}
		cb({ token = tok, gen = gen, source = "mock" }, nil)
		return
	end

	-- Coalesce concurrent cold-start lookups per host into one glab subprocess.
	local pending = in_flight[h]
	if pending ~= nil then
		table.insert(pending.cbs, cb)
		return
	end
	in_flight[h] = { cbs = { cb } }
	spawn_glab_token(h, 1)
end

-- Configured origin URL only (first fetch URL). Never `remote get-url` /
-- `remote -v` (insteadOf rewrites) and never bare `--get` (returns the
-- *last* multi-value URL). Local repo config, NUL-delimited --get-all,
-- first value only.
local function spawn_git_remote(cwd: string, bin_idx: number, cb: (url.GitRemote?) -> ())
	local bin = GIT_BINS[bin_idx]
	if bin == nil then
		cb(nil)
		return
	end
	local ok = pcall(function()
		tern.process.run(
			git_argv.argv(bin, { "-C", cwd, "config", "--local", "--includes", "--null", "--get-all", "remote.origin.url" }),
			{
				cwd = tern.plugin.data,
				timeout_ms = 2000,
				env = { GIT_TERMINAL_PROMPT = "0" },
			},
			function(r)
				if r.timed_out or r.status ~= 0 then
					cb(nil)
					return
				end
				local raw = r.stdout
				if type(raw) ~= "string" or raw == "" then
					cb(nil)
					return
				end
				-- First NUL-delimited value only (git --null terminates each).
				local nul = string.find(raw, "\0", 1, true)
				local first = if nul ~= nil then string.sub(raw, 1, nul - 1) else raw
				if first == "" or string.find(first, "[\r\n]", 1) ~= nil then
					cb(nil)
					return
				end
				local parsed = url.parse_git_remote(first)
				if parsed == nil then
					cb(nil)
					return
				end
				local profile = M.get_profile(parsed.host)
				if profile == nil then
					cb(nil)
					return
				end
				if not M.is_project_allowed(parsed.project_path, nil) then
					cb(nil)
					return
				end
				cb({ host = profile.host, project_path = parsed.project_path })
			end
		)
	end)
	if not ok then
		spawn_git_remote(cwd, bin_idx + 1, cb)
	end
end

function M.detect_cwd_repo(cwd: string?, cb: (url.GitRemote?) -> ())
	ensure_profiles()
	if type(cwd) ~= "string" or cwd == "" then
		cb(nil)
		return
	end
	spawn_git_remote(cwd, 1, cb)
end

local function parse_git_config_origin(content: string): string?
	local in_origin = false
	local i = 1
	local n = #content
	while i <= n do
		local nl = string.find(content, "\n", i, true)
		local raw_line: string
		if nl ~= nil then
			raw_line = string.sub(content, i, nl - 1)
			i = nl + 1
		else
			raw_line = string.sub(content, i)
			i = n + 1
		end
		local line = trim(string.gsub(raw_line, "\r$", ""))
		if string.sub(line, 1, 1) == "[" then
			in_origin = (string.match(line, '^%[remote%s+"origin"%]$') ~= nil)
		elseif in_origin then
			local u = string.match(line, "^url%s*=%s*(.+)$")
			if u ~= nil then
				return trim(u)
			end
		end
	end
	return nil
end

function M.load_glab_tui_recents(): { repos: { RecentRepo }, groups: { string } }
	ensure_profiles()
	if trim(tern.getenv("TERN_GLAB_DISABLE_RECENTS")) == "1" or M.pin_project() ~= nil then
		return { repos = {}, groups = {} }
	end
	local home = trim(tern.getenv("HOME"))
	if home == "" then
		return { repos = {}, groups = {} }
	end

	local repos: { RecentRepo } = {}
	local seen_repos: { [string]: boolean } = {}
	local repos_path = home .. "/.cache/glab-tui/recent_repos.json"
	local ok_re, raw_repos = pcall(tern.fs.read, repos_path, 65536)
	if ok_re and type(raw_repos) == "string" then
		local ok_dec, arr = pcall(tern.json.decode, raw_repos)
		if ok_dec and type(arr) == "table" then
			for _, local_path in arr do
				if type(local_path) == "string" and local_path ~= "" then
					local ok_gc, gc = pcall(tern.fs.read, local_path .. "/.git/config", 65536)
					if ok_gc and type(gc) == "string" then
						local remote_url = parse_git_config_origin(gc)
						local parsed = url.parse_git_remote(remote_url)
						if parsed ~= nil then
							local profile = M.get_profile(parsed.host)
							if profile ~= nil then
								local key = profile.host .. "/" .. parsed.project_path
								if not seen_repos[key] then
									seen_repos[key] = true
									table.insert(repos, {
										host = profile.host,
										project_path = parsed.project_path,
										local_path = local_path,
									})
								end
							end
						end
					end
				end
			end
		end
	end

	local groups: { string } = {}
	local groups_path = home .. "/.cache/glab-tui/recent_groups.json"
	local ok_gr, raw_groups = pcall(tern.fs.read, groups_path, 65536)
	if ok_gr and type(raw_groups) == "string" then
		local ok_dec, arr = pcall(tern.json.decode, raw_groups)
		if ok_dec and type(arr) == "table" then
			for _, g in arr do
				if type(g) == "string" and g ~= "" then
					table.insert(groups, g)
				end
			end
		end
	end

	return { repos = repos, groups = groups }
end

return M
