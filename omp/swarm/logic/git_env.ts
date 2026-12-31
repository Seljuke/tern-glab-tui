/** Cleared git location vars (same list as plugin/lib/git_argv.luau). */

export const GIT_UNSET_VARS = [
	"GIT_DIR",
	"GIT_WORK_TREE",
	"GIT_COMMON_DIR",
	"GIT_OBJECT_DIRECTORY",
	"GIT_INDEX_FILE",
	"GIT_NAMESPACE",
	"GIT_ALTERNATE_OBJECT_DIRECTORIES",
] as const;

export function cleanGitEnv(
	base: NodeJS.ProcessEnv = process.env,
): NodeJS.ProcessEnv {
	const env: NodeJS.ProcessEnv = { ...base, GIT_TERMINAL_PROMPT: "0" };
	for (const k of GIT_UNSET_VARS) {
		delete env[k];
	}
	return env;
}
