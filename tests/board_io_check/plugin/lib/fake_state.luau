--!strict
-- Shared mutable state for the board-io harness fakes. Module-level
-- tables (not _G, which is read-only in the Tern sandbox) hold the
-- injected REST/GraphQL behaviour and call logs; the harness host
-- resets this table between scenarios.

local M: { [string]: any } = {
	pin_path = nil,
	pin_id = nil,
	rest = { calls = {}, handlers = {} },
	gq = { calls = {}, queue = {} },
}

function M.reset()
	M.pin_path = nil
	M.pin_id = nil
	M.rest = { calls = {}, handlers = {} }
	M.gq = { calls = {}, queue = {} }
end

return M
