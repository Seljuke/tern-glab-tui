--!strict
-- Host-animated constellation for the agent-launch loading block.
-- Motion is wall-clock seconds (opts.t). One star per host step; ambient
-- dust with halo clear of structure; paints reuse a size cache and merge
-- same-colour SGR runs. Canvas height tracks rows left under chrome
-- (down to ~5); short layouts put labels beside stars.

local M = {}

local C = {
	black = 0,
	red = 1,
	green = 2,
	yellow = 3,
	blue = 4,
	magenta = 5,
	cyan = 6,
	white = 7,
	bright_black = 8,
	bright_red = 9,
	bright_green = 10,
	bright_yellow = 11,
	bright_blue = 12,
	bright_magenta = 13,
	bright_cyan = 14,
	bright_white = 15,
}

local RESET = "\27[0m"
local SGR: { [number]: string } = {}
local SGR_BOLD: { [number]: string } = {}
for i = 0, 15 do
	local base = if i < 8 then 30 + i else 90 + (i - 8)
	SGR[i] = "\27[" .. tostring(base) .. "m"
	SGR_BOLD[i] = "\27[1;" .. tostring(base) .. "m"
end

local function hash01(n: number): number
	local x = n * 12.9898 + 78.233
	local s = math.sin(x) * 43758.5453
	return s - math.floor(s)
end

local RAMP = { ".", "·", "∙", "+", "*", "✦" }

export type Step = { label: string, done: boolean, active: boolean }

export type FrameOpts = {
	cols: number,
	rows: number,
	t: number,
	steps: { Step },
	failed: boolean?,
	nova: { number }?,
	nova_t0: number?,
}

type DustSeed = { x: number, y: number, layer: number, phase: number, hue: number, seed: number }

type Cell = { open: string, ch: string }

type SizeCache = {
	cols: number,
	rows: number,
	dust: { DustSeed },
	twinklers: { DustSeed },
	cells: { { Cell } },
	line_buf: { string },
	parts: { string },
}

local size_cache: { [string]: SizeCache } = {}
local cache_n = 0

local function short_label(raw: string, tiny: boolean?): string
	local full = raw
	if raw == "Project notes" then
		full = "notes"
	elseif raw == "Checkout" then
		full = "checkout"
	elseif raw == "Worktree" then
		full = "worktree"
	elseif raw == "Agent" then
		full = "agent"
	else
		full = string.lower(raw)
	end
	if tiny then
		if full == "checkout" then
			return "check"
		elseif full == "worktree" then
			return "tree"
		elseif full == "notes" then
			return "notes"
		elseif full == "agent" then
			return "agent"
		end
	end
	return full
end

local function get_cache(cols: number, rows: number): SizeCache
	local key = tostring(cols) .. "x" .. tostring(rows)
	local hit = size_cache[key]
	if hit ~= nil then
		return hit
	end
	local area = cols * rows
	local n_dust = math.floor(math.min(160, math.max(20, area * 0.10)))
	local dust: { DustSeed } = {}
	for i = 1, n_dust do
		table.insert(dust, {
			x = hash01(i * 3.17),
			y = hash01(i * 7.91 + 2.1),
			layer = if hash01(i * 1.1) > 0.7 then 2 elseif hash01(i * 2.3) > 0.45 then 1 else 0,
			phase = hash01(i * 5.5) * math.pi * 2,
			hue = hash01(i * 9.1),
			seed = i,
		})
	end
	local n_tw = math.floor(math.min(40, math.max(8, area / 45)))
	local twinklers: { DustSeed } = {}
	for i = 1, n_tw do
		table.insert(twinklers, {
			x = hash01(i * 4.4 + 0.2),
			y = hash01(i * 7.1 + 1.3),
			layer = 1,
			phase = hash01(i * 2.2) * math.pi * 2,
			hue = hash01(i * 6.6),
			seed = 1000 + i,
		})
	end
	local cells: { { Cell } } = {}
	for y = 1, rows do
		local row: { Cell } = {}
		for x = 1, cols do
			row[x] = { open = "", ch = " " }
		end
		cells[y] = row
	end
	local sc: SizeCache = {
		cols = cols,
		rows = rows,
		dust = dust,
		twinklers = twinklers,
		cells = cells,
		line_buf = table.create(rows, ""),
		parts = table.create(cols * 2, ""),
	}
	if cache_n >= 10 then
		size_cache = {}
		cache_n = 0
	end
	size_cache[key] = sc
	cache_n += 1
	return sc
end

local function clear_cells(sc: SizeCache)
	for y = 1, sc.rows do
		local row = sc.cells[y]
		for x = 1, sc.cols do
			local c = row[x]
			c.open = ""
			c.ch = " "
		end
	end
end

local function put(cells: { { Cell } }, x: number, y: number, open: string, ch: string, cols: number, rows: number)
	local xi = math.floor(x + 0.5)
	local yi = math.floor(y + 0.5)
	if yi >= 1 and yi <= rows and xi >= 1 and xi <= cols then
		local c = cells[yi][xi]
		c.open = open
		c.ch = ch
	end
end

local function hue_open(hue: number, failed: boolean, bright: boolean): string
	if failed then
		return if bright then SGR_BOLD[C.bright_black] else SGR[C.bright_black]
	end
	local idx = if hue < 0.34 then (if bright then C.bright_blue else C.blue) elseif hue < 0.66 then (if bright then C.bright_cyan else C.cyan) else C.bright_black
	return if bright then SGR_BOLD[idx] else SGR[idx]
end

-- Fit stars into the real canvas height so nothing is clipped.
-- Short: one row of stars + one row of labels under them (all labels visible).
local function step_points(n: number, cols: number, rows: number): { { number } }
	local pts = {}
	if n <= 0 then
		return pts
	end
	local pad_x = math.max(2, math.min(3, cols * 0.06))
	local usable = math.max(4, cols - pad_x * 2)
	if rows <= 10 then
		-- Stars one row above the bottom so labels on the last row stay unclipped.
		local star_y = math.max(1, rows - 1)
		if rows >= 3 then
			star_y = rows - 1
		end
		star_y = math.clamp(star_y, 1, rows)
		for i = 1, n do
			local tt = if n == 1 then 0.5 else (i - 1) / (n - 1)
			local x = pad_x + 1 + usable * tt
			x = math.clamp(x, 2, cols - 2)
			table.insert(pts, { x, star_y })
		end
		return pts
	end
	local y_lo = 2
	local y_hi = rows - 1
	local mid_y = (y_lo + y_hi) * 0.5
	local amp = math.max(0.8, rows * 0.16)
	for i = 1, n do
		local tt = if n == 1 then 0.5 else (i - 1) / (n - 1)
		local x = pad_x + 1 + usable * tt
		local y = mid_y + math.sin(tt * math.pi * 1.1) * amp
		if i % 2 == 0 then
			y -= math.min(0.6, amp * 0.25)
		end
		y = math.clamp(y, y_lo, y_hi)
		x = math.clamp(x, 2, cols - 2)
		table.insert(pts, { x, y })
	end
	return pts
end

-- Bresenham cells with per-step move flags for continuous box-drawing glyphs.
local function bresenham_cells(x0: number, y0: number, x1: number, y1: number): { { number } }
	local out: { { number } } = {}
	local xi = math.floor(x0 + 0.5)
	local yi = math.floor(y0 + 0.5)
	local xf = math.floor(x1 + 0.5)
	local yf = math.floor(y1 + 0.5)
	local dx = math.abs(xf - xi)
	local dy = math.abs(yf - yi)
	local sx = if xi < xf then 1 else -1
	local sy = if yi < yf then 1 else -1
	local err = dx - dy
	while true do
		table.insert(out, { xi, yi })
		if xi == xf and yi == yf then
			break
		end
		local e2 = err * 2
		local step_x = false
		local step_y = false
		if e2 > -dy then
			err -= dy
			xi += sx
			step_x = true
		end
		if e2 < dx then
			err += dx
			yi += sy
			step_y = true
		end
		-- Encode move on the NEW cell via a third field for glyph choice later:
		-- rebuild as pairs; glyph from consecutive points.
		if not step_x and not step_y then
			break
		end
	end
	return out
end

local function edge_glyph(ax: number, ay: number, bx: number, by: number): string
	local dx = bx - ax
	local dy = by - ay
	if dx ~= 0 and dy ~= 0 then
		-- Diagonal step (Bresenham corner).
		return if dx * dy > 0 then "╲" else "╱"
	elseif dy ~= 0 then
		return "│"
	else
		return "─"
	end
end

local function mark_halo(block: { { boolean } }, x: number, y: number, r: number, cols: number, rows: number)
	local xi = math.floor(x + 0.5)
	local yi = math.floor(y + 0.5)
	local rr = math.ceil(r)
	for dy = -rr, rr do
		for dx = -rr, rr do
			if dx * dx + dy * dy <= r * r then
				local xx, yy = xi + dx, yi + dy
				if yy >= 1 and yy <= rows and xx >= 1 and xx <= cols then
					block[yy][xx] = true
				end
			end
		end
	end
end

-- Sky height = pane rows minus chrome (target/status/branch/skills/Cancel).
-- Fill leftover space so no large empty band sits under Cancel; keep a
-- short minimum so step labels still fit on tiny panes.
function M.canvas_size(cols: number?, rows: number?, chrome_rows: number?): (number, number)
	local c = if type(cols) == "number" and cols > 0 then cols else 48
	local r = if type(rows) == "number" and rows > 0 then rows else 20
	-- Full pane width (no 120 cap): each ANSI row is exactly w cells so
	-- the glyph grid fills the mono block without wrapping.
	local w = math.max(16, math.floor(c))
	local pane = math.max(1, math.floor(r))
	local chrome = 7
	if type(chrome_rows) == "number" and chrome_rows > 0 then
		chrome = math.max(3, math.floor(chrome_rows))
	end
	local h = pane - chrome
	-- Tiny panes: still try for a readable constellation under chrome.
	if h < 5 then
		h = math.min(5, math.max(3, pane - math.min(chrome, pane - 3)))
	end
	if h < 3 then
		h = 3
	end
	return w, h
end

local function row_to_string(row: { Cell }, parts: { string }): string
	local n = 0
	local i = 1
	local cols = #row
	while i <= cols do
		local cell = row[i]
		local open = cell.open
		local j = i + 1
		while j <= cols and row[j].open == open do
			j += 1
		end
		if open == "" then
			n += 1
			local buf = {}
			for k = i, j - 1 do
				table.insert(buf, row[k].ch)
			end
			parts[n] = table.concat(buf)
		else
			n += 1
			local buf = { open }
			for k = i, j - 1 do
				table.insert(buf, row[k].ch)
			end
			table.insert(buf, RESET)
			parts[n] = table.concat(buf)
		end
		i = j
	end
	return table.concat(parts, "", 1, n)
end

function M.render(opts: FrameOpts): string
	local cols = math.max(12, math.floor(opts.cols))
	local rows = math.max(3, math.floor(opts.rows))
	local t = if type(opts.t) == "number" then opts.t else 0
	local failed = opts.failed == true
	local steps = opts.steps or {}
	local n = #steps
	local sc = get_cache(cols, rows)
	clear_cells(sc)
	local cells = sc.cells
	local compact = rows <= 10

	local pts = step_points(n, cols, rows)
	local active_i = 1
	for i, st in ipairs(steps) do
		if st.active and not st.done then
			active_i = i
			break
		end
		if st.done then
			active_i = math.min(i + 1, n)
		end
	end

	local blocked: { { boolean } } = {}
	for y = 1, rows do
		local row = {}
		for x = 1, cols do
			row[x] = false
		end
		blocked[y] = row
	end
	for i = 1, n do
		local p = pts[i]
		if p then
			local rad = if compact then 1.2 else (if steps[i].active and not steps[i].done then 2.6 else 1.8)
			mark_halo(blocked, p[1], p[2], rad, cols, rows)
			local label = short_label(if type(steps[i].label) == "string" then steps[i].label else "", compact)
			if compact then
				mark_halo(blocked, p[1] + 2 + #label / 2, p[2], 1.2, cols, rows)
			else
				mark_halo(blocked, p[1], p[2] + 1.2, 2.0, cols, rows)
			end
		end
	end
	for i = 1, n - 1 do
		local a, b = pts[i], pts[i + 1]
		local path = bresenham_cells(a[1], a[2], b[1], b[2])
		for _, s in ipairs(path) do
			mark_halo(blocked, s[1], s[2], 0.9, cols, rows)
		end
	end

	-- Ambient dust (skip halo).
	if not failed then
		local speeds = { 3.0, 7.0, 13.0 }
		local bob = { 0.15, 0.3, 0.5 }
		for _, d in ipairs(sc.dust) do
			local sp = speeds[d.layer + 1] or 4
			local fx = (d.x * cols + t * sp) % cols + 1
			local fy = d.y * rows + math.sin(t * (0.6 + d.layer * 0.35) + d.phase) * (bob[d.layer + 1] or 0.25)
			fy = ((fy - 1) % rows) + 1
			local xi, yi = math.floor(fx + 0.5), math.floor(fy + 0.5)
			if yi >= 1 and yi <= rows and xi >= 1 and xi <= cols and not blocked[yi][xi] then
				local tw = 0.5 + 0.5 * math.sin(t * (3.5 + d.layer) + d.phase)
				local bright = tw > 0.78 and d.layer >= 1
				local ri = 1 + math.floor(math.clamp(tw, 0, 0.99) * (#RAMP - 1))
				put(cells, fx, fy, hue_open(d.hue, false, bright), RAMP[ri] or "·", cols, rows)
			end
		end
		for _, s in ipairs(sc.twinklers) do
			local pulse = 0.5 + 0.5 * math.sin(t * (5.5 + s.hue * 3) + s.phase)
			local fx = s.x * (cols - 1) + 1
			local fy = s.y * (rows - 1) + 1
			local xi, yi = math.floor(fx + 0.5), math.floor(fy + 0.5)
			if yi >= 1 and yi <= rows and xi >= 1 and xi <= cols and not blocked[yi][xi] then
				local ri = 1 + math.floor(pulse * (#RAMP - 1))
				put(cells, fx, fy, hue_open(s.hue, false, pulse > 0.7), RAMP[ri] or "·", cols, rows)
			end
		end
		-- Ambient comet (skip when very short).
		if rows >= 5 then
			local u = (t / 2.8) % 1.0
			local y = 1 + ((t * 0.15) % 1.0) * math.max(1, rows - 2)
			local x = -2 + u * (cols + 6)
			for k = 0, 5 do
				local px = x - k * 0.85
				local py = y
				local xi, yi = math.floor(px + 0.5), math.floor(py + 0.5)
				if not (yi >= 1 and yi <= rows and xi >= 1 and xi <= cols and blocked[yi][xi]) then
					local open = if k == 0 then SGR_BOLD[C.bright_white] elseif k < 3 then SGR_BOLD[C.bright_yellow] else SGR[C.yellow]
					local ch = if k == 0 then "@" elseif k < 3 then "*" else "-"
					put(cells, px, py, open, ch, cols, rows)
				end
			end
		end
	else
		for _, d in ipairs(sc.dust) do
			if d.layer == 0 then
				local fx = d.x * cols + 1
				local fy = d.y * rows
				local xi, yi = math.floor(fx + 0.5), math.floor(fy + 0.5)
				if yi >= 1 and yi <= rows and xi >= 1 and xi <= cols and not blocked[yi][xi] then
					put(cells, fx, fy, SGR[C.bright_black], "·", cols, rows)
				end
			end
		end
	end

	-- Continuous edges via Bresenham (no stair-step horizontal runs).
	for i = 1, n - 1 do
		local a, b = pts[i], pts[i + 1]
		local lit = steps[i].done and (steps[i + 1].done or i < active_i)
		local drawing = (i == active_i - 1) or (active_i == 1 and i == 1 and not steps[1].done)
		local path = bresenham_cells(a[1], a[2], b[1], b[2])
		local draw_n = #path
		if drawing and not lit and not failed then
			local prog = (t * 0.9) % 1.0
			draw_n = math.max(2, 2 + math.floor(prog * (#path - 2)))
		end
		local pulse_i = 1 + math.floor(((t * 1.7) % 1.0) * math.max(1, draw_n - 1))
		-- Continuous path: every Bresenham cell gets a glyph. Diagonal when
		-- the row changes; horizontal/vertical otherwise — no skipped cells.
		for ci = 2, math.min(draw_n, #path) do
			local prev = path[ci - 1]
			local cur = path[ci]
			local dx = cur[1] - prev[1]
			local dy = cur[2] - prev[2]
			local ch: string
			if dy ~= 0 and dx ~= 0 then
				ch = if dx * dy > 0 then "╲" else "╱"
			elseif dy ~= 0 then
				ch = "│"
			else
				ch = "─"
			end
			local open: string
			if failed and lit then
				open = SGR_BOLD[C.bright_red]
			elseif lit then
				if ci == pulse_i or ci == pulse_i + 1 then
					ch = "●"
					open = SGR_BOLD[C.bright_white]
				else
					-- Continuous dotted spine (same glyph on every cell).
					ch = "•"
					open = SGR_BOLD[C.bright_green]
				end
			elseif drawing then
				open = SGR_BOLD[C.bright_cyan]
			else
				ch = "·"
				open = SGR[C.bright_black]
			end
			put(cells, cur[1], cur[2], open, ch, cols, rows)
			-- Fill previous cell too when only y changed after a long x-run feel:
			-- already continuous via full Bresenham occupancy.
		end
	end

	-- Comet on active edge.
	if not failed and n >= 2 and pts[active_i] then
		local from_i = if active_i > 1 then active_i - 1 else 1
		local to_i = if active_i > 1 then active_i else math.min(2, n)
		if from_i ~= to_i and pts[from_i] and pts[to_i] then
			local path = bresenham_cells(pts[from_i][1], pts[from_i][2], pts[to_i][1], pts[to_i][2])
			local len = #path
			if len >= 2 then
				local head_u = (t / 1.1) % 1.0
				local hi = 1 + math.floor(head_u * (len - 1))
				hi = math.clamp(hi, 1, len)
				for k = 0, 4 do
					local bi = hi - k
					if bi >= 1 then
						local p = path[bi]
						local open = if k == 0 then SGR_BOLD[C.bright_cyan] elseif k < 2 then SGR_BOLD[C.bright_yellow] else SGR[C.yellow]
						local ch = if k == 0 then "@" elseif k < 2 then "*" else "-"
						put(cells, p[1], p[2], open, ch, cols, rows)
					end
				end
			end
		end
	end

	local nova_set: { [number]: boolean } = {}
	if type(opts.nova) == "table" then
		for _, idx in ipairs(opts.nova) do
			if type(idx) == "number" then
				nova_set[idx] = true
			end
		end
	end
	local nova_age = if type(opts.nova_t0) == "number" then math.max(0, t - opts.nova_t0) else 0

	for i, st in ipairs(steps) do
		local p = pts[i]
		if p ~= nil then
			local x, y = p[1], p[2]
			local label = short_label(if type(st.label) == "string" then st.label else ("s" .. tostring(i)), compact)
			local kind = if st.done then "done" elseif st.active then "active" else "pending"
			local burst = nova_set[i] == true and not failed

			if kind == "done" then
				local open = if failed then SGR_BOLD[C.bright_red] else SGR_BOLD[C.bright_green]
				put(cells, x, y, open, "●", cols, rows)
			elseif kind == "active" then
				if failed then
					put(cells, x, y, SGR_BOLD[C.bright_red], "●", cols, rows)
				elseif compact then
					local pulse = 0.5 + 0.5 * math.sin(t * 6.0)
					put(cells, x, y, SGR_BOLD[C.bright_white], if pulse > 0.5 then "✦" else "★", cols, rows)
				else
					local pulse = 0.5 + 0.5 * math.sin(t * 6.0)
					local core = if pulse > 0.5 then "✦" else "★"
					local open = SGR_BOLD[C.bright_white]
					local arm = SGR_BOLD[C.bright_cyan]
					put(cells, x, y, open, core, cols, rows)
					put(cells, x - 1, y, arm, "━", cols, rows)
					put(cells, x + 1, y, arm, "━", cols, rows)
					put(cells, x, y - 1, arm, "┃", cols, rows)
					put(cells, x, y + 1, arm, "┃", cols, rows)
				end
			else
				put(cells, x, y, SGR[C.white], "○", cols, rows)
			end

			if burst and nova_age < 0.7 and not compact then
				for p_i = 0, 7 do
					local a = p_i * (math.pi * 2 / 8)
					local dist = (4 + hash01(p_i) * 2) * nova_age
					if dist > 0 then
						put(
							cells,
							x + math.cos(a) * dist,
							y + math.sin(a) * dist * 0.45,
							SGR_BOLD[C.bright_yellow],
							"*",
							cols,
							rows
						)
					end
				end
			end

			-- Labels: under star when short (shared baseline); below when tall.
			local lx: number
			local ly: number
			if compact then
				-- Label on the final canvas row (stars sit on rows-1).
				ly = rows
				lx = x - #label / 2
				lx = math.clamp(lx, 1, math.max(1, cols - #label + 1))
			else
				ly = y + 2
				if ly > rows then
					ly = y - 2
				end
				ly = math.clamp(ly, 1, rows)
				lx = x - #label / 2
				lx = math.clamp(lx, 1, math.max(1, cols - #label + 1))
			end
			local lopen = if kind == "done"
				then (if failed then SGR[C.red] else SGR_BOLD[C.green])
				elseif kind == "active" then (if failed then SGR_BOLD[C.bright_red] else SGR_BOLD[C.bright_cyan])
				else SGR[C.bright_black]
			for ci = 1, #label do
				local px = lx + ci - 1
				if px >= 1 and px <= cols then
					put(cells, px, ly, lopen, string.sub(label, ci, ci), cols, rows)
				end
			end
		end
	end

	local lines = sc.line_buf
	for y = 1, rows do
		lines[y] = row_to_string(cells[y], sc.parts)
	end
	return table.concat(lines, "\n")
end

return M
