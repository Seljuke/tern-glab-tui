/**
 * --swarm-worker-model through registered handlers (fake API).
 */
import { afterEach, describe, expect, mock, test } from "bun:test";
import { spawnSync } from "child_process";
import * as fs from "fs";
import * as os from "os";
import * as path from "path";
import { cleanGitEnv } from "./git_env";
import { WORKER_MODEL_FALLBACK_MSG } from "./worker_model";

function zodStub() {
	const leaf = (): unknown => {
		const s: Record<string, unknown> = {};
		s.optional = () => s;
		s.describe = () => s;
		return s;
	};
	return {
		string: () => leaf(),
		number: () => leaf(),
		array: () => leaf(),
		object: () => leaf(),
		enum: () => leaf(),
	};
}

mock.module("@oh-my-pi/pi-coding-agent/config/registry", () => ({
	lookup: () => ({ get: () => 4, override: () => {} }),
}));
mock.module("@oh-my-pi/pi-coding-agent/edit", () => ({
	EditTool: class EditTool {},
}));
mock.module("@oh-my-pi/pi-coding-agent/edit/magic-sections", () => ({
	splitMagicSections: () => [],
}));
mock.module("@oh-my-pi/pi-coding-agent/judgment", () => ({
	resolveJudge: () => null,
}));
mock.module("@oh-my-pi/pi-coding-agent/utils/edit-mode", () => ({
	resolveEditToolMode: () => "default",
}));

const { default: swarmExtension } = await import("../index");

function git(cwd: string, args: string[]) {
	const r = spawnSync("git", args, {
		cwd,
		env: cleanGitEnv(),
		encoding: "utf8",
	});
	if (r.status !== 0) throw new Error(`git ${args.join(" ")}: ${r.stderr || r.stdout}`);
	return r.stdout;
}

function makeLead(): { root: string; lead: string; statePath: string } {
	const root = fs.mkdtempSync(path.join(os.tmpdir(), "sw-wm-"));
	const main = path.join(root, "demo-repo");
	fs.mkdirSync(main);
	git(main, ["init", "-b", "main"]);
	git(main, ["config", "user.email", "t@t"]);
	git(main, ["config", "user.name", "t"]);
	fs.writeFileSync(path.join(main, "README"), "hi\n");
	git(main, ["add", "README"]);
	git(main, ["commit", "-m", "init"]);
	const lead = `${main}.worktrees/issue-7`;
	git(main, ["worktree", "add", "-b", "issue/7", lead, "HEAD"]);
	const statePath = path.join(root, "swarm-state.json");
	return { root, lead, statePath };
}

type Boot = {
	handlers: Map<string, (...args: never[]) => unknown>;
	eventHandlers: Map<string, (e: unknown) => void>;
	statusMsgs: string[];
	notifyMsgs: { message: string; type?: string }[];
	warns: string[];
	flags: Map<string, unknown>;
	tools: Map<string, { execute: (...a: never[]) => unknown }>;
	arm: (cwd: string, file?: string) => unknown;
};

function boot(flagsInit: Record<string, unknown>): Boot {
	const handlers = new Map<string, (...args: never[]) => unknown>();
	const eventHandlers = new Map<string, (e: unknown) => void>();
	const statusMsgs: string[] = [];
	const notifyMsgs: { message: string; type?: string }[] = [];
	const warns: string[] = [];
	const tools = new Map<string, { execute: (...a: never[]) => unknown }>();
	const flags = new Map<string, unknown>(Object.entries(flagsInit));
	const api = {
		zod: zodStub(),
		registerFlag: () => {},
		registerTool: (def: { name: string; execute: (...a: never[]) => unknown }) => {
			tools.set(def.name, def);
		},
		on: (event: string, handler: (...args: never[]) => unknown) => {
			handlers.set(event, handler);
		},
		getFlag: (name: string) => flags.get(name),
		events: {
			on: (name: string, fn: (e: unknown) => void) => {
				eventHandlers.set(name, fn);
			},
		},
		pi: { settings: {} },
		logger: {
			error: () => {},
			info: () => {},
			warn: (m: string) => {
				warns.push(m);
			},
		},
	};
	swarmExtension(api as never);
	return {
		handlers,
		eventHandlers,
		statusMsgs,
		notifyMsgs,
		warns,
		flags,
		tools,
		arm: (cwd: string, file?: string) => {
			flags.set("swarm-launch", `single-issue:7:issue/7:${git(cwd, ["rev-parse", "HEAD"]).trim()}`);
			const ss = handlers.get("session_start");
			if (!ss) throw new Error("no session_start");
			return (ss as (e: unknown, c: unknown) => unknown)(
				{},
				{
					cwd,
					agent: { kind: "main", id: "Main", depth: 0 },
					modelRegistry: {},
					model: {},
					sessionManager: { getSessionId: () => "sess-wm-1", getSessionFile: () => file },
					ui: {
						setStatus: (_k: string, v: string) => {
							statusMsgs.push(v);
						},
						notify: (message: string, type?: string) => {
							notifyMsgs.push({ message, type });
						},
					},
				},
			);
		},
	};
}

const temps: string[] = [];
afterEach(() => {
	for (const t of temps) {
		try {
			fs.rmSync(t, { recursive: true, force: true });
		} catch {
			/* */
		}
	}
	temps.length = 0;
});

async function acceptPlan(b: Boot, cwd: string, statePath: string, readOnly = false) {
	const plan = b.tools.get("swarm_plan");
	if (!plan) throw new Error("no swarm_plan");
	const r = await plan.execute(
		"tc1",
		{
			nodes: [
				{
					id: "NodeOne",
					title: "One",
					needs: [],
					accept: ["done"],
					...(readOnly && { stage: "verify" }),
				},
			],
		} as never,
		undefined as never,
		undefined as never,
		{ cwd, agent: { kind: "main" } } as never,
	);
	const text = (r as { content: { text: string }[] }).content?.[0]?.text ?? "";
	expect(text).toContain("swarm_plan accepted");
	expect(fs.existsSync(statePath)).toBe(true);
}

describe("swarm-worker-model handlers", () => {
	test("before_subagent_spawn preserves the selected worker effort", async () => {
		const { root, lead, statePath } = makeLead();
		temps.push(root);
		const b = boot({
			"swarm-state": statePath,
			"swarm-worker-model": "provider/worker-a:max",
			"swarm-judge": false,
		});
		b.arm(lead);
		await acceptPlan(b, lead, statePath);
		const spawn = b.handlers.get("before_subagent_spawn") as (
			e: unknown,
			c: unknown,
		) => unknown;
		const out = await spawn(
			{
				invocationKind: "task",
				spawnKey: "NodeOne",
				parentToolCallId: "call",
				itemIndex: 0,
				agent: "task",
			},
			{ agent: { kind: "main" }, cwd: lead },
		) as { model?: string; note?: string };
		expect(out.model).toBe("provider/worker-a:max");
	});

	test("without flag hook returns nothing (undefined)", async () => {
		const { root, lead, statePath } = makeLead();
		temps.push(root);
		const b = boot({
			"swarm-state": statePath,
			"swarm-judge": false,
		});
		b.arm(lead);
		await acceptPlan(b, lead, statePath);
		const spawn = b.handlers.get("before_subagent_spawn") as (
			e: unknown,
			c: unknown,
		) => unknown;
		const out = await spawn(
			{ invocationKind: "task", spawnKey: "NodeOne", parentToolCallId: "call", itemIndex: 0, agent: "task" },
			{ agent: { kind: "main" }, cwd: lead },
		);
		expect(out).toBeUndefined();
	});

	test("invalid flag fatals the swarm", () => {
		const { root, lead, statePath } = makeLead();
		temps.push(root);
		const b = boot({
			"swarm-state": statePath,
			"swarm-worker-model": "-bad",
			"swarm-judge": false,
		});
		b.arm(lead);
		expect(b.statusMsgs.some((m) => /Invalid --swarm-worker-model/i.test(m))).toBe(
			true,
		);
	});

	const taskOptions = [
		{ label: "persistent effort", selector: "p/w:persistent", model: undefined, effort: undefined, defaultEffort: undefined },
		{ label: "lower explicit effort", selector: "p/w:low", model: undefined, effort: undefined, defaultEffort: undefined },
		{ label: "model without effort", selector: "p/w:beta", model: undefined, effort: "lo", defaultEffort: "med" },
		{ label: "no model flag", selector: undefined, model: "requested/item", effort: "lo", defaultEffort: "med" },
	];
	for (const { label, selector, model, effort, defaultEffort } of taskOptions) {
		test(`task singles and batch defaults respect ${label}`, async () => {
			const { root, lead, statePath } = makeLead();
			temps.push(root);
			const b = boot({
				"swarm-state": statePath,
				...(selector && { "swarm-worker-model": selector }),
				"swarm-judge": false,
			});
			b.arm(lead);
			await acceptPlan(b, lead, statePath);
			const tc = b.handlers.get("tool_call") as (e: unknown, c: unknown) => { input: Record<string, unknown> };
			const ctx = { agent: { kind: "main" }, cwd: lead };
			const item = { name: "NodeOne", model: "requested/item", effort: "lo", prompt: "x" };

			const single = tc({ toolName: "task", input: item }, ctx).input;
			expect(single.model).toBe(model);
			expect(single.effort).toBe(effort);

			const batch = tc({
				toolName: "task",
				input: { model: "requested/default", effort: "med", tasks: [item] },
			}, ctx).input;
			expect(batch.model).toBe(selector ? undefined : "requested/default");
			expect(batch.effort).toBe(defaultEffort);
			const [first] = batch.tasks as Record<string, unknown>[];
			expect(first!.name).toBe("NodeOne");
			expect(first!.model).toBe(model);
			expect(first!.effort).toBe(effort);
		});
	}

	test("one warning on first resolvedModel mismatch none on second none when only thinking differs", async () => {
		const { root, lead, statePath } = makeLead();
		temps.push(root);
		const chosen = "p/chosen:persistent";
		const b = boot({
			"swarm-state": statePath,
			"swarm-worker-model": chosen,
			"swarm-judge": false,
		});
		b.arm(lead);
		await acceptPlan(b, lead, statePath);
		const prog = b.eventHandlers.get("task:subagent:progress");
		expect(prog).toBeDefined();
		const emit = (resolvedModel: string) => {
			prog!({
				progress: {
					id: "NodeOne-1",
					resolvedModel,
				},
			});
		};
		emit("other/used");
		const want = WORKER_MODEL_FALLBACK_MSG(chosen, "other/used");
		expect(b.notifyMsgs.filter((n) => n.message === want && n.type === "warning").length).toBe(
			1,
		);
		expect(b.warns.filter((m) => m === want).length).toBe(1);
		emit("other/used-again");
		expect(b.notifyMsgs.filter((n) => n.message === want).length).toBe(1);
		// thinking-only: reset via new boot
		const b2 = boot({
			"swarm-state": statePath,
			"swarm-worker-model": chosen,
			"swarm-judge": false,
		});
		b2.arm(lead);
		const prog2 = b2.eventHandlers.get("task:subagent:progress")!;
		prog2({
			progress: { id: "NodeOne-1", resolvedModel: "p/chosen:high" },
		});
		expect(
			b2.notifyMsgs.some((n) => n.message.includes("could not be used")),
		).toBe(false);
	});

	for (const readOnly of [false, true]) test(`nested agent session gets worker model and original read-only=${readOnly} during its exact physical parent attempt`, async () => {
		const { root, lead, statePath } = makeLead();
		temps.push(root);
		const main = boot({
			"swarm-state": statePath,
			"swarm-worker-model": "provider/nested-worker:persistent",
			"swarm-judge": false,
		});
		const file = path.join(root, "session.jsonl");
		const child = path.join(root, "session", "NodeOne.jsonl");
		await main.arm(lead, file);
		await acceptPlan(main, lead, statePath, readOnly);
		// Worker sessions do not inherit the CLI flags.
		const nested = boot({});
		const ss = nested.handlers.get("session_start") as (e: unknown, c: unknown) => unknown;
		const worker = { agent: { kind: "sub", id: "NodeOne", depth: 1, parentId: "Main" }, cwd: lead, sessionManager: {
			getSessionFile: () => child, getSessionId: () => "nested-worker", getHeader: () => ({ parentSession: file }),
		} };
		const reserve = main.handlers.get("before_subagent_spawn") as (e: unknown, c: unknown) => unknown;
		const leadCtx = { agent: { kind: "main" }, cwd: lead };
		await reserve({ invocationKind: "task", spawnKey: "NodeOne", parentToolCallId: "call", itemIndex: 0 }, leadCtx);
		await ss({}, worker);
		const spawn = nested.handlers.get("before_subagent_spawn") as (
			e: unknown,
			c: unknown,
		) => unknown;
		const dispatch = () => spawn({ invocationKind: "task", spawnKey: "Grandchild", agent: "task", parentToolCallId: "call-child", itemIndex: 0 }, worker);
		expect(await dispatch()).toMatchObject({ block: true });
		const workerTool = nested.handlers.get("tool_call") as (e: unknown, c: unknown) => unknown;
		const write = { toolName: "write", input: { path: path.join(lead, "file"), content: "candidate" } };
		expect(await workerTool(write, worker)).toMatchObject({ block: true });
		await main.eventHandlers.get("task:subagent:lifecycle")!({
			id: "NodeOne", status: "started", parentToolCallId: "call", index: 0, sessionFile: child,
		});
		const childTask = { name: "Grandchild", model: "requested/child", effort: "lo", prompt: "x" };
		const childCall = await workerTool({
			toolName: "task",
			toolCallId: "call-child",
			input: { model: "requested/default", effort: "med", tasks: [childTask] },
		}, worker) as { input: { model?: string; effort?: string; tasks: Record<string, unknown>[] } };
		expect(await dispatch()).toMatchObject({ model: "provider/nested-worker:persistent" });
		expect(childCall.input.model).toBeUndefined();
		expect(childCall.input.effort).toBeUndefined();
		expect(childCall.input.tasks[0]!.name).toBe("Grandchild");
		expect(childCall.input.tasks[0]!.model).toBeUndefined();
		expect(childCall.input.tasks[0]!.effort).toBeUndefined();
		if (readOnly) {
			expect(await workerTool(write, worker)).toMatchObject({ block: true });
			expect(await workerTool({ toolName: "lsp", input: { action: "rename" } }, worker)).toMatchObject({ block: true });
		} else expect(await workerTool(write, worker)).toMatchObject({ input: write.input });
		expect(await workerTool({ toolName: "read", input: { path: "README" } }, worker))
			.toMatchObject({ input: { path: path.join(lead, "README") } });
		expect(await spawn({ invocationKind: "task", spawnKey: "Grandchild" }, { ...worker, agent: { kind: "sub", id: "Unknown" } }))
			.toMatchObject({ block: true });
		(main.handlers.get("session_shutdown") as (e: unknown, c: unknown) => void)({}, leadCtx);
		expect(await dispatch()).toMatchObject({ block: true });
		expect(await workerTool(write, worker)).toMatchObject({ block: true });
	});
});
