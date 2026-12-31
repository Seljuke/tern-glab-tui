export const WORKER_COMMAND_SCOPE = [
	"Stay in the assigned worktree. Each shell has private processes and temporary files. Internet and local Docker are shared.",
	"Start and stop your own child in the same command: save $! and use that PID in an EXIT trap. If a port is busy, choose another. Never kill by name, pattern, port or process group.",
	"Before deleting, resetting or stopping anything, check the exact path or resource ID. Clean up only files and containers you created for this task. Keep the assigned Compose project. Never prune shared resources, discard existing changes or mount other host paths. If ownership is unclear, leave it alone and report the blocker.",
].join(" ");

const PROCESS = "swarm: do not stop processes by name, port or group. Use the saved PID of a child you started in this command, or choose a free port.";
const DOCKER = "swarm: Docker is shared. Stop only containers you started, by their recorded IDs. Do not prune or remove volumes.";
const TREE = "swarm: this cleanup could discard existing work. Inspect the worktree first and remove only specific files you created for this task.";

/** Catch common mistakes at dispatch, not a shell parser or an isolation boundary. */
export function unsafeCleanupReason(command: unknown): string | undefined {
	if (typeof command !== "string" || !/\b(?:pkill|killall|kill|fuser|docker|git|rm)\b/.test(command)) return;
	// A quoted example in a search, commit message or test is not a command.
	const plain = command.replace(/\\\n|'[^']*'|"(?:\\.|[^"\\])*"/g, text =>
		text[0] === "\\" ? "" : text.startsWith('"$(') ? "$(...)" : "_");
	for (const part of plain.split(/[;&|\n]/)) {
		const words = part.trim().split(/\s+/);
		let i = 0;
		while (/^(?:[\w]+=|(?:command|exec|sudo|env|then|do|xargs)$)/.test(words[i] ?? "")) i++;
		const tool = words[i]?.split("/").pop();
		const args = words.slice(i + 1);
		if (args[0] === "--help" || args[0] === "--version") continue;
		if (tool === "pkill" || tool === "killall" || (tool === "fuser" && args.some(a => /^-[^-]*k|^--kill$/.test(a)))) return PROCESS;
		if (tool === "kill" && (words[0] === "xargs" || args.some(a => a === "0" || a.startsWith("$(") || a.startsWith("`")) || /^-\d+$/.test(args.at(-1) ?? ""))) return PROCESS;
		if (tool === "docker" || tool === "docker-compose") {
			if (args.includes("prune") || (args.includes("down") && args.some(a => a === "--volumes" || /^-[^-]*v/.test(a)))) return DOCKER;
			if (args.some(a => /^(?:rm|stop|kill|rmi)$/.test(a)) && args.some(a => a.startsWith("$(") || a.startsWith("`"))) return DOCKER;
		}
		if (tool === "git" && args[0] === "reset" && args.includes("--hard")) return TREE;
		if (tool === "git" && args[0] === "clean" && !args.some(a => a === "--dry-run" || /^-[^-]*n/.test(a))) return TREE;
		if (tool === "rm" && args.some(a => a === "--recursive" || /^-[^-]*[rR]/.test(a)) && args.some(a => /^(?:\.{1,2}|~|\/|(?:\.\.?\/|~\/|\/)?\*)$/.test(a))) return TREE;
	}
}
