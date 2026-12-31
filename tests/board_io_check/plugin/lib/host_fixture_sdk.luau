--!strict
-- Drive the production host's IPC and one-shot timers without a real agent.
-- Filesystem access still goes through the installed Tern SDK.
local M = {}
local clock = 0
local hooks: { [string]: (...any) -> any } = {}
local timers: { [any]: boolean } = {}

M.tern = setmetatable({
	block = { define = function() end },
	on = function(name: string, fn: (...any) -> any) hooks[name] = fn end,
	now = function() return clock end,
	timer = function(ms: number, fn: () -> ())
		local timer = { due = clock + ms, run = fn }
		timers[timer] = true
		return { cancel = function() timers[timer] = nil end }
	end,
}, { __index = tern })

function M.emit(name: string, ev: any?)
	return hooks[name](ev)
end

function M.tick(ms: number?)
	clock += ms or 1000
	local due = {}
	for timer in timers do
		if timer.due <= clock then
			table.insert(due, timer)
		end
	end
	for _, timer in due do
		if timers[timer] then
			timers[timer] = nil
			timer.run()
		end
	end
end

function M.has_timer(): boolean
	return next(timers) ~= nil
end

return M
