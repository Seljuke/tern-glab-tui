/** Test doubles for omp around the real extension. Import this before anything that loads ../index. */
import { mock } from "bun:test";
import { spawnSync } from "child_process";
import * as fs from "fs";
import * as os from "os";
import * as path from "path";
import { cleanGitEnv } from "./git_env";
import type { JudgeRequest } from "./judge";
import { reviewAreas, type ReviewArea } from "./types";

export const INDEX = path.join(import.meta.dir, "..", "index.ts");
// The real SDK schema is supplied at test time, not installed by this plugin.
const sdk = process.env.SWARM_TEST_ZOD ? await import(process.env.SWARM_TEST_ZOD) : undefined;

export type JudgeReply = {
	provider: string; model: string; api: string;
	answers: Record<string, { type: string; choice: string; confidence: number; probabilities: Record<string, number> }>;
};
/** Answer every question from its own ballot. "ok" is the approving choice of each one. */
export function opinion(request: JudgeRequest, choose: string | ((key: string) => string) = "ok"): JudgeReply {
	return {
		provider: "fixture", model: "judge", api: "fixture",
		answers: Object.fromEntries(Object.entries(request.questions).map(([key, question]) => {
			const options = Object.keys(question.criteria);
			const wanted = typeof choose === "function" ? choose(key) : choose;
			const choice = wanted === "ok" ? options[0]! : wanted;
			return [key, { type: "choice", choice, confidence: 1, probabilities: Object.fromEntries(options.map(o => [o, Number(o === choice)])) }];
		})),
	};
}
export function useJudge(judge: (request: JudgeRequest) => unknown = request => opinion(request)) {
	mock.module("@oh-my-pi/pi-coding-agent/judgment", () => ({ resolveJudge: () => ({ judge }) }));
}

export type Scope = Record<string, unknown> & { listeners: Map<string, (n: unknown) => void> };
export const omp: { scope?: Scope; writes: string[] } = { writes: [] };
mock.module("@oh-my-pi/pi-coding-agent/config/settings", () => ({
	findScopedSettings: (cwd?: string) => omp.scope ?? (cwd === undefined ? { "task.maxConcurrency": 999 } : undefined),
}));
mock.module("@oh-my-pi/pi-coding-agent/config/registry", () => ({
	lookup: (key: string) => ({
		override: () => { if (key !== "task.structured") omp.writes.push(key); },
		get: (s: Scope) => s[key],
		listen: (s: Scope, cb: (n: unknown) => void) => {
			s.listeners.set(key, cb);
			return () => s.listeners.delete(key);
		},
	}),
}));
mock.module("@oh-my-pi/pi-coding-agent/edit", () => ({ EditTool: class EditTool {} }));
mock.module("@oh-my-pi/pi-coding-agent/edit/magic-sections", () => ({ splitMagicSections: () => [] }));
useJudge();
mock.module("@oh-my-pi/pi-coding-agent/utils/edit-mode", () => ({ resolveEditToolMode: () => "default" }));

// Import after installing omp's external-module doubles; the extension is real.
export const { default: swarmExtension } = await import("../index");

export const criteria = { accept: ["checked"] };
/** A single-issue stage that only reads. */
export const reads = { ...criteria, stage: "verify" };

export type Session = {
	agent: { kind: string; id: string; depth: number; parentId?: string };
	sessionManager: {
		getSessionId: () => string;
		getSessionFile: () => string;
		getHeader: () => { parentSession?: string; forkTrigger?: string };
	};
};
type Details = Record<string, unknown> & { error?: string; state?: string; ready?: string[]; worktrees?: { dir: string; issues: number[] }[] };
type ToolResult = { content: { text: string }[]; details: Details };
type ToolContent = { type: string; [key: string]: unknown };
type ToolResultEvent = {
	toolName?: string; toolCallId?: string; content?: ToolContent[]; details?: unknown; isError?: boolean;
};
type AgentEndEventInput = {
	messages?: { role?: string; stopReason?: string }[];
	willContinue?: boolean; awaitingAsyncWork?: boolean;
};
type Tool = {
	name: string;
	parameters: { safeParse?: (value: unknown) => { success: boolean; data?: unknown } };
	execute: (id: string, params: unknown, signal: unknown, update: unknown, ctx: unknown) => Promise<ToolResult>;
};
export type TaskItem = { name: string; task: string; outputSchema: { properties: Record<string, never>; required: string[] } };

export function bootSwarm(root: string, cwd: string, extraFlags: Record<string, unknown> = {}, session?: Session, load = swarmExtension) {
	const tools = new Map<string, Tool>();
	const handlers = new Map<string, (event: unknown, ctx: unknown) => unknown>();
	const events = new Map<string, (event: unknown) => unknown>();
	const commands = new Map<string, { description?: string; handler: (args: string, ctx: unknown) => unknown }>();
	const flags = new Map<string, unknown>([
		["swarm-state", path.join(root, "state.json")],
		["swarm-judge", true],
	]);
	for (const [key, value] of Object.entries(extraFlags)) {
		if (value === undefined) flags.delete(key);
		else flags.set(key, value);
	}
	const schema = { optional: () => schema, describe: () => schema };
	const parameter = () => schema;
	let heartbeat: (() => void) | undefined;
	const statuses = new Map<string, string | undefined>();
	const notifications: { message: string; type?: string }[] = [];
	const ui = {
		setStatus: (key: string, text: string | undefined) => { statuses.set(key, text); },
		notify: (message: string, type?: string) => { notifications.push({ message, type }); },
	};
	const mainControls = { idle: true, hasPendingMessages: false };
	const main = {
		agent: { kind: "main" }, cwd, setInterval: (tick: () => void) => { heartbeat = tick; return null; }, ui,
		isIdle: () => mainControls.idle, hasPendingMessages: () => mainControls.hasPendingMessages,
		modelRegistry: {}, sessionManager: { getSessionId: () => "main" }, ...session,
	};
	const messages: { text: string; options: unknown }[] = [];
	// omp gives every start its own tool call, and a repeated name a new agent id.
	const starts = new Map<string, { n: number; agent: string; call: string }>();
	const last = (id: string) => starts.get(id) ?? { n: 0, agent: id, call: `test-${id}` };
	const physicalEvent = (id: string, event: object) => ({ id: last(id).agent, parentToolCallId: last(id).call, index: 0, ...event });

	load({
		zod: sdk ?? { object: parameter, array: parameter, string: parameter, number: parameter, enum: parameter },
		pi: { settings: {} },
		on: (name: string, callback: (event: unknown, ctx: unknown) => unknown) => handlers.set(name, callback),
		events: { on: (name: string, callback: (event: unknown) => unknown) => {
			events.set(name, callback);
			return () => events.delete(name);
		} },
		getFlag: (name: string) => session?.agent.kind === "sub" ? undefined : flags.get(name),
		registerFlag: () => {},
		registerTool: (tool: Tool) => tools.set(tool.name, tool),
		registerCommand: (name: string, options: { description?: string; handler: (args: string, ctx: unknown) => unknown }) => {
			commands.set(name, options);
		},
		sendUserMessage: async (text: string, options: unknown) => { messages.push({ text, options }); },
	});

	const ctxFor = (kind = "main", sid = main.sessionManager.getSessionId()) =>
		({ ...main, agent: { kind }, sessionManager: { getSessionId: () => sid } });
	const call = (tool: string, params: unknown, kind = "main", sid = main.sessionManager.getSessionId()) =>
		tools.get(tool)!.execute(tool, params, undefined, undefined, ctxFor(kind, sid));
	return {
		start: () => handlers.get("session_start")!({}, main),
		messages, tools, events, handlers, main, mainControls, commands, statuses, notifications,
		command: (name: string, args = "") => commands.get(name)?.handler(args, main),
		beforeAgentStart: (systemPrompt: string[] = []) =>
			handlers.get("before_agent_start")?.({ type: "before_agent_start", reason: "prompt", prompt: "", systemPrompt }, main),
		heartbeat: () => heartbeat?.(),
		cancel: () => handlers.get("agent_end")!({ messages: [{ role: "assistant", stopReason: "aborted" }] }, main),
		agentEnd: (
			event: AgentEndEventInput = { messages: [{ role: "assistant", stopReason: "stop" }] },
			kind = "main",
			sid = main.sessionManager.getSessionId(),
		) => handlers.get("agent_end")!({ type: "agent_end", ...event }, ctxFor(kind, sid)),
		toolResult: (
			event: ToolResultEvent,
			kind = "main",
			sid = main.sessionManager.getSessionId(),
		) => handlers.get("tool_result")!({ type: "tool_result", ...event }, ctxFor(kind, sid)),
		nested: (id: string) => handlers.get("before_subagent_spawn")!({
			invocationKind: "task", spawnKey: "Grandchild", parentToolCallId: "subcall", itemIndex: 0,
		}, { ...main, agent: { kind: "sub", id } }),
		shutdown: () => handlers.get("session_shutdown")!({}, main),
		toolCall: (toolName: string, input: Record<string, unknown>, worker?: string) =>
			handlers.get("tool_call")!({ toolName, input }, worker ? { ...main, agent: { kind: "sub", id: worker } } : main),
		plan: (nodes: Record<string, unknown>[] = [{ id: "Verify", title: "Verify", needs: [], ...reads }]) => call("swarm_plan", { nodes }),
		status: async () => (await call("swarm_plan", { action: "status" })).details as unknown as {
			phase: string; ready: string[]; stages: { id: string; status: string; round: number }[];
			decisions: { id: string; round: number; source: string; why: string; agent?: string; options: string[] }[];
		},
		decide: (id: string, decision: string, reason?: string, kind?: string) => call("swarm_decide", { id, decision, reason }, kind),
		finalize: (keep?: { point: string; reason: string }[], kind?: string, sid?: string) => call("swarm_finalize", { keep }, kind, sid),
		dispatch: (id: string, toolCallId: string, task = "Run the assigned operation") =>
			handlers.get("tool_call")!({ toolCallId, toolName: "task", input: { name: id, task } }, main),
		/** What the worker receives. */
		assignment(id: string, task?: string): TaskItem {
			const result = this.dispatch(id, `look-${id}`, task) as { input?: TaskItem; reason?: string };
			if (!result.input) throw new Error(result.reason);
			return result.input;
		},
		reserve(id: string, toolCallId?: string) {
			const n = last(id).n + 1;
			const start = { n, agent: toolCallId || n === 1 ? id : `${id}-${n}`, call: toolCallId ?? `test-${id}-${n}` };
			starts.set(id, start);
			return handlers.get("before_subagent_spawn")!({
				invocationKind: "task", spawnKey: start.agent, parentToolCallId: start.call, itemIndex: 0,
			}, main) as Promise<{ block?: boolean; reason?: string } | undefined> | { block?: boolean; reason?: string } | undefined;
		},
		async begin(id = "Verify") {
			const denied = await this.reserve(id);
			if (denied?.block) throw new Error(denied.reason);
			await events.get("task:subagent:lifecycle")!(physicalEvent(id, { status: "started" }));
		},
		end: (id: string, status: string, sessionFile?: string) => events.get("task:subagent:lifecycle")!(physicalEvent(id, { status, sessionFile })),
		async complete(id = "Verify", extra: Record<string, unknown> = {}) {
			await events.get("task:subagent:progress")!(physicalEvent(id, {
				status: "completed",
				extractedToolData: { yield: {
					outcome: "done", summary: `${id} finished`, handoff: `handoff of ${id}`, followUps: [],
					delivery: "Applied the shared validation rule and confirmed the failing case now passes.",
					checks: [{ check: "checked", passed: true, evidence: "exit 0" }], files: [], ...extra,
				} },
			}));
		},
		async finish(id = "Verify", extra?: Record<string, unknown>) {
			await this.begin(id);
			await this.complete(id, extra);
		},
		/** An implementation that really changes its checkout. */
		async implement(id: string, dir: string, files: Record<string, string>, extra?: Record<string, unknown>) {
			await this.begin(id);
			for (const [file, text] of Object.entries(files)) fs.writeFileSync(path.join(dir, file), text);
			await this.complete(id, extra);
		},
		/** A reviewer's result: one row per area, and the paths it read. */
		async review(id: string, rows: readonly Row[], examined: readonly string[] = ["tracked"]) {
			await this.begin(id);
			await events.get("task:subagent:progress")!(physicalEvent(id, {
				status: "completed",
				extractedToolData: { yield: { summary: `${id} finished`, handoff: `findings of ${id}`, analysis: rows, examined } },
			}));
		},
	};
}
export type Swarm = ReturnType<typeof bootSwarm>;

type Row = { area: ReviewArea; conclusion: string; reasoning: string };
export function analysis(areas: readonly ReviewArea[] = reviewAreas, conclusion = "clean"): Row[] {
	return areas.map(area => ({ area, conclusion, reasoning: `Read the change and its callers for ${area}; the existing guard still covers every path.` }));
}
export const reviewer = (id: string, covers: readonly ReviewArea[] = reviewAreas, extra: Record<string, unknown> = {}) =>
	({ id, title: `Review part ${id}`, needs: [], covers, ...extra });

export function git(cwd: string, ...args: string[]): string {
	const result = spawnSync("git", args, { cwd, encoding: "utf8", env: cleanGitEnv() });
	if (result.status !== 0) throw new Error(`git ${args.join(" ")}: ${result.stderr}`);
	return result.stdout.trim();
}

export function makeReviewRepo(root: string) {
	const repo = path.join(root, "repo");
	fs.mkdirSync(repo);
	git(repo, "init", "-b", "main");
	git(repo, "config", "user.email", "test@example.test");
	git(repo, "config", "user.name", "Swarm test");
	git(repo, "commit", "--allow-empty", "-m", "dev and MR base");
	const base = git(repo, "rev-parse", "HEAD");
	git(repo, "update-ref", "refs/remotes/upstream/dev", base);
	const issue = `${repo}.worktrees/issue-7`;
	git(repo, "worktree", "add", "-b", "issue/7", issue, base);
	fs.writeFileSync(path.join(issue, "tracked"), "review me\n");
	git(issue, "add", "tracked");
	git(issue, "commit", "-m", "MR head");
	const head = git(issue, "rev-parse", "HEAD");
	git(repo, "commit", "--allow-empty", "-m", "unrelated checkout HEAD");
	return { repo, issue, base, head };
}

export const groupDevRef = "refs/remotes/upstream/dev";

export function makeGroupRepo(root: string) {
	const { repo, issue, head: dev } = makeReviewRepo(root);
	git(repo, "update-ref", groupDevRef, dev);
	return { repo, issue, dev, production: git(repo, "rev-parse", "refs/heads/main") };
}

export function groupWorkflow(iid: number, branch = `topic/${iid}`) {
	const investigate = `Investigate${iid}`;
	const implement = `Implement${iid}`;
	return [
		{ id: investigate, title: "Investigate", needs: [] as string[], ...criteria, branch, issues: [iid], stage: "investigate" },
		{ id: implement, title: "Implement", needs: [investigate], ...criteria, branch, issues: [iid], stage: "implement" },
		{ id: `Verify${iid}`, title: "Verify", needs: [implement], ...criteria, branch, issues: [] as number[], stage: "verify" },
	];
}

export function addDevRemote(root: string, repo: string, base: string) {
	const remote = path.join(root, "remote.git");
	git(repo, "branch", "dev", base);
	git(root, "clone", "--bare", repo, remote);
	git(repo, "remote", "add", "upstream", remote);
	git(repo, "fetch", "upstream", "dev:refs/remotes/upstream/dev");
}

export async function withRoot(prefix: string, run: (root: string) => Promise<void>) {
	const root = fs.mkdtempSync(path.join(os.tmpdir(), `swarm-${prefix}-`));
	try {
		await run(root);
	} finally {
		useJudge();
		fs.rmSync(root, { recursive: true, force: true });
	}
}

export async function running(swarm: Swarm, run: () => Promise<void>) {
	try {
		await swarm.start();
		await run();
	} finally {
		swarm.shutdown();
	}
}
