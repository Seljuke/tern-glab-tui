// Runs in the disposable CLI. Only the SDK, settings and model are doubles.
// Every frame comes from the installed extension's normal lifecycle handlers.
import { mock, test } from "bun:test";
import { readFileSync, readlinkSync, readSync, existsSync, renameSync, writeFileSync } from "node:fs";
import { join } from "node:path";

const root = import.meta.dir;
const read = (name: string) => readFileSync(join(root, name), "utf8").trim();
function receipt(value: string) {
	writeFileSync(join(root, "stage.tmp"), value);
	renameSync(join(root, "stage.tmp"), join(root, "stage"));
}
let stage = "loading";
const policy = { "task.maxRecursionDepth": Number(read("count")) === 1 ? 3 : 4, "task.maxConcurrency": 64 };
mock.module("@oh-my-pi/pi-coding-agent/config/settings", () => ({ findScopedSettings: () => policy }));
mock.module("@oh-my-pi/pi-coding-agent/config/registry", () => ({
	lookup: (key: string) => ({
		get: (settings: Record<string, number>) => settings[key], listen: () => () => {},
		override: () => { if (key !== "task.structured") throw Error("policy override"); },
	}),
}));
mock.module("@oh-my-pi/pi-coding-agent/edit", () => ({ EditTool: class EditTool {} }));
mock.module("@oh-my-pi/pi-coding-agent/edit/magic-sections", () => ({ splitMagicSections: () => [] }));
mock.module("@oh-my-pi/pi-coding-agent/utils/edit-mode", () => ({ resolveEditToolMode: () => "default" }));
// "ok" is the approving choice of every question; anything else is a concern.
let answer = "ok", concerns = 0;
mock.module("@oh-my-pi/pi-coding-agent/judgment", () => ({
	resolveJudge: () => ({ judge: ({ questions }: { questions: Record<string, { criteria: object }> }) => {
		if (answer === "unavailable") throw Error("fixture offline");
		if (answer !== "ok") concerns++;
		return {
			provider: "fixture", model: "review", api: "local",
			answers: Object.fromEntries(Object.entries(questions).map(([id, q]) => {
				const options = Object.keys(q.criteria), choice = options.includes(answer) ? answer : options[0]!;
				return [id, { type: "choice", choice, confidence: 1, probabilities: Object.fromEntries(options.map(k => [k, Number(k === choice)])) }];
			})),
		};
	} }),
}));

async function scenario() {
	const chat = existsSync(join(root, "chat-case"));
	const argv = chat ? [] : read("flags").split("\n");
	const flag = (key: string) => {
		if (chat) return undefined;
		const i = argv.indexOf(`--${key}`);
		if (key === "swarm-judge") return true;
		return i < 0 ? undefined : key === "swarm-triaged" ? true : argv[i + 1];
	};
	const count = Number(read("count"));
	const recovery = existsSync(join(root, "recovery"));
	const reloadVM = existsSync(join(root, "hot-case"));
	const extension = chat ? join(root, "package/omp/swarm/index.ts") : flag("extension");
	if (!chat && (extension !== join(root, "package/omp/swarm/index.ts") || !flag("swarm-state"))) throw Error("launch");
	// Both modules are provided at runtime: use the selected schema and
	// precisely the extension path that the production CLI just received.
	stage = "schema";
	const zod = await import(read("schema"));
	const cwd = process.cwd();
	let advice = 0, call = 0;
	const notifications: { message: string; type?: string }[] = [];
	type Response = { block?: boolean } | undefined;
	type Handler = (data: object, ctx?: object) => Response | Promise<Response>;
	type Tool = {
		name: string;
		parameters: { parse: (value: unknown) => object };
		execute: (id: string, params: object, signal: undefined, update: undefined, ctx: object) => Promise<{
			details?: { error?: string; state?: string; worktrees?: { dir: string; issues: number[] }[]; decisions?: { id: string; options: string[] }[] };
		}>;
	};
	type Command = { description?: string; handler: (args: string, ctx: object) => unknown };
	type Actor = {
		id: string; file: string; depth: number; ctx: object; tools: Map<string, Tool>; commands: Map<string, Command>;
		dispatch: (name: string, event?: object) => ReturnType<Handler>;
		emit: (name: string, event: object) => ReturnType<Handler>;
	};
	async function boot(id: string, file: string, parent?: { file: string; id: string; depth: number }) {
		const load = (await import(parent ? `${extension}?worker=${id}` : extension)).default;
		const tools = new Map<string, Tool>(), handlers = new Map<string, Handler>(), events = new Map<string, Handler>(), commands = new Map<string, Command>();
		const depth = parent ? parent.depth + 1 : 0;
		const sid = crypto.randomUUID();
		const ctx = {
			cwd, modelRegistry: {}, model: { provider: "fixture", id: "review" },
			agent: { kind: parent ? "sub" : "main", id, depth, parentId: parent?.id },
			sessionManager: { getSessionId: () => sid, getSessionFile: () => file,
				getHeader: () => ({ id: sid, ...(parent && { parentSession: parent.file, forkTrigger: "task" }) }) },
			...(parent ? {} : { isIdle: () => true, hasPendingMessages: () => false }),
			...(chat && { hasUI: true, ui: {
				notify: (message: string, type?: string) => notifications.push({ message, type }),
				setStatus: () => {},
			} }),
		};
		load({ zod, pi: { settings: {} }, getFlag: parent ? () => undefined : flag,
			registerFlag() {}, registerTool: (tool: Tool) => tools.set(tool.name, tool),
			registerCommand: (name: string, options: Command) => { commands.set(name, options); },
		sendUserMessage: async (text: string, options: { deliverAs: string; attribution: string }) => {
			if (options.deliverAs !== "aside" || options.attribution !== "agent" || parent || !text.includes("swarm_decide")) throw Error("advice");
			advice++;
		},
			on: (name: string, cb: Handler) => handlers.set(name, cb),
			events: { on: (name: string, cb: Handler) => { events.set(name, cb); return () => events.delete(name); } },
		});
		const dispatch = (name: string, event = {}) => {
			const handler = handlers.get(name);
			if (!handler) throw Error("missing hook");
			return handler(event, ctx);
		};
		const emit = (name: string, event: object) => events.get(`task:subagent:${name}`)!(event);
		await dispatch("session_start");
		return { dispatch, emit, tools, ctx, file, id, depth, commands };
	}
	async function hold(name: string) {
		receipt(name);
		while (!existsSync(join(root, name))) await Bun.sleep(30);
	}
	if ((count === 2 && !reloadVM) || (count === 8 && !recovery)) await hold("before-session");
	stage = "session";
	const main = await boot("Main", join(root, `${crypto.randomUUID()}.jsonl`));
	const sessions = [main];
	const names = ["Login", "Contratos", "Relatórios", "Painel", "Busca", "Exportar", "Avisos", "Perfil"];
	const titles = { investigate: "Entender o pedido", implement: "Aplicar a correção", verify: "Conferir o resultado" };
	type Kind = keyof typeof titles;
	const node = (n: number, issues: number[]) => (id: string, stage: Kind, needs: string[] = [], title = titles[stage]) => ({
		id, title, stage, needs, accept: ["checked"], front: names[(n - 7) % names.length],
		...(count > 1 && { branch: `issue/${n}`, issues }),
	});
	const dirs = new Map<number, string>();
	const plan = async () => {
		// Eight admitted issues in five fronts: three forks, two checks
		// and one prerequisite crossing front boundaries.
		const nodes = recovery ? [7, 8, 12, 13, 14].flatMap(n => {
			const step = node(n, n === 8 ? [8, 9, 10, 11] : [n]);
			if (n === 7) return [step("Verify7", "verify")];
			const inspect = `Inspect${n}`;
			const builds = Array.from({ length: n === 8 ? 3 : n === 12 ? 1 : n === 13 ? 2 : 4 }, (_, i) => `Build${n}Part${i}`);
			return [
				...(n === 8 ? [step("Review8", "verify", [], "Conferir o que já existe")] : []),
				step(inspect, "investigate"),
				...builds.map((id, i) => step(id, "implement", [n === 14 && i >= 2 ? builds[0]! : inspect], `Corrigir a parte ${i + 1}`)),
				step(`Verify${n}`, "verify", n === 14 ? builds.slice(1) : builds),
			];
		}) : count === 8 ? [7, 9, 11, 13, 14].flatMap(n => {
			const step = node(n, n < 13 ? [n, n + 1] : [n]);
			if (n >= 13) return [step(`Verify${n}`, "verify")];
			return [
				step(`Inspect${n}`, "investigate"),
				step(`Build${n}`, "implement", [`Inspect${n}`], "Corrigir a primeira issue"),
				step(`Build${n + 1}`, "implement", [n === 11 ? "Build11" : `Inspect${n}`], "Corrigir a segunda issue"),
				step(`Verify${n}`, "verify", n === 11 ? ["Build12", "Verify7"] : [`Build${n}`, `Build${n + 1}`]),
			];
		}) : Array.from({ length: count }, (_, i) => {
			const n = i + 7, step = node(n, [n]);
			return [step(`Inspect${n}`, "investigate"), step(`Build${n}`, "implement", [`Inspect${n}`]), step(`Verify${n}`, "verify", [`Build${n}`])];
		}).flat();
		const tool = main.tools.get("swarm_plan")!;
		const input = tool.parameters.parse({ nodes });
		const gate = await main.dispatch("tool_call", { toolName: tool.name, toolCallId: "plan", input });
		if (gate?.block) throw Error("planner blocked by lead guard");
		const result = await tool.execute("plan", input, undefined, undefined, main.ctx);
		if (result.details?.error) stage = `plan-${/branch|worktree|target|proof|plan|stage|policy|check/i.exec(result.details.error)?.[0] ?? "refused"}`;
		if (result.details?.error) throw Error("invalid plan");
		for (const w of result.details?.worktrees ?? []) for (const n of w.issues) dirs.set(n, w.dir);
	};
	/** The lead answers the open question about a stage; the judge never talks to the worker. */
	async function decide(id: string, decision: "redo" | "accept") {
		const planner = main.tools.get("swarm_plan")!, tool = main.tools.get("swarm_decide")!;
		const status = (await planner.execute("status", planner.parameters.parse({ action: "status" }), undefined, undefined, main.ctx)).details;
		if (!status?.decisions?.some(d => d.id === id && d.options.includes(decision))) throw Error("missing decision");
		const result = await tool.execute("decide", tool.parameters.parse({ id, decision, reason: "Checked against the issue text" }), undefined, undefined, main.ctx);
		if (result.details?.error) throw Error("decision refused");
	}
	async function spawn(parent: Actor, name: string, allocated = name) {
		const parentToolCallId = `call-${++call}`;
		const task = await parent.dispatch("tool_call", { toolName: "task", toolCallId: parentToolCallId, input: { name, assignment: "Observe" } });
		if (task?.block) throw Error("dispatch");
		const guard = await parent.dispatch("before_subagent_spawn", { type: "before_subagent_spawn", agent: "task", patterns: [],
			invocationKind: "task", spawnKey: allocated, parentToolCallId, itemIndex: 0 });
		if (guard?.block) throw Error("reservation");
		const id = parent === main ? allocated : `${parent.id}.${allocated}`;
		const file = join(parent.file.slice(0, -6), `${id}.jsonl`);
		const event = { id, sessionFile: file, parentToolCallId, index: 0, agent: "task", detached: false };
		// Normally the independent child extension starts after the parent
		// announces the physical ID. Exercise the supported inverse on one
		// sibling, plus duplicate local delivery on main (never on its behalf).
		if (name !== "Other") await parent.emit("lifecycle", { ...event, status: "started" });
		const child = await boot(id, file, parent);
		if (name === "Other" || parent === main) await parent.emit("lifecycle", { ...event, status: "started" });
		sessions.push(child);
		return { ...child, parent, event };
	}
	type Child = Actor & { parent: Actor; event: { id: string; sessionFile: string; parentToolCallId: string; index: number } };
	async function finish(child: Child, opinion = "ok") {
		answer = opinion;
		const stageId = child.id.replace(/-\d+$/, "");
		if (stageId.startsWith("Build")) {
			// Real work changes the checkout of its branch.
			const n = Number(/\d+/.exec(stageId)![0]);
			writeFileSync(join(dirs.get(n) ?? dirs.get(n - 1) ?? cwd, `${stageId.toLowerCase()}.txt`), `${child.id}\n`);
		}
		await child.parent.emit("progress", { ...child.event, status: "completed", extractedToolData: {
			yield: { outcome: "done", summary: `${stageId} finished`, handoff: "The next stage can start.", followUps: [],
				delivery: "Compared the rule with the project convention, isolated the scope and checked the outcome.",
				checks: [{ check: "checked", passed: true, evidence: "tracked is present" }], files: [] },
		} });
		await child.parent.emit("lifecycle", { ...child.event, status: "completed" });
		answer = "ok";
	}
	if (chat) {
		const command = main.commands.get("swarm");
		if (!command) throw Error("missing command");
		// A normal interactive omp chat invokes the registered standalone
		// command. No --extension, --swarm-state, GitLab panel or launch ack.
		stage = "on";
		await command.handler("on", main.ctx);
		if (!notifications.some(n => n.message.includes("Swarm mode on"))) throw Error("standalone command");
		await hold("before-plan");
		stage = "plan";
		await plan();
		receipt(stage);
		for (let n = 1; ; n++) {
			while (!existsSync(join(root, `step-${n}`))) await Bun.sleep(30);
			stage = read(`step-${n}`);
			switch (stage) {
				case "off":
					await command.handler("off", main.ctx);
					if (!notifications.some(n => n.message.includes("Swarm mode off"))) throw Error("standalone command");
					break;
				case "end":
					for (const s of sessions.reverse()) await s.dispatch("session_shutdown");
					break;
				case "exit":
					receipt(stage);
					return;
				default: throw Error("unknown operation");
			}
			receipt(stage);
		}
	}
	if (recovery) {
		// Simulate a blocked CLI event loop (no heartbeat) until the real
		// desktop observes the delayed state. The PTY itself is nonblocking.
		await hold("before-plan");
		receipt("blocked");
		while (!existsSync(join(root, "unblock"))) Bun.sleepSync(40);
	} else if (count === 8 || reloadVM) await hold("before-plan");
	if (reloadVM) {
		const help = await main.dispatch("tool_call", { toolName: "bash", input: { command: "swarm_plan --help" } });
		if (help?.block) throw Error("planner discovery blocked by lead guard");
		const denied = await main.dispatch("tool_call", { toolName: "bash", input: { command: "composer test" } });
		if (!denied?.block) throw Error("lead took over baseline");
	}
	stage = "plan";
	await plan();
	receipt(stage);
	let worker: Child, primary: Child;
	for (let n = 1; ; n++) {
		while (!existsSync(join(root, `step-${n}`))) await Bun.sleep(30);
		stage = read(`step-${n}`);
		switch (stage) {
			case "input": {
				// Consume input through the CLI's real PTY, not staged text.
				if (!readlinkSync("/proc/self/fd/3").startsWith("/dev/pts/")) throw Error("tty");
				const line = Buffer.alloc(4096), marker = Buffer.from("swarm-check");
				let matched = 0, received = 0;
				while (matched < marker.length) {
					const size = readSync(3, line, 0, line.length);
					if (!size) {
						stage = received ? "different-input" : "no-input";
						throw Error("tty");
					}
					received += size;
					for (let j = 0; j < size && matched < marker.length; j++)
						matched = line[j] === marker[matched] ? matched + 1 : Number(line[j] === marker[0]);
				}
				break;
			}
			case "inspect": primary = worker = await spawn(main, "Inspect7"); break;
			case "build": primary = worker = await spawn(main, "Build7"); break;
			case "verify": primary = worker = await spawn(main, "Verify7"); break;
			case "two-investigations":
				primary = await spawn(main, "Inspect7");
				worker = await spawn(main, "Inspect8");
				break;
			case "five":
				for (const id of ["Inspect7", "Inspect9", "Inspect11", "Verify13", "Verify14"]) await spawn(main, id);
				break;
			case "recover-five":
				primary = await spawn(main, "Verify7");
				worker = await spawn(main, "Inspect8");
				for (const id of ["Inspect12", "Inspect13", "Inspect14"]) await spawn(main, id);
				break;
			case "parallel":
				await finish(await spawn(main, "Inspect8"));
				await spawn(main, "Build8");
				await spawn(main, "Inspect9");
				break;
			case "complete": await finish(primary!); break;
			case "approve": await finish(worker!); break;
			case "outage": await finish(primary!, "unavailable"); break;
			case "keep": await decide("Verify7", "accept"); break;
			case "concern": await finish(worker!, "unsupported"); break;
			case "reject":
				await finish(primary!, "off-standard");
				if (concerns !== 1 || advice !== 1) throw Error("judge");
				break;
			case "redo": await decide(worker!.id.replace(/-\d+$/, ""), "redo"); break;
			case "redo-build": await decide("Build7", "redo"); break;
			case "retry": worker = await spawn(main, "Build7", "Build7-2"); break;
			case "attempt-two": worker = await spawn(main, "Inspect8", "Inspect8-2"); break;
			case "attempt-three": worker = await spawn(main, "Inspect8", "Inspect8-3"); break;
			case "finalize": {
				const tool = main.tools.get("swarm_finalize")!;
				const result = await tool.execute("final", tool.parameters.parse({}), undefined, undefined, main.ctx);
				if (concerns !== 1 || advice !== 1 || result.details?.state !== "ready") throw Error("finalize not ready");
				break;
			}
			case "child": worker = await spawn(worker!, "Testes"); break;
			case "grandchild": worker = await spawn(worker!, "Contrato"); break;
			case "deep": worker = await spawn(worker!, "Leitura"); break;
			case "sibling": await spawn(primary!, "Other"); break;
			case "settle":
				await worker!.parent.emit("lifecycle", { ...worker!.event, status: "completed" });
				break;
			case "more":
				for (let i = 0; i < 5; i++) await spawn(worker!, `Amostra${i}`);
				break;
			case "burst":
				for (let i = 0; i < 60; i++) await spawn(primary!, `Amostra${i}`);
				break;
			case "cancel":
				await main.dispatch("agent_end", { messages: [{ role: "assistant", stopReason: "aborted" }] });
				break;
			case "end":
				for (const s of sessions.reverse()) await s.dispatch("session_shutdown");
				break;
			case "exit":
				receipt(stage);
				return;
			default: throw Error("unknown operation");
		}
		receipt(stage);
	}
}

test("independent sessions in a real Tern CLI", async () => {
	try { await scenario(); }
	catch (error) {
		const location = String((error as Error).stack).match(/fixture\.test\.ts:\d+/)?.[0] ?? "fixture";
		const detail = String(error).match(/missing hook|missing command|standalone command|unknown operation|missing decision|decision refused|dispatch|reservation|invalid plan|judge|tty|policy override|finalize not ready/)?.[0] ?? "actor";
		receipt(`error:${stage}:${location}:${detail}`);
		throw error;
	}
});
