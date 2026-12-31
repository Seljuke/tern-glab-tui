--!strict
-- The fixture substitutes only tern.fetch; all operation validation and
-- GraphQL response handling belong to the real adapter.
local state = require("./fake_state")

local function fetch(_url: string, opts: any, cb: any)
	local req = tern.json.decode(opts.body)
	local _, op = string.match(req.query, "^%s*(%a+)%s+(%w+)")
	local s = state.gq
	local function reply(status: number, payload: any)
		cb({ status = status, body = tern.json.encode(payload) })
	end
	if op == "workItemIdentity" then
		local vars = req.variables
		local item = {
			id = "gid://gitlab/WorkItem/" .. tostring(501000 + tonumber(vars.iid)),
			iid = vars.iid,
			project = { id = "gid://gitlab/Project/501", fullPath = vars.fullPath },
		}
		if s.on_identity ~= nil then
			s.on_identity(item)
		end
		s.identity = item
		reply(200, { data = { namespace = { workItem = item } } })
	elseif op == "workItemStatus" or op == "workItemStatusLegacy" then
		if s.on_status ~= nil then
			s.on_status(op, req.variables, reply)
		else
			reply(200, { errors = { { message = "Status not available" } } })
		end
	elseif op == "workItemUpdate" then
		local call = { op = op, input = req.variables.input, identity = s.identity }
		table.insert(s.calls, call)
		local responder = table.remove(s.queue, 1)
		if responder ~= nil then
			responder(reply, call)
		else
			reply(200, { data = { workItemUpdate = { errors = { "Update rejected" } } } })
		end
	else
		error("Unexpected GraphQL operation")
	end
end

return { tern = { json = tern.json, fetch = fetch } }
