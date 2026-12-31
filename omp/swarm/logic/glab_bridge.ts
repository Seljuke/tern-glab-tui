/**
 * Worker `glab` broker: parse a single read-only invocation and approve it before the
 * worker extension runs it on the host with the user's credentials.
 */

export type GlabFilter = { kind: "head" | "tail"; lines: number };
export type GlabParse =
	| { kind: "none" }
	| { kind: "glab"; argv: string[]; filter?: GlabFilter }
	| { kind: "unsupported"; reason: string };
export type GlabApproval = { allow: boolean; reason?: string };

const READ_COMMANDS: Record<string, readonly string[]> = {
	issue: ["view", "list"],
	mr: ["view", "list", "diff", "commits", "pipelines"],
	ci: ["status", "list", "get", "trace", "view"],
	pipeline: ["list", "view", "status"],
	repo: ["view", "list"],
	auth: ["status"],
	release: ["list", "view"],
	label: ["list"],
	user: ["view"],
};
const API_METHOD_FLAGS: Record<string, true> = { "-X": true, "--method": true };
const API_BODY_FLAGS: Record<string, true> = {
	"-f": true, "--field": true, "-F": true, "--raw-field": true, "--input": true, "-d": true, "--data": true,
};
const OUTPUT_FLAGS: Record<string, true> = { "--output": true, "-o": true, "--web": true, "-w": true };

function glabWord(word: string): boolean {
	return word === "glab" || /^\/(?:usr\/)?(?:local\/)?bin\/glab$/.test(word);
}

// A flag may be a value or positional argument. Only accept help with a
// command path, then invoke the dedicated help command rather than the target.
function glabHelpArgv(argv: readonly string[]): string[] | false | undefined {
	const helpCommand = argv[1] === "help";
	const helpFlag = argv.findIndex((arg, i) => i > 0 && (arg === "--help" || arg === "-h"));
	if (!helpCommand && helpFlag < 0) return;
	const normalized = [argv[0]!, "help"];
	for (let i = 1; i < argv.length; i++) {
		if (i === helpFlag || (i === 1 && helpCommand)) continue;
		const part = argv[i]!;
		if (part.startsWith("-")) return false;
		normalized.push(part);
	}
	return normalized;
}

function tokenize(segment: string): string[] | undefined {
	const words: string[] = [];
	let current = "";
	let quote: "'" | '"' | null = null;
	let escaped = false;
	let started = false;
	for (let i = 0; i < segment.length; i++) {
		const ch = segment[i]!;
		if (escaped) {
			current += ch;
			escaped = false;
			continue;
		}
		if (quote) {
			if (ch === quote) quote = null;
			else if (ch === "\\" && quote === '"') escaped = true;
			else current += ch;
			continue;
		}
		if (ch === "'" || ch === '"') {
			quote = ch;
			started = true;
			continue;
		}
		if (ch === "\\") {
			escaped = true;
			started = true;
			continue;
		}
		if (/\s/.test(ch)) {
			if (started) {
				words.push(current);
				current = "";
				started = false;
			}
			continue;
		}
		current += ch;
		started = true;
	}
	if (escaped || quote) return;
	if (started) words.push(current);
	return words;
}

type Piece = { text: string; op: "&&" | "||" | "|" | ";" | "&" | undefined };

function splitOperators(input: string): Piece[] | undefined {
	const pieces: Piece[] = [];
	let current = "";
	let quote: "'" | '"' | null = null;
	let escaped = false;
	const push = (op: Piece["op"]) => {
		pieces.push({ text: current, op });
		current = "";
	};
	for (let i = 0; i < input.length; i++) {
		const ch = input[i]!;
		if (escaped) {
			current += ch;
			escaped = false;
			continue;
		}
		if (quote) {
			current += ch;
			if (ch === quote) quote = null;
			else if (ch === "\\" && quote === '"') escaped = true;
			continue;
		}
		if (ch === "'" || ch === '"') {
			quote = ch;
			current += ch;
			continue;
		}
		if (ch === "\\") {
			escaped = true;
			current += ch;
			continue;
		}
		const two = input.slice(i, i + 2);
		if (two === "&&" || two === "||") {
			push(two);
			i++;
			continue;
		}
		if (ch === "|" || ch === ";" || ch === "&") {
			push(ch);
			continue;
		}
		if (ch === "`" || ch === ">" || ch === "<" || ch === "\n" || ch === "\r" || ch === "$") {
			return;
		}
		if (ch === "(" || ch === ")") return;
		current += ch;
	}
	if (escaped || quote) return;
	push(undefined);
	return pieces;
}

function parseFilter(segment: string): GlabFilter | undefined {
	const match = /^(head|tail)(?:\s+(?:-n\s*)?(\d+))?$/.exec(segment.trim());
	if (!match) return;
	const lines = match[2] === undefined ? 10 : Number(match[2]);
	if (!Number.isSafeInteger(lines) || lines < 0 || lines > 10_000) return;
	return { kind: match[1] as "head" | "tail", lines };
}

/** Recognize a standalone glab invocation (or a simple head/tail pipeline). */
export function parseGlabCommand(raw: unknown): GlabParse {
	if (typeof raw !== "string") return { kind: "none" };
	let command = raw.trim();
	if (!command) return { kind: "none" };
	command = command.replace(/\s*2>&1\b/g, "");
	const pieces = splitOperators(command);
	if (!pieces) {
		return /\bglab\b/.test(command)
			? { kind: "unsupported", reason: "swarm: run glab as a standalone command so the orchestrator can broker it." }
			: { kind: "none" };
	}
	const meaningful = pieces.filter(piece => piece.text.trim() !== "");
	if (!meaningful.length) return { kind: "none" };
	const firstTokens = tokenize(meaningful[0]!.text.trim());
	if (!firstTokens?.length) return { kind: "none" };
	if (!glabWord(firstTokens[0]!)) {
		const mentions = pieces.some(piece => tokenize(piece.text.trim())?.some(glabWord));
		if (mentions && meaningful.some(piece => piece.op && piece.op !== "|")) {
			return { kind: "unsupported", reason: "swarm: run glab as a standalone command so the orchestrator can broker it." };
		}
		return { kind: "none" };
	}
	if (meaningful.length !== 1 && meaningful.length !== 2) {
		return { kind: "unsupported", reason: "swarm: glab pipelines may only filter with head or tail." };
	}
	const argv = glabHelpArgv(firstTokens) || firstTokens;
	const firstOp = meaningful[0]!.op;
	if (meaningful.length === 2) {
		if (firstOp !== "|") {
			return { kind: "unsupported", reason: "swarm: run glab as a standalone command so the orchestrator can broker it." };
		}
		const filter = parseFilter(meaningful[1]!.text);
		if (!filter) {
			return { kind: "unsupported", reason: "swarm: glab pipelines may only filter with head or tail." };
		}
		const approval = glabInvocationAllowed(argv);
		if (!approval.allow) return { kind: "unsupported", reason: approval.reason ?? "swarm: glab call rejected." };
		return { kind: "glab", argv, filter };
	}
	if (firstOp !== undefined) {
		return { kind: "unsupported", reason: "swarm: run glab as a standalone command so the orchestrator can broker it." };
	}
	return { kind: "glab", argv };
}

/** Programmatic safety review performed by the orchestrator before a worker's glab call. */
export function glabInvocationAllowed(argv: readonly string[]): GlabApproval {
	if (!argv.length || !glabWord(argv[0]!)) {
		return { allow: false, reason: "swarm: only glab calls can be brokered." };
	}
	const args = argv.slice(1);
	if (!args.length) return { allow: false, reason: "swarm: glab needs a read-only subcommand." };
	if (args.some(arg => OUTPUT_FLAGS[arg])) {
		return { allow: false, reason: "swarm: glab output/web flags are not allowed for workers." };
	}
	const help = glabHelpArgv(argv);
	if (help) return { allow: true };
	if (args[0] === "--version" || args[0] === "version") return { allow: true };
	if (args[0]!.startsWith("-")) {
		return { allow: false, reason: "swarm: put the glab subcommand first for broker review." };
	}
	const readApproval = help === false
		? { allow: false, reason: "swarm: ask for glab help using only the command path." }
		: { allow: true };
	if (args[0] === "api") {
		for (let i = 1; i < args.length; i++) {
			const arg = args[i]!;
			if (API_BODY_FLAGS[arg] || arg.startsWith("--field=") || arg.startsWith("-f")) {
				return { allow: false, reason: "swarm: glab api may only issue GET requests." };
			}
			let method: string | undefined;
			if (API_METHOD_FLAGS[arg]) method = args[i + 1];
			else if (arg.startsWith("--method=")) method = arg.slice("--method=".length);
			else if (arg.startsWith("-X") && arg.length > 2) method = arg.slice(2);
			if (method && method.toUpperCase() !== "GET") {
				return { allow: false, reason: "swarm: glab api may only issue GET requests." };
			}
		}
		return readApproval;
	}
	const actions = READ_COMMANDS[args[0]!];
	if (!actions) return { allow: false, reason: `swarm: glab ${args[0]} is not a read-only command approved for workers.` };
	const action = args[1];
	if (!action || action.startsWith("-") || !actions.includes(action)) {
		return { allow: false, reason: `swarm: glab ${args[0]} ${action ?? ""} is not a read-only command approved for workers.`.trim() };
	}
	return readApproval;
}
