--!strict
-- Pure URL encoding, git/GitLab parsing, Markdown image neutralization, and UTC time formatting.

local M = {}

export type GitRemote = {
	host: string,
	project_path: string,
}

export type GitLabUrlKind = "mr" | "issue" | "pipeline" | "job"

export type GitLabUrl = {
	kind: GitLabUrlKind,
	scheme: string,
	host: string,
	project_path: string,
	iid: number,
	tab: string?,
	fragment: string?,
}

export type MrUrl = {
	scheme: string,
	host: string,
	project_path: string,
	iid: number,
	tab: string?,
	fragment: string?,
}

function M.encode_component(s: string): string
	return (string.gsub(s, "([^A-Za-z0-9%-_%.~])", function(ch: string): string
		return string.format("%%%02X", string.byte(ch))
	end))
end

function M.build_query(params: { [string]: any }?): string
	if params == nil then
		return ""
	end
	local keys: { string } = {}
	for k, v in params do
		if v ~= nil then
			table.insert(keys, k)
		end
	end
	if #keys == 0 then
		return ""
	end
	table.sort(keys)
	local parts = table.create(#keys)
	for i, k in keys do
		local v = params[k]
		local sv = if type(v) == "boolean" then (if v then "true" else "false") else tostring(v)
		parts[i] = M.encode_component(k) .. "=" .. M.encode_component(sv)
	end
	return table.concat(parts, "&")
end

function M.canonical_host(raw: string?): string?
	if type(raw) ~= "string" or raw == "" then
		return nil
	end
	if string.find(raw, "[%s/%?#@\\]") ~= nil then
		return nil
	end
	local lower = string.lower(raw)
	local name, port = string.match(lower, "^([a-z0-9][a-z0-9%.%-]*):(%d+)$")
	if name == nil then
		if string.match(lower, "^[a-z0-9][a-z0-9%.%-]*$") == nil then
			return nil
		end
		name = lower
	else
		local pnum = tonumber(port)
		if pnum == nil or pnum < 1 or pnum > 65535 then
			return nil
		end
	end
	if name == nil or string.find(name, "%.%.", 1, true) ~= nil then
		return nil
	end
	local last = string.sub(name, -1)
	if last == "." or last == "-" then
		return nil
	end
	return if port ~= nil then (name .. ":" .. port) else name
end

local function clean_project_path(raw: string?): string?
	if type(raw) ~= "string" or raw == "" then
		return nil
	end
	local p = string.gsub(raw, "^/+", "")
	p = string.gsub(p, "/+$", "")
	p = string.gsub(p, "%.git$", "")
	p = string.gsub(p, "/+$", "")
	if p == "" then
		return nil
	end
	if string.find(p, "[%s%?#@\\]") ~= nil then
		return nil
	end
	if string.find(p, "/", 1, true) == nil then
		return nil
	end
	for seg in string.gmatch(p, "[^/]+") do
		if seg == "." or seg == ".." then
			return nil
		end
	end
	if string.find(p, "//", 1, true) ~= nil then
		return nil
	end
	return p
end

function M.parse_git_remote(raw: string?): GitRemote?
	if type(raw) ~= "string" then
		return nil
	end
	local s = string.match(raw, "^%s*(.-)%s*$")
	if s == nil or s == "" then
		return nil
	end

	local raw_host: string? = nil
	local raw_path: string? = nil

	if string.sub(s, 1, 6) == "ssh://" then
		local rest = string.sub(s, 7)
		local authority, path = string.match(rest, "^([^/%?#]+)/(.+)$")
		if authority == nil or path == nil then
			return nil
		end
		local at = string.find(authority, "@", 1, true)
		local hostport = if at ~= nil then string.sub(authority, at + 1) else authority
		if string.find(hostport, "@", 1, true) ~= nil then
			return nil
		end
		-- Strip SSH port (e.g. gitlab.example.com:2222) to match GitLab web/glab hostname.
		raw_host = string.gsub(hostport, ":%d+$", "")
		raw_path = path
	elseif string.sub(s, 1, 8) == "https://" then
		local rest = string.sub(s, 9)
		local authority, path = string.match(rest, "^([^/%?#]+)/(.+)$")
		if authority == nil or path == nil then
			return nil
		end
		-- Reject embedded credentials/userinfo in HTTPS remotes.
		if string.find(authority, "@", 1, true) ~= nil then
			return nil
		end
		raw_host = string.gsub(authority, ":443$", "")
		raw_path = path
	elseif string.find(s, "://", 1, true) ~= nil then
		-- Reject http://, git://, file://, and any other non-HTTPS/non-SSH schemes.
		return nil
	else
		-- SCP-style SSH remote: git@host:group/sub/repo.git
		local user, host, path = string.match(s, "^([A-Za-z0-9._%-]+)@([^:/%?#%s]+):(.+)$")
		if user == nil or host == nil or path == nil then
			return nil
		end
		raw_host = host
		raw_path = path
	end

	local host = M.canonical_host(raw_host)
	local project_path = clean_project_path(raw_path)
	if host == nil or project_path == nil then
		return nil
	end
	return { host = host, project_path = project_path }
end

local URL_PATTERNS: { { kind: GitLabUrlKind, pattern: string } } = {
	{ kind = "mr", pattern = "^(https?)://([^/%?#@]+)/(.+)/%-/merge_requests/(%d+)(.*)$" },
	{ kind = "issue", pattern = "^(https?)://([^/%?#@]+)/(.+)/%-/issues/(%d+)(.*)$" },
	{ kind = "pipeline", pattern = "^(https?)://([^/%?#@]+)/(.+)/%-/pipelines/(%d+)(.*)$" },
	{ kind = "job", pattern = "^(https?)://([^/%?#@]+)/(.+)/%-/jobs/(%d+)(.*)$" },
	{ kind = "mr", pattern = "^(https?)://([^/%?#@]+)/(.+)/merge_requests/(%d+)(.*)$" },
	{ kind = "issue", pattern = "^(https?)://([^/%?#@]+)/(.+)/issues/(%d+)(.*)$" },
	{ kind = "pipeline", pattern = "^(https?)://([^/%?#@]+)/(.+)/pipelines/(%d+)(.*)$" },
	{ kind = "job", pattern = "^(https?)://([^/%?#@]+)/(.+)/jobs/(%d+)(.*)$" },
}

function M.parse_gitlab_url(raw: string?): GitLabUrl?
	if type(raw) ~= "string" then
		return nil
	end
	local s = string.match(raw, "^%s*(.-)%s*$")
	if s == nil or s == "" then
		return nil
	end
	local base = s
	local fragment: string? = nil
	local hash = string.find(s, "#", 1, true)
	if hash ~= nil then
		base = string.sub(s, 1, hash - 1)
		fragment = string.sub(s, hash + 1)
	end
	local q = string.find(base, "?", 1, true)
	if q ~= nil then
		base = string.sub(base, 1, q - 1)
	end

	local kind: GitLabUrlKind? = nil
	local scheme: string? = nil
	local authority: string? = nil
	local proj: string? = nil
	local iid_str: string? = nil
	local tail: string? = nil

	for _, spec in URL_PATTERNS do
		local sc, au, pr, id, tl = string.match(base, spec.pattern)
		if sc ~= nil then
			kind = spec.kind
			scheme, authority, proj, iid_str, tail = sc, au, pr, id, tl
			break
		end
	end
	if kind == nil or scheme == nil or authority == nil or proj == nil or iid_str == nil or tail == nil then
		return nil
	end
	if tail ~= "" and string.sub(tail, 1, 1) ~= "/" then
		return nil
	end
	local host = M.canonical_host((string.gsub(string.gsub(authority, ":443$", ""), ":80$", "")))
	local project_path = clean_project_path(proj)
	local iid = tonumber(iid_str)
	if host == nil or project_path == nil or iid == nil or iid < 1 then
		return nil
	end
	local tab: string? = nil
	if kind == "mr" then
		tab = "overview"
		if tail == "/diffs" or string.sub(tail, 1, 7) == "/diffs/" then
			tab = "changes"
		elseif tail == "/commits" or string.sub(tail, 1, 9) == "/commits/" then
			tab = "commits"
		elseif tail == "/pipelines" or string.sub(tail, 1, 11) == "/pipelines/" then
			tab = "pipelines"
		end
	end
	return {
		kind = kind,
		scheme = string.lower(scheme),
		host = host,
		project_path = project_path,
		iid = iid,
		tab = tab,
		fragment = fragment,
	}
end

function M.parse_mr_url(raw: string?): MrUrl?
	local parsed = M.parse_gitlab_url(raw)
	if parsed == nil or parsed.kind ~= "mr" then
		return nil
	end
	return {
		scheme = parsed.scheme,
		host = parsed.host,
		project_path = parsed.project_path,
		iid = parsed.iid,
		tab = parsed.tab,
		fragment = parsed.fragment,
	}
end

function M.extract_project_path(item: any): string?
	if type(item) ~= "table" then
		return nil
	end
	if type(item.references) == "table" and type(item.references.full) == "string" then
		local stripped = string.gsub(item.references.full, "[!#]%d+$", "")
		local p = clean_project_path(stripped)
		if p ~= nil then
			return p
		end
	end
	if type(item.web_url) == "string" then
		local parsed = M.parse_gitlab_url(item.web_url)
		if parsed ~= nil then
			return parsed.project_path
		end
	end
	return nil
end

local function trim(s: string): string
	return (string.match(s, "^%s*(.-)%s*$") or "")
end

local function extract_html_attr(attrs: string, name_pat: string): string?
	return string.match(attrs, name_pat .. '%s*=%s*"([^"]*)"')
		or string.match(attrs, name_pat .. "%s*=%s*'([^']*)'")
		or string.match(attrs, name_pat .. "%s*=%s*([^%s\"'>]+)")
end

local function extract_md_dest(dest: string): string
	local d = trim(dest)
	if string.sub(d, 1, 1) == "<" then
		local inner = string.match(d, "^<([^>]+)>")
		if inner ~= nil then
			return inner
		end
	end
	return string.match(d, "^([^%s]+)") or d
end

local function rewrite_line_images(line: string): string
	local out = line

	-- Normalize single-line HTML headings (e.g. <h3>...</h3> from review bots) into Markdown headings.
	local h_lvl, h_inner = string.match(out, "^%s*<[Hh]([1-6])[^>]*>(.*)</[Hh]%1>%s*$")
	if h_lvl ~= nil and h_inner ~= nil then
		local lvl = tonumber(h_lvl) or 3
		out = string.rep("#", math.clamp(lvl, 1, 6)) .. " " .. trim(h_inner)
	end

	-- 1) Rewrite Markdown linked images: [![alt](img)](href) -> [alt](href) (avoids nested links).
	out = string.gsub(
		out,
		"%[%s*!%[([^%]]*)%]%(%s*[^%)]-%s*%)%s*%]%(%s*([^%)]-)%s*%)",
		function(alt: string, href_raw: string): string
			local clean_alt = trim(alt)
			local href = extract_md_dest(href_raw)
			local label = if clean_alt ~= "" then clean_alt else "image"
			if href ~= "" then
				return "[" .. label .. "](" .. href .. ")"
			end
			return "[" .. label .. "]"
		end
	)

	-- 2) Rewrite HTML linked images: <a href="..."><img ...></a> -> [alt](href).
	out = string.gsub(
		out,
		"<[Aa]%s+([^>]-)>%s*<[Ii][Mm][Gg]%s+([^>]-)/?>%s*</[Aa]>",
		function(a_attrs: string, img_attrs: string): string
			local href = extract_html_attr(a_attrs, "[Hh][Rr][Ee][Ff]")
			local src = extract_html_attr(img_attrs, "[Ss][Rr][Cc]")
			local alt = extract_html_attr(img_attrs, "[Aa][Ll][Tt]") or ""
			local clean_alt = trim(alt)
			local label = if clean_alt ~= "" then clean_alt else "image"
			local target = if href ~= nil and href ~= "" then href else src
			if target ~= nil and target ~= "" then
				return "[" .. label .. "](" .. target .. ")"
			end
			return "[" .. label .. "]"
		end
	)
	out = string.gsub(out, "(%]%([^%)]+%))([%w])", "%1 %2")
	-- 3) Rewrite simple HTML links: <a href="...">text</a> -> [text](href).
	out = string.gsub(
		out,
		"<[Aa]%s+([^>]-)>([^<]+)</[Aa]>",
		function(a_attrs: string, text: string): string
			local href = extract_html_attr(a_attrs, "[Hh][Rr][Ee][Ff]")
			local clean_text = trim(text)
			if href ~= nil and href ~= "" and clean_text ~= "" then
				return "[" .. clean_text .. "](" .. href .. ")"
			end
			return text
		end
	)

	-- 4) Rewrite bare inline Markdown images: ![alt](url) or ![alt](<url> "title")
	out = string.gsub(out, "!%[([^%]]*)%]%(%s*(.-)%s*%)", function(alt: string, dest: string): string
		local clean_alt = trim(alt)
		local url_part = extract_md_dest(dest)
		local label = if clean_alt ~= "" then ("image: " .. clean_alt) else "image"
		if url_part ~= "" then
			return "[" .. label .. "](" .. url_part .. ")"
		end
		return "[" .. label .. "]"
	end)

	-- 5) Rewrite reference-style Markdown images: ![alt][ref] -> [image: alt][ref]
	out = string.gsub(out, "!%[([^%]]*)%]%[([^%]]*)%]", function(alt: string, ref: string): string
		local clean_alt = trim(alt)
		local label = if clean_alt ~= "" then ("image: " .. clean_alt) else "image"
		return "[" .. label .. "][" .. ref .. "]"
	end)

	-- 6) Rewrite bare HTML <img ...> tags case-insensitively.
	out = string.gsub(out, "<[Ii][Mm][Gg]%s+([^>]-)/?>", function(attrs: string): string
		local src = extract_html_attr(attrs, "[Ss][Rr][Cc]")
		local alt = extract_html_attr(attrs, "[Aa][Ll][Tt]") or ""
		local clean_alt = trim(alt)
		local label = if clean_alt ~= "" then ("image: " .. clean_alt) else "image"
		if src ~= nil and src ~= "" then
			return "[" .. label .. "](" .. src .. ")"
		end
		return "[" .. label .. "]"
	end)

	return out
end

function M.strip_remote_images(md: string?): string
	if type(md) ~= "string" or md == "" then
		return ""
	end
	local out = {}
	local in_fence: string? = nil
	local i = 1
	local n = #md
	while i <= n do
		local nl = string.find(md, "\n", i, true)
		local line: string
		if nl ~= nil then
			line = string.sub(md, i, nl - 1)
			i = nl + 1
		else
			line = string.sub(md, i)
			i = n + 1
		end
		local fence = string.match(line, "^%s*(```+)") or string.match(line, "^%s*(~~~+)")
		if fence ~= nil then
			local ch = string.sub(fence, 1, 1)
			if in_fence == nil then
				in_fence = ch
			elseif in_fence == ch then
				in_fence = nil
			end
			table.insert(out, line)
		elseif in_fence ~= nil then
			table.insert(out, line)
		else
			table.insert(out, rewrite_line_images(line))
		end
	end
	if string.sub(md, -1) == "\n" then
		table.insert(out, "")
	end
	return table.concat(out, "\n")
end

local function decode_html_entities(s: string): string
	local out = string.gsub(s, "&lt;", "<")
	out = string.gsub(out, "&gt;", ">")
	out = string.gsub(out, "&quot;", '"')
	out = string.gsub(out, "&#39;", "'")
	out = string.gsub(out, "&apos;", "'")
	out = string.gsub(out, "&amp;", "&")
	return out
end

function M.format_system_note(raw: string?, host: string?): (string, boolean)
	if type(raw) ~= "string" or raw == "" then
		return "", false
	end
	local has_html = string.find(raw, "<[A-Za-z/]") ~= nil
	local has_md = string.find(raw, "%[[^%]]+%]%(") ~= nil
		or string.find(raw, "`", 1, true) ~= nil
		or string.find(raw, "\n", 1, true) ~= nil

	local s = string.gsub(raw, "\r\n", "\n")
	s = string.gsub(s, "\r", "\n")
	if has_html then
		s = string.gsub(s, "<[Bb][Rr]%s*/?>", "\n")
		s = string.gsub(s, "</?[UuOo][Ll][^>]*>", "\n")
		s = string.gsub(s, "<[Ll][Ii][^>]*>(.-)</[Ll][Ii]>", function(inner: string): string
			return "\n- " .. trim(inner)
		end)
		s = string.gsub(s, "<[Cc][Oo][Dd][Ee][^>]*>(.-)</[Cc][Oo][Dd][Ee]>", "`%1`")
		s = string.gsub(s, "<[Ss][Tt][Rr][Oo][Nn][Gg][^>]*>(.-)</[Ss][Tt][Rr][Oo][Nn][Gg]>", "**%1**")
		s = string.gsub(s, "<[Bb]>(.-)</[Bb]>", "**%1**")
		s = string.gsub(s, "<[Ee][Mm][^>]*>(.-)</[Ee][Mm]>", "*%1*")
		s = string.gsub(s, "<[Ii]>(.-)</[Ii]>", "*%1*")
		s = string.gsub(s, "<[Pp][^>]*>(.-)</[Pp]>", "\n%1\n")
		s = decode_html_entities(s)
	end

	s = M.strip_remote_images(s)

	if type(host) == "string" and host ~= "" then
		local canon = M.canonical_host(host)
		if canon ~= nil then
			s = string.gsub(s, "%[([^%]]+)%]%((/[^/%s%)][^%s%)]*)%)", function(label: string, rel_path: string): string
				return "[" .. label .. "](https://" .. canon .. rel_path .. ")"
			end)
		end
	end

	s = string.gsub(s, "\n\n\n+", "\n\n")
	s = trim(s)
	local is_rich = has_html or has_md or string.find(s, "\n", 1, true) ~= nil
	return s, is_rich
end

function M.parse_iso_utc(iso_str: string?): number?
	if type(iso_str) ~= "string" or iso_str == "" then
		return nil
	end
	local ys, ms, ds, hs, mins, ss, rest =
		string.match(iso_str, "^(%d%d%d%d)%-(%d%d)%-(%d%d)[T ](%d%d):(%d%d):(%d%d)(.*)$")
	if ys == nil then
		return nil
	end
	local tz = string.gsub(rest or "", "^%.%d+", "")
	local year = tonumber(ys)
	local month = tonumber(ms)
	local day = tonumber(ds)
	local hour = tonumber(hs)
	local minute = tonumber(mins)
	local second = tonumber(ss)
	if
		year == nil
		or month == nil
		or day == nil
		or hour == nil
		or minute == nil
		or second == nil
		or month < 1
		or month > 12
		or day < 1
		or day > 31
		or hour > 23
		or minute > 59
		or second > 60
	then
		return nil
	end

	local tz_offset = 0
	if tz == "Z" or tz == "z" or tz == "" then
		tz_offset = 0
	else
		local sign, tzh, tzm = string.match(tz, "^([%+%-])(%d%d):?(%d%d)$")
		if sign == nil then
			return nil
		end
		local zh = tonumber(tzh)
		local zm = tonumber(tzm)
		if zh == nil or zm == nil or zh > 23 or zm > 59 then
			return nil
		end
		tz_offset = (zh * 3600 + zm * 60) * (if sign == "+" then 1 else -1)
	end

	-- Civil date to days since 1970-01-01 UTC (Howard Hinnant algorithm).
	local y = year - (if month <= 2 then 1 else 0)
	local era = math.floor(y / 400)
	local yoe = y - era * 400
	local doy = math.floor((153 * (month + (if month > 2 then -3 else 9)) + 2) / 5) + day - 1
	local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
	local days = era * 146097 + doe - 719468
	return days * 86400 + hour * 3600 + minute * 60 + second - tz_offset
end

function M.format_age(iso_str: string?, now_unix: number?): string
	local ts = M.parse_iso_utc(iso_str)
	if ts == nil then
		return ""
	end
	local now = now_unix or os.time()
	local diff = now - ts
	if diff < 0 then
		return "just now"
	elseif diff < 60 then
		return tostring(math.floor(diff)) .. "s"
	elseif diff < 3600 then
		return tostring(math.floor(diff / 60)) .. "m"
	elseif diff < 86400 then
		return tostring(math.floor(diff / 3600)) .. "h"
	elseif diff < 86400 * 30 then
		return tostring(math.floor(diff / 86400)) .. "d"
	elseif diff < 86400 * 365 then
		return tostring(math.floor(diff / (86400 * 30))) .. "mo"
	else
		return tostring(math.floor(diff / (86400 * 365))) .. "y"
	end
end

function M.format_duration(secs: number?): string
	if type(secs) ~= "number" or secs < 0 then
		return "—"
	end
	local s = math.floor(secs + 0.5)
	if s < 60 then
		return string.format("%ds", s)
	elseif s < 3600 then
		return string.format("%dm %02ds", math.floor(s / 60), s % 60)
	else
		return string.format("%dh %02dm", math.floor(s / 3600), math.floor((s % 3600) / 60))
	end
end

return M
