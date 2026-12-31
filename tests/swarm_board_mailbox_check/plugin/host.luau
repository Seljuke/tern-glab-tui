--!strict
-- Pure mailbox parse/confirm fixtures (swarm_board_mailbox.luau).
-- Mirrors omp/swarm/logic/mailbox.ts parseMailboxPayload /
-- validateMailboxRequest semantics: strict shape, <=24, <=4 KiB,
-- whole rejection, launch-scoped subset confirmation.

local mailbox = require("./lib/swarm_board_mailbox")

local function report_dir(): string
	local env = tern.getenv("SWARM_BOARD_MAILBOX_REPORT")
	if type(env) == "string" and env ~= "" and string.sub(env, 1, 1) == "/" then
		return env
	end
	return "/tmp/swarm-board-mailbox-report"
end

local REPORT = report_dir()
local fails = 0
local lines: { string } = {}

local function ok(name: string, cond: boolean, detail: string?)
	if cond then
		table.insert(lines, "PASS " .. name)
	else
		fails += 1
		table.insert(lines, "FAIL " .. name .. (if detail then (" — " .. detail) else ""))
	end
end

local function set_eq(list: any, expected: { number }): boolean
	if type(list) ~= "table" or #list ~= #expected then
		return false
	end
	for _, v in expected do
		local found = false
		for _, x in list do
			if x == v then
				found = true
			end
		end
		if not found then
			return false
		end
	end
	return true
end

-- Happy paths.
local r1 = mailbox.parse_mailbox_payload('{"v":1,"iids":[156,158,160]}')
ok("parse basic", r1 ~= nil and r1.v == 1 and set_eq(r1.iids, { 156, 158, 160 }), "got " .. tostring(r1))
local r2 = mailbox.parse_mailbox_payload('{"v":1,"iids":[156,160],"terminal":true}')
ok("parse terminal", r2 ~= nil and r2.terminal == true and set_eq(r2.iids, { 156, 160 }))
ok("reject unsorted stored snapshot", mailbox.parse_mailbox_payload('{"v":1,"iids":[160,156]}') == nil)
ok("reject unsorted terminal snapshot", mailbox.parse_mailbox_payload('{"v":1,"iids":[160,156],"terminal":true}') == nil)
ok("reject descending only", mailbox.parse_mailbox_payload('{"v":1,"iids":[158,156]}') == nil)
local r3 = mailbox.parse_mailbox_payload('{"v":1,"iids":[11]}')
ok("parse single", r3 ~= nil and set_eq(r3.iids, { 11 }))

-- Whole rejection: shape.
ok("reject wrong version", mailbox.parse_mailbox_payload('{"v":2,"iids":[11]}') == nil)
ok("reject missing v", mailbox.parse_mailbox_payload('{"iids":[11]}') == nil)
ok("reject missing iids", mailbox.parse_mailbox_payload('{"v":1}') == nil)
ok("reject extra key", mailbox.parse_mailbox_payload('{"v":1,"iids":[11],"host":"x"}') == nil)
ok("reject terminal false", mailbox.parse_mailbox_payload('{"v":1,"iids":[11],"terminal":false}') == nil)
ok("reject terminal string", mailbox.parse_mailbox_payload('{"v":1,"iids":[11],"terminal":"true"}') == nil)
ok("reject empty non-terminal iids", mailbox.parse_mailbox_payload('{"v":1,"iids":[]}') == nil)
local close_only = mailbox.parse_mailbox_payload('{"terminal":true,"iids":[],"v":1}')
ok("accept terminal empty as close-only", close_only ~= nil and close_only.close_only == true
	and close_only.terminal == true and type(close_only.iids) == "table" and #close_only.iids == 0)
ok("reject terminal false empty", mailbox.parse_mailbox_payload('{"v":1,"iids":[],"terminal":false}') == nil)
ok("reject dup iids", mailbox.parse_mailbox_payload('{"v":1,"iids":[11,11]}') == nil)
ok("reject zero iid", mailbox.parse_mailbox_payload('{"v":1,"iids":[0]}') == nil)
ok("reject negative iid", mailbox.parse_mailbox_payload('{"v":1,"iids":[-1]}') == nil)
ok("reject float iid", mailbox.parse_mailbox_payload('{"v":1,"iids":[1.5]}') == nil)
ok("reject string iid", mailbox.parse_mailbox_payload('{"v":1,"iids":["11"]}') == nil)
ok("reject array top", mailbox.parse_mailbox_payload('[1,2]') == nil)
ok("reject null", mailbox.parse_mailbox_payload('null') == nil)
ok("reject empty string", mailbox.parse_mailbox_payload('') == nil)
ok("reject nil input", mailbox.parse_mailbox_payload(nil) == nil)
ok("reject truncated", mailbox.parse_mailbox_payload('{"v":1,"iids":[11') == nil)
ok("reject trailing garbage", mailbox.parse_mailbox_payload('{"v":1,"iids":[11]}x') == nil)
ok("reject dup key", mailbox.parse_mailbox_payload('{"v":1,"v":1,"iids":[11]}') == nil)
ok("reject bad json", mailbox.parse_mailbox_payload('not json') == nil)
local big = '{"v":1,"iids":['
for i = 1, 25 do
	big = big .. (if i > 1 then "," else "") .. tostring(i)
end
big = big .. ']}'
ok("reject 25 iids", mailbox.parse_mailbox_payload(big) == nil)
local ok24 = '{"v":1,"iids":['
for i = 1, 24 do
	ok24 = ok24 .. (if i > 1 then "," else "") .. tostring(i)
end
ok24 = ok24 .. ']}'
ok("accept 24 iids", mailbox.parse_mailbox_payload(ok24) ~= nil)
local minimal = '{"v":1,"iids":[11]}'
local byte_boundary = minimal .. string.rep(" ", 4096 - #minimal)
ok("reject 4097 byte valid-shape payload", mailbox.parse_mailbox_payload(byte_boundary .. " ") == nil)
ok("accept padded 4096 boundary", mailbox.parse_mailbox_payload(byte_boundary) ~= nil)

-- Strict JSON tokens: non-JSON numbers and non-JSON whitespace
-- must be rejected wholly (host gate relies on this).
ok("reject leading-zero version", mailbox.parse_mailbox_payload('{"v":01,"iids":[11]}') == nil)
ok("reject trailing-dot iid", mailbox.parse_mailbox_payload('{"v":1,"iids":[11.]}') == nil)
ok("reject leading-zero iid", mailbox.parse_mailbox_payload('{"v":1,"iids":[011]}') == nil)
ok("reject exponent-less e", mailbox.parse_mailbox_payload('{"v":1,"iids":[1e]}') == nil)
ok("reject plus sign", mailbox.parse_mailbox_payload('{"v":1,"iids":[+11]}') == nil)
ok("reject hex iid", mailbox.parse_mailbox_payload('{"v":1,"iids":[0x11]}') == nil)
ok("reject NaN iid", mailbox.parse_mailbox_payload('{"v":1,"iids":[NaN]}') == nil)
ok("reject VT whitespace", mailbox.parse_mailbox_payload('{"v":1,\11"iids":[11]}') == nil)
ok("reject FF whitespace", mailbox.parse_mailbox_payload('{"v":1,\12"iids":[11]}') == nil)
ok("accept tab/newline whitespace", mailbox.parse_mailbox_payload('{\n"v":\t1,\r"iids":[11]\n}') ~= nil)
ok("reject non-integer version spelling", mailbox.parse_mailbox_payload('{"v":1.0,"iids":[11]}') == nil)
ok("reject exponent iid", mailbox.parse_mailbox_payload('{"v":1,"iids":[11e0]}') == nil)
ok("reject overflowing number", mailbox.parse_mailbox_payload('{"v":1,"iids":[1e999]}') == nil)
ok("reject iid beyond exact integer range", mailbox.parse_mailbox_payload('{"v":1,"iids":[9007199254740992]}') == nil)
local max_iid = mailbox.parse_mailbox_payload('{"v":1,"iids":[9007199254740991]}')
ok("accept largest exact iid without rounding", max_iid ~= nil and max_iid.iids[1] == 9007199254740991)

-- Bounded shape: nested structures and depth are rejected.
ok("reject nested object value", mailbox.parse_mailbox_payload('{"v":1,"iids":[11],"meta":{"x":1}}') == nil)
ok("reject nested iids", mailbox.parse_mailbox_payload('{"v":1,"iids":[[11]]}') == nil)
ok("reject object in iids", mailbox.parse_mailbox_payload('{"v":1,"iids":[{"iid":11}]}') == nil)
ok("reject nested v", mailbox.parse_mailbox_payload('{"v":{"x":1},"iids":[11]}') == nil)
local escaped_ok, escaped_value = pcall(mailbox.parse_mailbox_payload, '{"v":1,"iids":[11],"\\uFFFF":true}')
ok("reject escaped unsupported key without raising", escaped_ok and escaped_value == nil)
ok("reject string iids", mailbox.parse_mailbox_payload('{"v":1,"iids":"11"}') == nil)
ok("reject bool iids", mailbox.parse_mailbox_payload('{"v":1,"iids":true}') == nil)
ok("reject deeply nested extra", mailbox.parse_mailbox_payload('{"v":1,"iids":[11],"x":[[[[1]]]]}') == nil)
ok("reject terminal 1", mailbox.parse_mailbox_payload('{"v":1,"iids":[11],"terminal":1}') == nil)
ok("reject terminal string", mailbox.parse_mailbox_payload('{"v":1,"iids":[11],"terminal":"true"}') == nil)
ok("reject single-quoted", mailbox.parse_mailbox_payload("{'v':1,'iids':[11]}") == nil)
ok("reject unquoted key", mailbox.parse_mailbox_payload('{v:1,"iids":[11]}') == nil)

-- Launch confirmation: every iid must be in the confirmed subset.
local launch = { host = "gitlab.mock.local", project_id = 501, iids = { 156, 158, 160 } }
local c1 = mailbox.confirm_launch_mailbox('{"v":1,"iids":[156,158]}', launch)
ok("confirm subset ok", c1 ~= nil and set_eq(c1.iids, { 156, 158 }))
ok("confirm carries host", c1 ~= nil and c1.host == "gitlab.mock.local")
ok("confirm carries project_id", c1 ~= nil and c1.project_id == 501)
ok("confirm foreign iid rejects wholly", mailbox.confirm_launch_mailbox('{"v":1,"iids":[156,999]}', launch) == nil)
ok("confirm empty launch subset rejects", mailbox.confirm_launch_mailbox('{"v":1,"iids":[156]}', { iids = {} }) == nil)
ok("confirm nil launch rejects", mailbox.confirm_launch_mailbox('{"v":1,"iids":[156]}', nil) == nil)
ok("confirm malformed rejects", mailbox.confirm_launch_mailbox('{"v":1,"iids":[156,]}', launch) == nil)
local c_close = mailbox.confirm_launch_mailbox('{"v":1,"iids":[],"terminal":true}', { iids = {} })
ok("confirm close-only with empty subset", c_close ~= nil and c_close.close_only == true)
ok("confirm unsorted rejects", mailbox.confirm_launch_mailbox('{"v":1,"iids":[158,156]}', launch) == nil)

-- File naming.
ok("filename hex ok", mailbox.mailbox_file_name("deadbeefcafef00d") == "deadbeefcafef00d.mailbox.json")
ok("filename too short", mailbox.mailbox_file_name("abc") == nil)
ok("filename non-hex", mailbox.mailbox_file_name("zzzzzzzz") == nil)
ok("filename slash", mailbox.mailbox_file_name("dead/beef") == nil)
ok("filename nil", mailbox.mailbox_file_name(nil) == nil)

pcall(function()
	tern.fs.mkdir(REPORT, true)
end)
pcall(function()
	tern.fs.write(REPORT .. "/report.txt", table.concat(lines, "\n") .. "\n")
end)
pcall(function()
	tern.fs.write(REPORT .. "/done.txt", tostring(fails))
end)

tern.block.define("check", {
	init = function(_cx, _args, _saved)
		return {}
	end,
	view = function(_state, _cx)
		return { main = { type = "box", children = {} } }
	end,
})
