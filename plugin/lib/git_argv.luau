--!strict
-- Git argv that drops inherited repository-location variables.
-- tern.process opts.env only adds variables. An empty GIT_DIR is not an
-- unset: git treats it as a repository path and fails. Do not clear
-- GIT_CONFIG_GLOBAL or GIT_CONFIG_SYSTEM; the harness and the user
-- depend on them.

local M = {}

local UNSET = {
	"GIT_DIR",
	"GIT_WORK_TREE",
	"GIT_COMMON_DIR",
	"GIT_OBJECT_DIRECTORY",
	"GIT_INDEX_FILE",
	"GIT_NAMESPACE",
	"GIT_ALTERNATE_OBJECT_DIRECTORIES",
}

local ENV_BIN = "/usr/bin/env"

local function build(bin: string, args: { string }, trusted: boolean): { string }
	local argv: { string } = { ENV_BIN }
	for _, name in UNSET do
		table.insert(argv, "-u")
		table.insert(argv, name)
	end
	-- Git can dispatch an inherited git-remote-https instead of its own
	-- helper without changing any of the configured or effective URLs.
	if trusted then
		table.insert(argv, "-u")
		table.insert(argv, "GIT_EXEC_PATH")
	end
	table.insert(argv, bin)
	for _, arg in args do
		table.insert(argv, arg)
	end
	return argv
end

function M.argv(bin: string, args: { string }): { string }
	return build(bin, args, false)
end

function M.trusted_argv(bin: string, args: { string }): { string }
	return build(bin, args, true)
end

return M
