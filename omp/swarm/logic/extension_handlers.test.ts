/** Real extension handlers: spawn identity, physical sessions, launch binding and worktree boundaries. */
import { describe, expect, mock, spyOn, test } from "bun:test";
import * as childProcess from "child_process";
import { type SpawnOptions } from "child_process";
import { createHash } from "crypto";
import * as fs from "fs";
import * as os from "os";
import * as path from "path";
import { parseGoalSnapshot, type GoalSnapshotV1 } from "./goal_snapshot";
import {
	addDevRemote, bootSwarm, criteria, git, groupDevRef, groupWorkflow, INDEX, makeGroupRepo, makeReviewRepo, opinion, reads,
	reviewer, omp, swarmExtension, useJudge, type JudgeReply, type Scope, type Session, type Swarm,
} from "./test_harness";
import type { JudgeRequest } from "./judge";

/** Handlers registered at base 848e64c (single-issue swarm). */
const BASE_HANDLERS = [
	"session_start",
	"session_shutdown",
	"before_subagent_spawn",
	"tool_call",
] as const;

describe("extension handlers vs 848e64c", () => {
	test("every base api.on handler still registered in index.ts", () => {
		const src = fs.readFileSync(INDEX, "utf8");
		for (const h of BASE_HANDLERS) {
			const re = new RegExp(`api\\.on\\(\\s*[\"']${h}[\"']`);
			expect(src).toMatch(re);
		}
	});


	type Spawn = { invocationKind: "task"; spawnKey: string; parentToolCallId: string; itemIndex: number };
	const spawn = (spawnKey: string, call = `call-${spawnKey}`, itemIndex = 0): Spawn =>
		({ invocationKind: "task", spawnKey, parentToolCallId: call, itemIndex });

	async function withMailbox(
		run: (swarm: ReturnType<typeof bootMailbox>, issue: string) => Promise<void>,
		judge = true,
	) {
		const root = fs.mkdtempSync(path.join(os.tmpdir(), "swarm-spawn-"));
		const { repo, issue, dev } = makeGroupRepo(root);
		addDevRemote(root, repo, dev);
		const swarm = bootMailbox(root, issue, judge);
		try {
			swarm.start();
			await run(swarm, issue);
		} finally {
			swarm.shutdown();
			fs.rmSync(root, { recursive: true, force: true });
		}
	}

	function bootMailbox(root: string, cwd: string, judge: boolean) {
		const launchId = "abc123de456f7890";
		const statePath = path.join(root, `${launchId}.json`);
		const mailboxPath = path.join(root, `${launchId}.mailbox.json`);
		const flags: Record<string, unknown> = {
			"swarm-state": statePath,
			"swarm-base": "upstream/dev",
			"swarm-issues": "7,8",
			"swarm-triaged": true,
			"swarm-judge": judge,
		};
		const main = { agent: { kind: "main" }, cwd, setInterval: () => null, modelRegistry: {}, sessionManager: { getSessionId: () => "main" } };
		const warnings: string[] = [];
		const handlers = new Map<string, (event: unknown, ctx: unknown) => unknown>();
		const events = new Map<string, (event: unknown) => unknown>();
		const schema = { optional: () => schema, describe: () => schema };
		type PlanResult = {
			content?: { text: string }[];
			details?: { error?: string; worktrees?: { dir: string; issues: number[] }[] };
		};
		let plan!: (nodes: Record<string, unknown>[]) => Promise<PlanResult>;
		swarmExtension({
			zod: { object: () => schema, array: () => schema, string: () => schema, number: () => schema, enum: () => schema },
			pi: { settings: {} },
			logger: { warn: (message: string) => warnings.push(message) },
			on: (name: string, handler: (event: unknown, ctx: unknown) => unknown) => handlers.set(name, handler),
			events: { on: (name: string, handler: (event: unknown) => unknown) => events.set(name, handler) },
			getFlag: (key: string) => flags[key],
			registerFlag: () => {},
			sendUserMessage: async () => {},
			registerTool: (tool: { name: string; execute: (...args: unknown[]) => Promise<PlanResult> }) => {
				if (tool.name === "swarm_plan") {
					plan = (nodes) => tool.execute("plan", { nodes }, undefined, undefined, main);
				}
			},
		});

		const lifecycle = (attempt: Spawn, status = "started") =>
			events.get("task:subagent:lifecycle")!({
				id: attempt.spawnKey, parentToolCallId: attempt.parentToolCallId, index: attempt.itemIndex, status,
			});
		const reserve = (attempt: Spawn) =>
			handlers.get("before_subagent_spawn")!(attempt, main);
		return {
			mailboxPath,
			warnings,
			readMailbox: () => fs.existsSync(mailboxPath) ? JSON.parse(fs.readFileSync(mailboxPath, "utf8")) : null,
			start: () => handlers.get("session_start")!({}, main),
			shutdown: () => handlers.get("session_shutdown")!({}, main),
			async plan(iid = 7, inspectTitle = "Inspect", extraBuild = false) {
				const results = await plan([
					{ id: "Inspect", title: inspectTitle, stage: "investigate", issues: [7, 8], needs: [], branch: "issue/7", ...criteria },
					{ id: "Build", title: "Build", stage: "implement", issues: [iid], needs: ["Inspect"], branch: "issue/7", ...criteria },
					...(extraBuild ? [{ id: "BuildOther", title: "Build other", stage: "implement", issues: [8], needs: ["Inspect"], branch: "issue/7", ...criteria }] : []),
					{ id: "Review", title: "Review", stage: "verify", issues: [], needs: extraBuild ? ["Build", "BuildOther"] : ["Build"], branch: "issue/7", ...criteria },
				]);
				expect(results.details?.error).toBeUndefined();
			},
			propose: plan,
			lifecycle,
			reserve,
			workerWrite(id: string, file: string) {
				return handlers.get("tool_call")!(
					{ toolName: "write", input: { path: file, content: "candidate" } },
					{ ...main, agent: { kind: "sub", id } },
				);
			},
			taskResult(attempt: Spawn, details: object) {
				handlers.get("tool_result")?.({ toolName: "task", toolCallId: attempt.parentToolCallId, details }, main);
			},
			async begin(attempt: Spawn) {
				expect(await reserve(attempt)).toBeUndefined();
				await lifecycle(attempt);
			},
			async complete(attempt: Spawn) {
				if (attempt.spawnKey.startsWith("Build")) fs.appendFileSync(path.join(cwd, "tracked"), `${attempt.spawnKey}\n`);
				await events.get("task:subagent:progress")!({
					id: attempt.spawnKey, parentToolCallId: attempt.parentToolCallId,
					progress: {
						id: attempt.spawnKey, index: attempt.itemIndex, status: "completed",
						extractedToolData: {
							yield: { outcome: "done", summary: "Inspected", handoff: "", delivery: "Inspected the issue and identified its cause.", followUps: [], checks: [{ check: "checked", passed: true, evidence: "exit 0" }], files: [] },
						},
					},
				});
			},
		};
	}

	const inspect = spawn("Inspect");
	const build = spawn("Build", "call-build", 1);

	test("a denied implementation and a suffix without a reservation cannot publish", async () => {
		await withMailbox(async (swarm) => {
			await swarm.plan();
			expect(swarm.reserve(build)).toMatchObject({ block: true });
			swarm.lifecycle(build);
			expect(swarm.readMailbox()).toBeNull();
			// Even an investigation needs an exact reservation before it can release Build.
			swarm.lifecycle(spawn("Inspect-2"));
			await swarm.complete(spawn("Inspect-2"));
			expect(swarm.reserve(build)).toMatchObject({ block: true });
			await swarm.begin(spawn("Inspect-2"));
			await swarm.complete(spawn("Inspect-2"));
			swarm.lifecycle(spawn("Build-999"));
			expect(swarm.readMailbox()).toBeNull();
			await swarm.begin(build);
			expect(swarm.readMailbox()).toEqual({ v: 1, iids: [7] });
		});
	});

	for (const wrong of [
		spawn("Build-999", build.parentToolCallId, build.itemIndex),
		spawn(build.spawnKey, "another-tool-call", build.itemIndex),
		spawn(build.spawnKey, build.parentToolCallId, 0),
	]) {
		test(`a start cannot consume another spawn's identity (${wrong.spawnKey}, ${wrong.parentToolCallId}, ${wrong.itemIndex})`, async () => {
			await withMailbox(async (swarm) => {
				await swarm.plan();
				await swarm.begin(inspect);
				await swarm.complete(inspect);
				expect(await swarm.reserve(build)).toBeUndefined();
				await swarm.lifecycle(wrong);
				expect(swarm.readMailbox()).toBeNull();
				await swarm.lifecycle(build);
				await swarm.lifecycle(build);
				expect(swarm.readMailbox()).toEqual({ v: 1, iids: [7] });
			});
		});
	}

	for (const stopped of ["aborted", "cancelled", "expired"] as const) {
		test(`${stopped} implementation reservations cannot publish a late start`, async () => {
			await withMailbox(async (swarm) => {
				await swarm.plan();
				await swarm.begin(inspect);
				await swarm.complete(inspect);
				expect(await swarm.reserve(build)).toBeUndefined();
				if (stopped === "expired") {
					// The event may run before a delayed expiry timer gets its turn.
					const now = Date.now;
					try {
						Date.now = () => now() + 60_000;
						swarm.lifecycle(build);
					} finally {
						Date.now = now;
					}
				} else {
					swarm.lifecycle(build, stopped);
					swarm.lifecycle(build);
				}
				expect(swarm.readMailbox()).toBeNull();
				if (stopped === "expired") {
					expect(swarm.reserve(spawn("Build-2"))).toMatchObject({ block: true });
					swarm.lifecycle(build, "cancelled");
				}
				await swarm.begin(spawn("Build-2"));
				expect(swarm.readMailbox()).toEqual({ v: 1, iids: [7] });
			});
		});
	}

	test("a finished task call without a start cannot claim the board", async () => {
		await withMailbox(async (swarm) => {
			await swarm.plan();
			await swarm.begin(inspect);
			await swarm.complete(inspect);
			expect(await swarm.reserve(build)).toBeUndefined();
			swarm.taskResult(build, { async: { type: "task" }, progress: [{ id: "Build", index: 1, status: "pending" }] });
			expect(swarm.reserve(build)).toMatchObject({ block: true });
			swarm.taskResult(build, { results: [] });
			swarm.lifecycle(build);
			expect(swarm.readMailbox()).toBeNull();
			// If an allocating runtime reuses a name, late terminal/progress
			// from the old parent call must not settle its replacement.
			const next = spawn("Build", "new-tool-call");
			await swarm.begin(next);
			swarm.lifecycle(build, "aborted");
			await swarm.complete(build);
			expect(swarm.reserve(spawn("Review"))).toMatchObject({ block: true });
			await swarm.complete(next);
			const review = spawn("Review");
			expect(await swarm.reserve(review)).toBeUndefined();
			await swarm.lifecycle(review);
			expect(swarm.readMailbox()).toEqual({ v: 1, iids: [7] });
		});
	});

	test("an investigation's result from a different parent cannot release implementation", async () => {
		await withMailbox(async (swarm) => {
			await swarm.plan();
			await swarm.begin(inspect);
			await swarm.complete(spawn("Inspect", "old-parent"));
			expect(swarm.reserve(build)).toMatchObject({ block: true });
			await swarm.complete(inspect);
			await swarm.begin(build);
			expect(swarm.readMailbox()).toEqual({ v: 1, iids: [7] });
		});
	});

	test("a pending implementation retarget requires a new spawn reservation", async () => {
		await withMailbox(async (swarm) => {
			await swarm.plan();
			await swarm.begin(inspect);
			await swarm.complete(inspect);
			expect(await swarm.reserve(build)).toBeUndefined();
			await swarm.plan(8);
			swarm.lifecycle(build);
			expect(swarm.readMailbox()).toBeNull();
			expect(swarm.reserve(spawn("Build-2"))).toMatchObject({ block: true });
			swarm.lifecycle(build, "aborted");
			await swarm.begin(spawn("Build-2"));
			expect(swarm.readMailbox()).toEqual({ v: 1, iids: [8] });
		});
	});

	test("a superseded unstarted lease releases on confirmed tool cancellation, never detached pending or identity replay", async () => {
		await withMailbox(async swarm => {
			await swarm.plan();
			await swarm.begin(inspect);
			await swarm.complete(inspect);
			expect(await swarm.reserve(build)).toBeUndefined();
			await swarm.plan(8);
			swarm.taskResult(build, { async: { type: "task" }, progress: [{ id: "Build", index: 1, status: "queued" }] });
			expect(swarm.reserve(spawn("Build-2"))).toMatchObject({ block: true });
			swarm.taskResult(build, { results: [] });
			expect(swarm.reserve(build)).toMatchObject({ block: true });
			await swarm.begin(spawn("Build-2"));
			expect(swarm.readMailbox()).toEqual({ v: 1, iids: [8] });
		});
	});

	test("an implementation starting during worktree preparation keeps its original IID and mapping", async () => {
		await withMailbox(async (swarm) => {
			const lead = groupWorkflow(7, "issue/7");
			const other = groupWorkflow(8);
			const accepted = [...lead, ...other];
			const initial = await swarm.propose(accepted);
			expect(initial.details?.error).toBeUndefined();
			const originalFile = path.join(initial.details!.worktrees!.find((wt) => wt.issues.includes(7))!.dir, "candidate");
			const unrelatedFile = path.join(initial.details!.worktrees!.find((wt) => wt.issues.includes(8))!.dir, "candidate");
			const investigation = spawn("Investigate7");
			const attempt = spawn("Implement7");
			await swarm.begin(investigation);
			await swarm.complete(investigation);
			expect(await swarm.reserve(attempt)).toBeUndefined();

			const realSpawn = childProcess.spawn;
			const reachedWorktreeList = Promise.withResolvers<void>();
			let release: (() => void) | undefined;
			const git = spyOn(childProcess, "spawn").mockImplementation(((
				command: string,
				args: readonly string[],
				options: SpawnOptions,
			) => {
				if (!release && command === "git" && args[0] === "worktree" && args[1] === "list") {
					// Run real Git after releasing the read, rather than mocking its output.
					const child = realSpawn("/bin/sh", ["-c", 'read -r ready || exit 1; exec "$@"', "git-gate", command, ...args],
						{ ...options, stdio: ["pipe", "pipe", "pipe"] });
					release = () => { if (!child.stdin?.writableEnded) child.stdin?.end("\n"); };
					reachedWorktreeList.resolve();
					return child;
				}
				return realSpawn(command, args, options);
			}) as typeof realSpawn);
			try {
				const pending = swarm.propose([
					...lead.map((n) => n.id === "Implement7" ? { ...n, id: "ReplaceLead" }
						: n.id === "Verify7" ? { ...n, needs: ["ReplaceLead"] } : n),
					...other.map((n) => n.id === "Implement8" ? { ...n, id: "Implement7" }
						: n.id === "Verify8" ? { ...n, needs: ["Implement7"] } : n),
				]);
				await Promise.race([reachedWorktreeList.promise, pending.then(() => {
					throw new Error("replan finished before reaching worktree preparation");
				})]);
				await swarm.lifecycle(attempt);
				expect(swarm.readMailbox()).toEqual({ v: 1, iids: [7] });
				release!();
				const replanned = await pending;
				expect(replanned.details?.error).toEqual(expect.any(String));
				expect(swarm.workerWrite("Implement7", originalFile)).toMatchObject({ input: { path: originalFile } });
				expect(swarm.workerWrite("Implement7", unrelatedFile)).toMatchObject({ block: true });
				fs.writeFileSync(originalFile, "candidate");
				await swarm.complete(attempt);
				const current = await swarm.propose(accepted);
				expect(current.details?.error).toBeUndefined();
				expect(current.content?.[0]?.text).toContain("Implement7[accepted] needs=[Investigate7] branch=issue/7 issues=[7] stage=implement");
				expect(swarm.readMailbox()).toEqual({ v: 1, iids: [7] });
			} finally {
				release?.();
				git.mockRestore();
			}
		});
	});

	test("a judge verdict settles the checking attempt after a replan", async () => {
		const requested = Promise.withResolvers<JudgeRequest>();
		const verdict = Promise.withResolvers<JudgeReply>();
		mock.module("@oh-my-pi/pi-coding-agent/judgment", () => ({
			resolveJudge: () => ({
				judge: (request: JudgeRequest) => {
					requested.resolve(request);
					return verdict.promise;
				},
			}),
		}));
		try {
			await withMailbox(async (swarm) => {
				await swarm.plan();
				await swarm.begin(inspect);
				const checking = swarm.complete(inspect);
				await requested.promise;
				await swarm.plan(7, "Inspect after replan");
				expect(swarm.reserve(build)).toMatchObject({ block: true });
				verdict.resolve(opinion(await requested.promise));
				await checking;
				await swarm.begin(build);
				expect(swarm.readMailbox()).toEqual({ v: 1, iids: [7] });
			}, true);
		} finally {
			verdict.resolve(opinion(await requested.promise));
			useJudge();
		}
	});

	test("mailbox write and shutdown failures leave the last snapshot and do not stall workers", async () => {
		await withMailbox(async (swarm) => {
			await swarm.plan(7, "Inspect", true);
			await swarm.begin(inspect);
			await swarm.complete(inspect);
			await swarm.begin(build);
			await swarm.complete(build);
			expect(swarm.readMailbox()).toEqual({ v: 1, iids: [7] });
			fs.mkdirSync(`${swarm.mailboxPath}.tmp`);
			const other = spawn("BuildOther");
			await swarm.begin(other);
			await swarm.complete(other);
			const review = spawn("Review");
			expect(await swarm.reserve(review)).toBeUndefined();
			swarm.lifecycle(review);
			swarm.shutdown();
			expect(swarm.readMailbox()).toEqual({ v: 1, iids: [7] });
			expect(swarm.warnings.filter((warning) => /mailbox/i.test(warning))).toHaveLength(1);
		});
	});
});

function physical(id: string, file: string, parent?: Session): Session {
	return {
		agent: { id, kind: parent ? "sub" : "main", depth: parent ? parent.agent.depth + 1 : 0, parentId: parent?.agent.id },
		sessionManager: {
			getSessionId: () => `sid-${file}`,
			getSessionFile: () => file,
			getHeader: () => parent ? { parentSession: parent.sessionManager.getSessionFile(), forkTrigger: "task" } : {},
		},
	};
}

function frame(file: string): GoalSnapshotV1 {
	const parsed = fs.existsSync(file) ? parseGoalSnapshot(fs.readFileSync(file)) : undefined;
	expect(parsed).toBeDefined();
	return parsed!;
}

describe("physical Swarm sessions", () => {
	test("profile_capacity_is_optional_and_launch_scoped without any task policy mutation", async () => {
		const root = fs.mkdtempSync(path.join(os.tmpdir(), "swarm-capacity-"));
		try {
			const { issue, base } = makeReviewRepo(root);
			omp.writes.length = 0;
			const settings = { listeners: new Map<string, (n: unknown) => void>(), "task.maxRecursionDepth": 3,
				"task.maxConcurrency": 64, "task.workerThreads": 8 };
			omp.scope = settings;
			for (const id of ["deadbeef", "cafeface"]) {
				const swarm = bootSwarm(root, issue, { "swarm-state": path.join(root, `${id}.json`),
					"swarm-launch": `single-issue:7:issue/7:${base}` });
				const file = path.join(root, `${id}.goal-v1.json`);
				try {
					await swarm.start();
					expect(omp.writes).toEqual([]);
					swarm.heartbeat();
					if (!omp.scope) {
						expect(frame(path.join(root, "deadbeef.goal-v1.json")).capacity).toEqual({ depth: 3, concurrency: 64 });
						expect(frame(file).capacity).toBeUndefined();
						continue;
					}
					const first = frame(file);
					expect(first.capacity).toEqual({ depth: 3, concurrency: 64 });
					for (const [depth, concurrency, want] of [
						[0, 0, { depth: 0, concurrency: 0 }], [1, 1, { depth: 1, concurrency: 1 }],
						[7, 128, { depth: 7, concurrency: 128 }], [-2, 0, { depth: "unbounded", concurrency: 0 }],
						[NaN, 2, { concurrency: 2 }], [4, -1, { depth: 4 }], [null, "8", undefined],
						[3, 64, { depth: 3, concurrency: 64 }],
					] as const) {
						omp.scope.listeners.get("task.maxRecursionDepth")!(depth);
						omp.scope.listeners.get("task.maxConcurrency")!(concurrency);
						swarm.heartbeat();
						expect(frame(file).capacity).toEqual(want);
					}
					expect(frame(file).seq).toBeGreaterThan(first.seq);
					expect(frame(file).summary.spawns.active).toBe(0);
				} finally {
					swarm.shutdown();
					omp.scope = undefined;
				}
				expect(settings.listeners.size).toBe(0);
				expect(frame(file)).toMatchObject({ terminal: true, phase: "ended" });
			}
		} finally {
			omp.scope = undefined;
			fs.rmSync(root, { recursive: true, force: true });
		}
	});

	async function relayFixture(run: (ctx: {
		main: Swarm; root: string; issue: string; session: Session; snapshot: () => GoalSnapshotV1;
		worker: (session: Session) => Promise<Swarm>;
	}) => Promise<void>, multi = false, profile?: Scope) {
		const root = fs.mkdtempSync(path.join(os.tmpdir(), "swarm-relay-"));
		const { repo, issue, dev } = makeGroupRepo(root);
		const session = physical("Main", path.join(root, "root.jsonl"));
		if (multi) addDevRemote(root, repo, dev);
		const main = bootSwarm(root, issue, {
			"swarm-state": path.join(root, "abc123de456f7890.json"),
			"swarm-worker-model": "fixture/nested",
			...(multi ? { "swarm-issues": "7,8", "swarm-triaged": true, "swarm-base": "upstream/dev" }
				: { "swarm-launch": `single-issue:7:issue/7:${dev}` }),
		}, session);
		const workers: Swarm[] = [];
		try {
			// Force a genuinely separate extension module, as in OMP's file-backed worker loader.
			const isolated = (await import(`${INDEX}?worker=${path.basename(root)}`)).default;
			omp.scope = profile;
			try { await main.start(); } finally { omp.scope = undefined; }
			const worker = async (session: Session) => {
				const instance = bootSwarm(root, issue, {}, session, isolated);
				workers.push(instance);
				await instance.start();
				return instance;
			};
			await run({ main, root, issue, session, worker, snapshot() {
				main.heartbeat();
				return frame(path.join(root, "abc123de456f7890.goal-v1.json"));
			} });
		} finally {
			for (const child of workers.reverse()) await child.shutdown();
			await main.shutdown();
			useJudge();
			fs.rmSync(root, { recursive: true, force: true });
		}
	}

	const childOf = (session: Session, id: string) =>
		physical(id, path.join(session.sessionManager.getSessionFile().slice(0, -6), `${id}.jsonl`), session);
	const start = (parent: Swarm, child: Session, call: string, status = "started", index = 0) =>
		parent.events.get("task:subagent:lifecycle")?.({
			id: child.agent.id, sessionFile: child.sessionManager.getSessionFile(), status, index, parentToolCallId: call,
		});
	const request = async (parent: Swarm, id: string, call: string, label = id) => {
		const decision = await parent.dispatch(label, call) as { block?: boolean } | undefined;
		expect(decision?.block).not.toBe(true);
		expect(await parent.reserve(id, call)).toMatchObject({ model: "fixture/nested" });
	};

	test("file-backed standalone workers inherit only the attachment pinned to their live attempt", async () => {
		const root = fs.mkdtempSync(path.join(os.tmpdir(), "swarm-chat-relay-"));
		const { repo } = makeGroupRepo(root);
		const session = physical("Main", path.join(root, "root.jsonl"));
		const main = bootSwarm(root, repo, { "swarm-state": undefined }, session);
		const child = childOf(session, "Inspect");
		// Load a separate worker runtime, not the lead module's in-process state.
		const runtime = (await import(`${INDEX}?worker=${path.basename(root)}`)).default;
		const worker = bootSwarm(root, repo, {}, child, runtime);
		const nested = childOf(child, "Inspect.Detail");
		const grandchild = bootSwarm(root, repo, {}, nested, runtime);
		try {
			await main.start();
			await main.command("swarm", "on");
			const attach = (ref: number) => {
				const source = path.join(root, `screen-${ref}.png`);
				const image = { type: "image", data: Buffer.from(`pixels-${ref}`).toString("base64"), mimeType: "image/png" };
				main.handlers.get("before_agent_start")!({ reason: "prompt", images: [image] }, main.main);
				main.handlers.get("message_start")!({ message: {
					role: "custom", customType: "image-attachment", details: { index: 1, ref, path: source },
				} }, main.main);
				return source;
			};
			const source = attach(7);
			await main.plan([{ id: "Inspect", title: "Read the screenshot", needs: [], ...reads }]);
			const call = "image-request";
			await main.dispatch("Inspect", call, "Inspect $$IMG7$$");
			await main.reserve("Inspect", call);
			await worker.start();
			expect(await worker.toolCall("read", { path: source })).toMatchObject({ block: true });
			await start(main, child, call);
			const read = await worker.toolCall("read", { path: "$$IMG7$$" }) as { input: { path: string } };
			expect(fs.readFileSync(read.input.path, "utf8")).toBe("pixels-7");
			expect(await worker.toolCall("read", { path: source })).toEqual(read);
			await worker.dispatch("Detail", "detail-call");
			await worker.reserve("Detail", "detail-call");
			await grandchild.start();
			await start(worker, nested, "detail-call");
			const later = attach(8);
			for (const actor of [worker, grandchild]) {
				expect(await actor.toolCall("read", { path: "$$IMG7$$" })).toEqual(read);
				expect(await actor.toolCall("read", { path: later })).toMatchObject({ block: true });
				expect(await actor.toolCall("read", { path: "$$IMG8$$" })).toMatchObject({ block: true });
			}
			await start(main, child, call, "aborted");
			expect(await grandchild.toolCall("read", { path: "$$IMG7$$" })).toMatchObject({ block: true });
		} finally {
			await grandchild.shutdown();
			await worker.shutdown();
			await main.shutdown();
			fs.rmSync(root, { recursive: true, force: true });
		}
	});

	test("direct and nested worker assignments each include one glab CLI reference", () =>
		relayFixture(async ({ main, worker, session }) => {
			await main.plan([{ id: "Build", title: "Build", needs: [], ...criteria }]);
			const { task } = main.assignment("Build");
			await request(main, "Build", "test-Build");
			const child = childOf(session, "Build");
			const assigned = await worker(child);
			await start(main, child, "test-Build");
			const nested = await assigned.toolCall("task", { name: "Inspect", task: "Inspect the code" });

			expect(nested).toMatchObject({ input: { task: expect.stringContaining("Inspect the code") } });
			for (const prompt of [task, nested.input.task]) {
				expect(prompt.match(/--- glab CLI reference \(glab 1\./g) ?? []).toHaveLength(1);
				expect(prompt).toContain("\n### glab api\n");
			}
		}));

	test("independent runtimes relay Triple and a deeper chain; physical authority is not a name or an inherited flag", () =>
		relayFixture(async ({ main, worker, session, snapshot, issue }) => {
			await main.plan([{ id: "Build", title: "Reject empty names", needs: [], ...criteria }]);
			await request(main, "Build", "test-Build");
			const first = childOf(session, "Build");
			const a = await worker(first);
			expect(await a.dispatch("Fixture", "wrong")).toMatchObject({ block: true });
			expect(await a.toolCall("read", { path: "tracked" })).toMatchObject({ block: true });
			await start(main, first, "test-Build");
			expect(await a.toolCall("write", { path: "ok" })).toMatchObject({ input: { path: path.join(issue, "ok") } });
			expect(await a.toolCall("read", { path: "help://read/sources" })).toBeUndefined();
			expect(await a.toolCall("read", { path: "skill://test-driven-development" })).toBeUndefined();
			expect(await a.toolCall("read", { path: "https://docs.gitlab.com/ci/yaml/" })).toBeUndefined();
			expect(await a.toolCall("bash", { command: "glab mr merge 8" })).toMatchObject({
				block: true, reason: expect.stringContaining("glab"),
			});
			expect(await a.toolCall("bash", { command: "glab --version" })).toMatchObject({
				input: { command: expect.stringContaining("base64 -d") },
			});
			expect(await a.toolCall("bash", { command: "pkill -f swarm-viewer" })).toMatchObject({ block: true });
			for (const tool of ["eval", "debug", "lsp", "mcp__local__exec", "swarm_plan"]) {
				expect(await a.toolCall(tool, {})).toMatchObject({ block: true });
			}
			expect(await a.handlers.get("before_subagent_spawn")!({ invocationKind: "eval" }, first))
				.toMatchObject({ block: true });
			expect(await a.handlers.get("tool_call")!({ toolName: "task" },
				{ ...first, sessionManager: { ...first.sessionManager, getSessionId: () => "other" } })).toMatchObject({ block: true });
			const imposter = await worker({ ...first, agent: { ...first.agent, parentId: "unrelated" } });
			expect(await imposter.dispatch("Fixture", "wrong")).toMatchObject({ block: true });
			let parent = a;
			let identity = first;
			for (const [depth, id] of ["Fixture", "Example", "Expected"].entries()) {
				const call = "reused-call";
				await request(parent, id, call);
				const child = childOf(identity, `${identity.agent.id}.${id}`);
				await start(parent, child, "wrong-call");
				await start(parent, child, call);
				const next = await worker(child);
				await start(parent, child, call);
				expect(snapshot().summary.spawns).toMatchObject({ total: depth + 2, active: depth + 2, coverage: "complete" });
				identity = child;
				parent = next;
			}
			expect(await parent.toolCall("grep", { pattern: "retry", path: "*.ts" })).toMatchObject({
				input: { pattern: "retry", path: path.join(issue, "**/*.ts") },
			});
			expect(await parent.toolCall("read", { path: path.join(issue, "..", "outside") })).toMatchObject({ block: true });
			expect(await parent.toolCall("todo", {})).toBeUndefined();
			expect(await parent.toolCall("wait", {})).toBeUndefined();
			const live = snapshot();
			expect(live.cards.filter(c => c.kind === "spawn").map(c => c.generation)).toEqual([1, 2, 3, 4]);
			expect(live.edges.filter(e => e.kind === "child").map(e => [e.from, e.to]))
				.toEqual([["p1", "s1"], ["s1", "s2"], ["s2", "s3"], ["s3", "s4"]]);
			// The panel shows the lead's title and each agent's own name; never sessions, calls, models or files.
			expect(live.cards.find(c => c.id === "p1")).toMatchObject({ title: "Reject empty names" });
			expect(live.cards.filter(c => c.kind === "spawn").map(c => c.name)).toEqual(["Build", "Fixture", "Example", "Expected"]);
			expect(JSON.stringify(live)).not.toMatch(/Build\.Fixture|fixture\/nested|jsonl|reused-call|tracked/);
			await main.cancel();
			expect(await parent.dispatch("X", "denied")).toMatchObject({ block: true });
			expect(await parent.reserve("X", "denied")).toMatchObject({ block: true });
			expect(await parent.toolCall("write", { path: path.join(issue, "ok") })).toMatchObject({ block: true });
			expect(snapshot().summary.spawns).toMatchObject({ total: 4, active: 0, stopUnconfirmed: 4 });
			main.shutdown();
			const final = snapshot();
			expect(final).toMatchObject({ phase: "cancelled", terminal: true });
			expect(final.seq).toBeGreaterThan(live.seq);
		}));

	test("only main can bind a synchronous allocation alias; descendant starts cannot publish the board or widen a worker's mapping", () =>
		relayFixture(async ({ main, root, issue, worker, session, snapshot }) => {
			const plan = [...groupWorkflow(7, "issue/7"), ...groupWorkflow(8)];
			expect((await main.plan(plan))?.details).not.toHaveProperty("error");
			const file = path.join(root, "abc123de456f7890.mailbox.json");
			const inspect = childOf(session, "Investigate7");
			await request(main, "Investigate7", "test-Investigate7");
			const reader = await worker(inspect);
			await start(main, inspect, "test-Investigate7");
			expect(await reader.toolCall("write", { path: path.join(issue, "ok") })).toMatchObject({ block: true });
			await request(reader, "Implement7", "test-Implement7");
			const nested = childOf(inspect, "Implement7");
			const nestedReader = await worker(nested);
			await start(reader, nested, "test-Implement7");
			expect(await nestedReader.toolCall("write", { path: path.join(issue, "ok") })).toMatchObject({ block: true });
			expect(fs.existsSync(file)).toBe(false);
			await start(reader, nested, "test-Implement7", "completed");
			await main.complete("Investigate7");
			expect(await nestedReader.reserve("Child")).toMatchObject({ block: true });
			await request(main, "Implement7", "test-Implement7-2");
			await start(main, childOf(session, "Implement7-999"), "test-Implement7-2");
			const actual = childOf(session, "Implement7-2");
			const writer = await worker(actual);
			await start(main, actual, "other");
			await start(main, actual, "test-Implement7-2", "started", 1);
			expect(fs.existsSync(file)).toBe(false);
			await start(main, actual, "test-Implement7-2");
			expect(fs.existsSync(file)).toBe(true);
			expect(JSON.parse(fs.readFileSync(file, "utf8"))).toEqual({ v: 1, iids: [7] });
			expect(await writer.toolCall("write", { path: path.join(issue, "ok") })).toMatchObject({ input: { path: path.join(issue, "ok") } });
			fs.writeFileSync(path.join(issue, "ok"), "written by the implementation");
			expect(await writer.toolCall("write", { path: path.join(root, "repo.worktrees", "issue-8", "foreign") })).toMatchObject({ block: true });
			expect(snapshot().summary.spawns).toMatchObject({ total: 3, active: 1 });
			await main.complete("Implement7-2");
			expect(await writer.dispatch("X", "stale")).toMatchObject({ block: true });
			expect(snapshot().cards.find(c => c.id === "p2")).toMatchObject({ state: "accepted", starts: 1 });
		}, true));

	test("a conflicting exact-ID claim cannot start a plan, seize a writer lease or publish the Board", () =>
		relayFixture(async ({ main, root, issue, worker, session, snapshot }) => {
			const plan = [...groupWorkflow(7, "issue/7"), ...groupWorkflow(8)];
			expect((await main.plan(plan))?.details).not.toHaveProperty("error");
			await request(main, "Investigate7", "test-Investigate7");
			const reader = childOf(session, "Investigate7");
			await start(main, reader, "test-Investigate7");
			await worker(reader);
			await main.complete("Investigate7");

			const settle = (toolCallId: string) => main.handlers.get("tool_result")!({
				toolName: "task", toolCallId, details: { results: [] },
			}, session);
			const mailbox = path.join(root, "abc123de456f7890.mailbox.json");
			const native = () => JSON.parse(fs.readFileSync(path.join(root, "abc123de456f7890.json"), "utf8"))
				.nodes.find((n: { id: string }) => n.id === "Implement7");
			await request(main, "Implement7", "first");
			const collision = childOf(session, "Implement7-2");
			const stale = await worker(collision);
			await settle("first");
			await request(main, "Implement7-2", "later", "Implement7");
			const before = snapshot().cards.find(c => c.id === "p2");
			const pending = native();
			expect(pending).toMatchObject({ state: "pending", tries: 0 });
			await start(main, collision, "later");
			const after = snapshot();
			expect(after.cards.find(c => c.id === "p2")).toEqual(before);
			expect(native()).toEqual(pending);
			expect(after.summary.spawns).toMatchObject({ active: 0, coverage: "partial" });
			expect(fs.existsSync(mailbox)).toBe(false);
			expect(await stale.dispatch("Unauthorized", "denied")).toMatchObject({ block: true });
			expect(await main.reserve("Implement7-3", "before-release")).toMatchObject({ block: true });

			// A dropped start must not set lease.started: the later tool result
			// can still release the unstarted reservation for a legitimate writer.
			await settle("later");
			await request(main, "Implement7-3", "fresh", "Implement7");
			const authorized = childOf(session, "Implement7-3");
			await start(main, authorized, "fresh");
			expect(snapshot().cards.find(c => c.id === "p2")).toMatchObject({ state: "active", starts: 1 });
			const writer = await worker(authorized);
			await start(main, collision, "later", "aborted");
			const target = path.join(issue, "candidate");
			expect(await writer.toolCall("write", { path: target })).toMatchObject({ input: { path: target } });
			expect(JSON.parse(fs.readFileSync(mailbox, "utf8"))).toEqual({ v: 1, iids: [7] });
		}, true));

	test("a file-backed launch whose relay cannot start refuses task before admitting a worker", async () => {
		const root = fs.mkdtempSync(path.join(os.tmpdir(), "swarm-unavailable-"));
		const { issue, base } = makeReviewRepo(root);
		const file = path.join(root, "session.jsonl");
		const dir = path.join(os.tmpdir(), `omp-swarm-${createHash("sha256").update(file).digest("hex").slice(0, 40)}`);
		fs.mkdirSync(dir, { mode: 0o700 });
		const main = bootSwarm(root, issue, { "swarm-state": path.join(root, "deadbeef.json"),
			"swarm-launch": `single-issue:7:issue/7:${base}` }, physical("Main", file));
		try {
			await main.start();
			await main.plan([{ id: "Build", title: "Build", needs: [], ...criteria }]);
			const refused = { block: true, reason: expect.stringMatching(/relay.*[Rr]estart/) };
			expect(main.dispatch("Build", "blocked")).toMatchObject(refused);
			expect(await main.reserve("Build", "blocked")).toMatchObject(refused);
			main.heartbeat();
			expect(frame(path.join(root, "deadbeef.goal-v1.json")).summary.spawns)
				.toMatchObject({ coverage: "partial", total: 0, active: 0 });
		} finally {
			await main.shutdown();
			fs.rmdirSync(dir);
			fs.rmSync(root, { recursive: true, force: true });
		}
	});

	for (const missing of ["session file", "allocated id"]) {
		test(`dropping a reserved start without its proven ${missing} reports partial coverage, never activity`, () =>
			relayFixture(async ({ main, snapshot }) => {
				await main.plan([{ id: "Check", title: "Check", needs: [], ...reads }]);
				await request(main, "Check", "test-Check");
				await main.events.get("task:subagent:lifecycle")!({
					parentToolCallId: "test-Check", index: 0, status: "started",
					...(missing === "session file" ? { id: "Check", sessionFile: "/wrong/Check.jsonl" } : {}),
				});
				const projected = snapshot();
				expect(projected.summary.spawns).toMatchObject({ coverage: "partial", active: 0, queued: 1 });
				expect(projected.cards.find(c => c.id === "p1")).toMatchObject({ state: "pending", starts: 0 });
			}));
	}

	test("a worker cannot claim a sanitized allocation on another prefix or a reserved start without file identity", () =>
		relayFixture(async ({ main, worker, session, snapshot }) => {
			await main.plan([{ id: "Check", title: "Check", needs: [], ...reads }]);
			await request(main, "Check", "test-Check");
			const first = childOf(session, "Check");
			await start(main, first, "test-Check");
			const parent = await worker(first);
			const label = `${"x".repeat(47)} ! yz`;
			await request(parent, label, "truncate");
			const allocation = `${"x".repeat(47)}y`;
			const wrong = childOf(first, `Other.${allocation}`);
			await start(parent, wrong, "truncate");
			expect(await (await worker(wrong)).dispatch("NotHere", "wrong")).toMatchObject({ block: true });
			const right = childOf(first, `Check.${allocation}`);
			await start(parent, right, "truncate");
			const valid = await worker(right);
			await request(valid, "Child", "nested");
			await valid.events.get("task:subagent:lifecycle")!({
				id: "Child", status: "started", parentToolCallId: "nested", index: 0,
			});
			expect(snapshot().summary.spawns).toMatchObject({ coverage: "partial", active: 2, queued: 1, total: 3 });
		}));

	test("disconnecting a live child reports partial coverage but does not invent its stop", () =>
		relayFixture(async ({ main, session, worker, snapshot }) => {
			await main.plan([{ id: "Check", title: "Check", needs: [], ...reads }]);
			await request(main, "Check", "test-Check");
			const child = childOf(session, "Check");
			await start(main, child, "test-Check");
			const bound = await worker(child);
			expect(snapshot().summary.spawns).toMatchObject({ coverage: "complete", active: 1 });
			await bound.shutdown();
			expect(snapshot().summary.spawns).toMatchObject({ coverage: "partial", active: 1 });
			await start(main, child, "test-Check", "failed");
			expect(snapshot().summary.spawns.active).toBe(0);
		}));

	test("64 simultaneous child starts on a worker bus stay live when scoped limits change, without publishing new native state", () => {
		const profile: Scope = { listeners: new Map(), "task.maxRecursionDepth": 3, "task.maxConcurrency": 64 };
		return relayFixture(async ({ main, root, session, worker, snapshot }) => {
			await main.plan([{ id: "Check", title: "Private", needs: [], ...reads }]);
			await request(main, "Check", "test-Check");
			const child = childOf(session, "Check");
			await start(main, child, "test-Check");
			const parent = await worker(child);
			const ids = Array.from({ length: 64 }, (_, i) => `Check.X${i}`);
			const call = "batch";
			const statePath = path.join(root, "abc123de456f7890.json");
			snapshot();
			const original = fs.readFileSync(statePath, "utf8");
			await Promise.all(ids.map(async (id, itemIndex) => {
				const permit = await parent.handlers.get("before_subagent_spawn")!({
					invocationKind: "task", spawnKey: id, parentToolCallId: call, itemIndex,
				}, child);
				expect(permit).toMatchObject({ model: "fixture/nested" });
				await start(parent, childOf(child, id), call, "started", itemIndex);
			}));
			expect(fs.readFileSync(statePath, "utf8")).toBe(original);
			expect(snapshot().capacity).toEqual({ depth: 3, concurrency: 64 });
			profile.listeners.get("task.maxRecursionDepth")!(0);
			profile.listeners.get("task.maxConcurrency")!(1);
			const live = snapshot();
			expect(live.capacity).toEqual({ depth: 0, concurrency: 1 });
			expect(live.summary.spawns).toMatchObject({ active: 65, total: 65, queued: 0 });
			expect(live.edges.filter(e => e.kind === "child" && e.from === "s1")).toHaveLength(64);
			expect(live.cards.filter(c => c.kind === "spawn" && c.generation === 2)).toHaveLength(64);
			await start(parent, childOf(child, ids[0]!), call, "aborted", 0);
			await start(parent, childOf(child, ids[0]!), call, "started", 0);
			expect(snapshot().summary.spawns.active).toBe(64);
			expect(fs.statSync(path.join(root, "abc123de456f7890.goal-v1.json")).mode & 0o777).toBe(0o600);
			expect(fs.existsSync(path.join(root, "goal-v1.json"))).toBe(false);
		}, false, profile);
	});

	test("same child id on concurrent launches cannot borrow another run's writer or outlive its own main", () =>
		relayFixture(async left => relayFixture(async right => {
			const node = { id: "Build", title: "Build", needs: [] };
			await left.main.plan([{ ...node, ...criteria }]);
			await right.main.plan([{ ...node, ...reads }]);
			const sessions = [];
			for (const fixture of [left, right]) {
				await request(fixture.main, node.id, "test-Build");
				const child = childOf(fixture.session, node.id);
				await start(fixture.main, child, "test-Build");
				sessions.push(await fixture.worker(child));
			}
			const write = { path: "sample" };
			expect(await sessions[0]!.toolCall("write", write)).toMatchObject({ input: { path: path.join(left.issue, "sample") } });
			expect(await sessions[1]!.toolCall("write", write)).toMatchObject({ block: true });
			left.main.shutdown();
			expect(await sessions[0]!.toolCall("write", write)).toMatchObject({ block: true });
			await request(sessions[1]!, "StillRunning", "next");
			expect(left.snapshot().summary.spawns).toMatchObject({ total: 1, stopUnconfirmed: 1 });
			expect(right.snapshot().summary.spawns).toMatchObject({ total: 2, queued: 1, active: 1 });
		})));

	test("a stale alias cannot start when its terminal beats registration, or when a prior worker guessed a future session", () =>
		relayFixture(async ({ main, worker, session, snapshot }) => {
			await main.plan([{ id: "Build", title: "Build", needs: [], ...criteria }]);
			const future = childOf(session, "Build-2");
			const stale = await worker(future);
			await request(main, "Build", "test-Build-2");
			await start(main, future, "test-Build-2");
			expect(await stale.dispatch("Stale", "next")).toMatchObject({ block: true });
			expect(snapshot().summary.spawns.active).toBe(0);
			await start(main, future, "test-Build-2", "aborted");
			const rebound = await worker(future);
			await start(main, future, "test-Build-2");
			expect(snapshot().summary.spawns.active).toBe(0);
			expect(await rebound.dispatch("Late", "next")).toMatchObject({ block: true });
		}));

	test("distinct raw labels with the same SDK allocation and repeated names across calls correlate by authenticated session and item", () =>
		relayFixture(async ({ main, issue, session, worker, snapshot }) => {
			await main.plan([{ id: "Check", title: "Check", needs: [], ...reads }]);
			await request(main, "Check", "test-Check");
			const first = childOf(session, "Check");
			await start(main, first, "test-Check");
			const parent = await worker(first);
			const names = ["Same!", "S a m e"];
			const batch = await parent.handlers.get("tool_call")!({
				toolName: "task", toolCallId: "batch",
				input: { context: "Read-only review", isolated: true,
					tasks: names.map(name => ({ name, task: "Check the target", model: "fixture/other", isolated: true })) },
			}, first) as { input: { tasks: Record<string, unknown>[] } };
			expect(batch.input).not.toHaveProperty("isolated");
			for (const [index, item] of batch.input.tasks.entries()) {
				expect(item).toMatchObject({ name: names[index], task: expect.stringContaining(issue) });
				expect(item).not.toHaveProperty("isolated");
				expect(item).not.toHaveProperty("model");
			}
			for (const [itemIndex, spawnKey] of names.entries()) {
				expect(await parent.handlers.get("before_subagent_spawn")!({
					invocationKind: "task", spawnKey, parentToolCallId: "batch", itemIndex,
				}, first)).toMatchObject({ model: "fixture/nested" });
			}
			const second = childOf(first, "Check.Same-2");
			const original = childOf(first, "Check.Same");
			await start(parent, second, "batch", "started", 1);
			await start(parent, original, "batch", "started", 0);
			expect(await parent.toolCall("read", { path: `agent://${original.agent.id}` })).toBeUndefined();
			expect(await parent.toolCall("read", { path: "agent://Check.NotDispatched" })).toMatchObject({ block: true });
			const secondWorker = await worker(second);
			await worker(original);
			expect(snapshot().summary.spawns).toMatchObject({ total: 3, active: 3, queued: 0 });
			await request(secondWorker, "Next", "call-next");
			const last = childOf(second, "Check.Same-2.Next");
			await start(secondWorker, last, "call-next");
			await worker(last);
			expect(snapshot().edges).toContainEqual({ kind: "child", from: "s3", to: "s4" });
			await start(parent, original, "batch", "completed", 0);
			expect(snapshot().cards.find(c => c.id === "s2")).toMatchObject({ state: "succeeded" });
			expect(snapshot().cards.find(c => c.id === "s3")).toMatchObject({ state: "active" });
			await request(parent, names[0]!, "again");
			const repeated = childOf(first, "Check.Same-3");
			const next = await worker(repeated);
			await start(parent, repeated, "again", "started", 1);
			expect(await next.dispatch("TooEarly", "wrong-item")).toMatchObject({ block: true });
			await start(parent, repeated, "again");
			await request(next, "Further", "next");
			expect(snapshot().edges).toContainEqual({ kind: "child", from: "s5", to: "s6" });
		}));

	test("a private sibling owned by a different execution cannot be overwritten by heartbeat or shutdown", () =>
		relayFixture(async ({ root, main, snapshot }) => {
			const goalPath = path.join(root, "abc123de456f7890.goal-v1.json");
			const prior = snapshot();
			const bytes = JSON.stringify({ ...prior, seq: 80, phase: "ended", terminal: true });
			const other = goalPath + ".other";
			fs.writeFileSync(other, bytes, { mode: 0o600 });
			fs.renameSync(other, goalPath);
			expect(snapshot().seq).toBe(80);
			main.shutdown();
			expect(fs.readFileSync(goalPath, "utf8")).toBe(bytes);
			expect(JSON.parse(fs.readFileSync(path.join(root, "abc123de456f7890.json"), "utf8")).ended).toBe(true);
		}));

	test("anonymous SDK call:index lookup is resolved only by its authenticated allocated child on the local bus", () =>
		relayFixture(async ({ main, session, worker, snapshot }) => {
			await main.plan([{ id: "Input", title: "Input", needs: [], ...reads }]);
			await request(main, "Input", "test-Input");
			const child = childOf(session, "Input");
			await start(main, child, "test-Input");
			const parent = await worker(child);
			expect(await parent.handlers.get("tool_call")!({
				toolName: "task", toolCallId: "anonymous", input: { task: "Check the input" },
			}, child)).toMatchObject({ input: { task: expect.stringContaining("Check the input") } });
			expect(await parent.reserve("anonymous:0", "anonymous")).toMatchObject({ model: "fixture/nested" });
			const allocated = childOf(child, "Input.River");
			await start(parent, allocated, "anonymous");
			expect(snapshot().summary.spawns).toMatchObject({ queued: 1, active: 1 });
			const grandchild = await worker(allocated);
			expect(snapshot().summary.spawns).toMatchObject({ queued: 0, active: 2 });
			await request(grandchild, "Input.River.Further", "further");
			expect(snapshot().edges).toContainEqual({ kind: "child", from: "s1", to: "s2" });
		}));

	test("a stale claimant with a different header id cannot take over an admitted slot", () =>
		relayFixture(async ({ main, session, worker }) => {
			await main.plan([{ id: "Input", title: "Input", needs: [], ...reads }]);
			await request(main, "Input", "test-Input");
			const child = childOf(session, "Input");
			await start(main, child, "test-Input");
			const stale = await worker({ ...child, sessionManager: {
				...child.sessionManager, getHeader: () => ({ ...child.sessionManager.getHeader(), id: "previous" }),
			} });
			expect(await stale.dispatch("Blocked", "old")).toMatchObject({ block: true });
			await request(await worker(child), "Input.Current", "live");
		}));

	test("a delayed nested start cannot bypass a stopped intermediate ancestor", () =>
		relayFixture(async ({ main, session, worker, snapshot }) => {
			await main.plan([{ id: "Input", title: "Input", needs: [], ...reads }]);
			await request(main, "Input", "test-Input");
			const child = childOf(session, "Input");
			await start(main, child, "test-Input");
			const a = await worker(child);
			const b = childOf(child, "Input.Branch");
			await request(a, b.agent.id, "b");
			await start(a, b, "b");
			const c = childOf(b, "Input.Branch.Fork");
			const branch = await worker(b);
			await request(branch, c.agent.id, "c");
			await start(branch, c, "c");
			const fork = await worker(c);
			const d = childOf(c, "Input.Branch.Fork.Late");
			await request(fork, d.agent.id, "d");
			await start(a, b, "b", "completed");
			expect(snapshot().summary.spawns.active).toBe(2);
			await start(fork, d, "d");
			expect(snapshot().summary.spawns.active).toBe(2);
			expect(await fork.dispatch("Blocked", "e")).toMatchObject({ block: true });
		}));

	test("a settled nested task cannot later grant a child, but detached pending work retains its reservation", () =>
		relayFixture(async ({ main, session, worker, snapshot }) => {
			await main.plan([{ id: "Input", title: "Input", needs: [], ...reads }]);
			await request(main, "Input", "test-Input");
			const child = childOf(session, "Input");
			await start(main, child, "test-Input");
			const parent = await worker(child);
			for (const detached of [false, true]) {
				const id = detached ? "Input.Pending" : "Input.Released";
				const call = `call-${id}`;
				await request(parent, id, call);
				const sub = childOf(child, id);
				const pending = await worker(sub);
				await parent.handlers.get("tool_result")!({
					toolName: "task", toolCallId: call,
					details: detached ? { async: { type: "task" }, progress: [{ id, index: 0, status: "pending" }] } : { results: [] },
				}, child);
				await start(parent, sub, call);
				expect(snapshot().summary.spawns.active).toBe(detached ? 2 : 1);
				if (detached) await request(pending, "Next", "next");
				else expect(await pending.dispatch("Denied", "next")).toMatchObject({ block: true });
			}
		}));

	test("a technical retry becomes started only after the exact next lifecycle and never creates a strategy return", () =>
		relayFixture(async ({ main, session, worker, snapshot }) => {
			await main.plan([{ id: "Build", title: "Build", needs: [], ...criteria }]);
			const first = childOf(session, "Build");
			await request(main, "Build", "test-Build");
			await start(main, first, "test-Build");
			await worker(first);
			await start(main, first, "test-Build", "failed");
			const retry = snapshot();
			expect(retry.cards.find(c => c.id === "p1")).toMatchObject({ state: "failed", retry: "requested", starts: 1 });
			const clock = Date.now;
			try {
				Date.now = () => clock() + 2_000;
				const second = childOf(session, "Build-2");
				await request(main, "Build-2", "test-Build-2", "Build");
				expect(snapshot().cards.find(c => c.id === "p1")).toMatchObject({ retry: "requested" });
				await start(main, second, "test-Build-2");
				await worker(second);
				const live = snapshot();
				expect(live.cards.find(c => c.id === "p1")).toMatchObject({ state: "active", round: 1, retry: "started", starts: 2 });
				expect(live.cards.find(c => c.id === "s2")).toMatchObject({ state: "active", attempt: { round: 1, ordinal: 2 } });
				expect(live.edges.some(e => e.kind === "return")).toBe(false);
			} finally { Date.now = clock; }
		}));

	test("an unidentifiable worker leaves partial coverage instead of a forged child or unrestricted worker", () =>
		relayFixture(async ({ main, session, worker, snapshot }) => {
			await main.plan([{ id: "Input", title: "Input", needs: [], ...reads }]);
			await request(main, "Input", "test-Input");
			const child = childOf(session, "Input");
			await start(main, child, "test-Input");
			const invalid = await worker({ ...child, sessionManager: { ...child.sessionManager, getHeader: () => ({ parentSession: "/foreign/session.jsonl" }) } });
			expect(await invalid.dispatch("Next", "q1")).toMatchObject({ block: true });
			main.shutdown();
			expect(snapshot().summary.spawns).toMatchObject({ coverage: "partial", total: 1, active: 0, stopUnconfirmed: 1 });
		}));

	test("a refused round shows the lead's decision, then the actual start, without reviving the first physical worker", () =>
		relayFixture(async ({ main, worker, session, snapshot }) => {
			await main.plan([{ id: "Build", title: "Reject empty names", needs: [], ...criteria }]);
			const old = childOf(session, "Build");
			await request(main, "Build", "test-Build");
			const first = await worker(old);
			expect(snapshot().summary.spawns).toMatchObject({ active: 0, queued: 1 });
			await start(main, old, "test-Build");
			useJudge(request => opinion(request, "incomplete"));
			await main.complete("Build");
			const rejected = snapshot();
			expect(rejected.cards.find(c => c.id === "p1")).toMatchObject({ state: "deciding", title: "Reject empty names" });
			expect(rejected.summary.notice).toEqual({ reason: "incomplete", next: "decide", card: "p1", judge: "rejected" });
			expect(rejected.edges.find(e => e.kind === "return")).toMatchObject({ from: "p1", to: "p1", state: "requested", round: 2, notice: { judge: "rejected" } });
			await main.decide("Build", "redo");
			expect(snapshot().cards.find(c => c.id === "s1")).toMatchObject({ superseded: true });
			await request(main, "Build", "test-Build-2");
			expect(snapshot().edges.find(e => e.kind === "return")).toMatchObject({ state: "accepted", round: 2, notice: { judge: "rejected" } });
			const next = childOf(session, "Build-2");
			await start(main, old, "test-Build");
			await start(main, next, "test-Build-2");
			expect(snapshot().summary.spawns.queued).toBe(1);
			await worker(next);
			expect(snapshot().edges.find(e => e.kind === "return")).toMatchObject({ state: "started", round: 2, notice: { judge: "rejected" } });
			expect(await first.reserve("Stale")).toMatchObject({ block: true });
			useJudge();
			await main.complete("Build-2");
			await main.finalize();
			const resolved = snapshot();
			expect(resolved.finalize).toBe("ready");
			expect(resolved.summary.notice).toBeUndefined();
			expect(resolved.edges.some(e => e.kind === "return")).toBe(false);
			expect(resolved.resolvedReturns).toEqual([
				{ card: "p1", round: 1, ordinal: 1, reason: "incomplete", judge: "rejected" },
			]);
			main.shutdown();
			expect(snapshot()).toMatchObject({ finalize: "ready", terminal: true });
		}));
});

describe("lead limits", () => {
	const build = { id: "Build", title: "Build", needs: [], ...criteria };
	const review = { id: "Review", title: "Review", needs: ["Build"], ...reads };
	async function withGoal(fn: (swarm: ReturnType<typeof bootSwarm>, cwd: string) => Promise<void>, enabled = true) {
		const root = fs.mkdtempSync(path.join(os.tmpdir(), "swarm-goal-"));
		const { issue, base } = makeReviewRepo(root);
		const swarm = bootSwarm(root, issue, { "swarm-launch": `single-issue:7:issue/7:${base}`, "swarm-judge": enabled });
		try {
			swarm.start();
			await fn(swarm, issue);
		} finally {
			swarm.shutdown();
			useJudge();
			fs.rmSync(root, { recursive: true, force: true });
		}
	}

	test("the lead cannot investigate two issues alone; the first task batch starts both independent workers", async () => {
		const root = fs.mkdtempSync(path.join(os.tmpdir(), "swarm-first-wave-"));
		const { issue } = makeGroupRepo(root);
		const swarm = bootSwarm(root, issue, { "swarm-issues": "7,8", "swarm-base": "upstream/dev" });
		try {
			swarm.start();
			const view = (iid: number) => `glab issue view ${iid} --comments --repo https://gitlab.example/group/project`;
			for (const iid of [7, 8]) {
				expect(swarm.toolCall("bash", { command: view(iid) })).toMatchObject({ input: { cwd: issue } });
			}
			const source = { path: "src/routes.ts" };
			for (const [tool, input] of [
				["bash", { command: view(7) }], ["bash", { command: view(9) }],
				["bash", { command: `${view(7)} && git grep routes` }], ["bash", { command: "git ls-files" }],
				["read", source], ["find", { query: "inspect routes" }], ["grep", { pattern: "routes" }],
				["eval", { code: "print(1)" }], ["wait", {}],
			] as const) {
				expect(swarm.toolCall(tool, input)).toMatchObject({ block: true, reason: expect.stringContaining("swarm_plan") });
			}

			expect(swarm.toolCall("edit", source)).toMatchObject({ block: true });
			const ids = ["Investigate7", "Investigate8"];
			const result = await swarm.plan([...groupWorkflow(7, "issue/7"), ...groupWorkflow(8)]);
			expect(result?.details).toMatchObject({ ready: ids });
			expect(swarm.toolCall("read", source)).toMatchObject({ block: true, reason: expect.stringMatching(/task.*Investigate7.*Investigate8/) });
			expect(swarm.toolCall("task", { name: "Implement7" })).toMatchObject({ block: true });
			const call = "first-wave";
			const batch = swarm.handlers.get("tool_call")!({
				toolName: "task", toolCallId: call, input: {
					context: "Investigate the two independent reports",
					tasks: ids.map(name => ({ name, steps: ["Find cause", "Explain evidence"], solutionSpace: "cause unknown" })),
				},
			}, swarm.main) as { input: { tasks: { name: string; steps: string[] }[] } };
			expect(batch.input.tasks.map(t => t.name)).toEqual(ids);
			for (const [index, id] of ids.entries()) {
				const steps = batch.input.tasks[index]!.steps;
				expect(steps[0]).toContain(`issue-${index + 7}`);
				expect(steps[1]).toBe("Explain evidence");
				expect(steps).toHaveLength(2);
				expect(await swarm.handlers.get("before_subagent_spawn")!({
					invocationKind: "task", spawnKey: id, parentToolCallId: call, itemIndex: index,
				}, swarm.main)).toBeUndefined();
				expect(swarm.nested(id)).toMatchObject({ block: true });
				expect(swarm.toolCall("read", source)).toMatchObject({ block: true });
				await swarm.events.get("task:subagent:lifecycle")!({ id, status: "started", parentToolCallId: call, index });
				expect(swarm.nested(id)).toBeUndefined();
				expect(swarm.toolCall("read", source, id)).toMatchObject({ input: { path: expect.stringContaining(`issue-${index + 7}`) } });
			}
			expect(swarm.toolCall("wait", {})).toBeUndefined();
			expect(swarm.toolCall("read", source)).toMatchObject({ block: true });
			expect(swarm.toolCall("read", { path: "agent://Investigate7" })).toMatchObject({ input: { path: "agent://Investigate7" } });
		} finally {
			swarm.shutdown();
			fs.rmSync(root, { recursive: true, force: true });
		}
	});

	test("planner discovery and dispatch remain available after the lead reaches the discovery limit", () => withGoal(async swarm => {
		for (let n = 0; n < 3; n++) swarm.toolCall("glob", { path: "src/*" });
		for (const command of ["swarm_plan --help", "swarm_decide --help", "swarm_finalize --help", "swarm_plan -j '{\"action\":\"status\"}'"]) {
			expect(swarm.toolCall("bash", { command })).toBeUndefined();
		}
		expect(swarm.toolCall("read", { path: "README.md" })).toBeUndefined();
		expect(swarm.toolCall("swarm_plan", { nodes: [build, review] })).toBeUndefined();
		expect((await swarm.plan([build, review]))?.details).toMatchObject({ ready: ["Build"] });
		expect(swarm.toolCall("bash", { command: "swarm_plan --help" })).toBeUndefined();
		expect(swarm.toolCall("task", { name: "Build", task: "Run the first stage" })).toMatchObject({ input: { name: "Build" } });
	}));

	test("single-issue intake is bounded, a rejected plan cannot reset it and review follows a worker result", () => withGoal(async (swarm, issue) => {
		for (const name of ["skill://test-driven-development", "help://swarm_plan", "AGENTS.md", "issue://7"]) {
			expect(swarm.toolCall("read", { path: name })).toBeUndefined();
		}
		expect(swarm.toolCall("read", { path: path.join(issue, "README.md") })).toBeUndefined();
		expect(swarm.toolCall("read", { path: path.join(issue, ".gitlab-ci.yml") })).toBeUndefined();
		expect(swarm.toolCall("bash", {
			command: "glab issue view 7 --comments --repo https://gitlab.example.com/group/project && pwd && git branch --show-current",
		})).toBeUndefined();
		expect(swarm.toolCall("glob", { path: "src/*" })).toBeUndefined();
		expect(swarm.toolCall("glob", { path: "tests/*" })).toBeUndefined();
		await swarm.plan([]);
		expect(swarm.toolCall("glob", { path: "**/*" })).toMatchObject({ block: true });
		expect(swarm.toolCall("read", { path: "tracked" })).toMatchObject({ block: true });
		await swarm.plan([build, review]);
		expect(swarm.toolCall("wait", {})).toMatchObject({ block: true, reason: expect.stringContaining("Build") });
		await swarm.finish("Build");
		expect(swarm.toolCall("read", { path: "tracked" })).toBeUndefined();
		expect(swarm.toolCall("bash", { command: "pgrep -f swarm-viewer" })).toBeUndefined();
		expect(swarm.toolCall("bash", { command: "pkill -f swarm-viewer" })).toMatchObject({ block: true });
		expect(swarm.toolCall("task", { name: "Review", task: "Verify the change" })).toMatchObject({ input: { name: "Review" } });
	}));

	test("normal mapped investigation and verification are read-only while the implementer keeps its mapping", async () => {
		const root = fs.mkdtempSync(path.join(os.tmpdir(), "swarm-roles-"));
		const { issue } = makeGroupRepo(root);
		const swarm = bootSwarm(root, issue, { "swarm-issues": "7,8", "swarm-base": "upstream/dev" });
		try {
			swarm.start();
			await swarm.plan([...groupWorkflow(7, "issue/7"), ...groupWorkflow(8)]);
			const input = { path: path.join(issue, "tracked"), content: "candidate" };
			await swarm.begin("Investigate7");
			expect(swarm.toolCall("write", input, "Investigate7")).toMatchObject({ block: true });
			await swarm.complete("Investigate7");
			await swarm.begin("Implement7");
			expect(swarm.toolCall("write", input, "Implement7")).toEqual({ input });
			fs.writeFileSync(input.path, input.content);
			await swarm.complete("Implement7");
			await swarm.begin("Verify7");
			expect(swarm.toolCall("write", input, "Verify7")).toMatchObject({ block: true });
		} finally {
			swarm.shutdown();
			fs.rmSync(root, { recursive: true, force: true });
		}
	});


	test("writers of one checkout run one at a time, and a cancelled Swarm releases nobody", () => withGoal(async swarm => {
		await swarm.plan([build, { ...build, id: "Peer" }]);
		await swarm.begin("Build");
		expect(await swarm.reserve("Peer")).toMatchObject({ block: true });
		await swarm.complete("Build");
		await swarm.begin("Peer");
		swarm.cancel();
		expect(await swarm.nested("Peer")).toMatchObject({ block: true });
		expect((await swarm.finalize()).details).toMatchObject({ state: "blocked" });
		expect((await swarm.plan([build])).details.error).toContain("cancelled");
	}));

});

describe("launch binding", () => {
	test("rejects worker calls even while a main invocation has armed the extension", async () => {
		const root = fs.mkdtempSync(path.join(os.tmpdir(), "swarm-finalize-"));
		const swarm = bootSwarm(root, root);
		try {
			expect((await swarm.finalize())?.details).toEqual(expect.objectContaining({ rejected: true }));
			swarm.start();
			expect((await swarm.finalize(undefined, "sub"))?.details).toMatchObject({
				state: "blocked",
				rejected: true,
			});
			expect((await swarm.finalize())?.details).toMatchObject({ state: "pending", rejected: false });
		} finally {
			swarm.shutdown();
			fs.rmSync(root, { recursive: true, force: true });
		}
	});


	test("a launch without identity or on another issue's branch cannot plan", async () => {
		const root = fs.mkdtempSync(path.join(os.tmpdir(), "swarm-finalize-unbound-"));
		try {
			const { repo, issue, base } = makeReviewRepo(root);
			for (const [cwd, launch] of [[repo, undefined], [issue, `single-issue:7:issue/8:${base}`]] as const) {
				const swarm = bootSwarm(root, cwd, { "swarm-launch": launch });
				try {
					swarm.start();
					expect((await swarm.plan()).details).toMatchObject({ error: expect.any(String) });
					expect(await swarm.reserve("Verify")).toMatchObject({ block: true });
					expect((await swarm.finalize()).details).not.toMatchObject({ state: "ready" });
				} finally {
					swarm.shutdown();
				}
			}
		} finally {
			fs.rmSync(root, { recursive: true, force: true });
		}
	});


	test("a review whose published commit is missing refuses the plan and says how to recover", async () => {
		const root = fs.mkdtempSync(path.join(os.tmpdir(), "swarm-finalize-missing-"));
		const { repo, base } = makeReviewRepo(root);
		const swarm = bootSwarm(root, repo, { "swarm-launch": `mr:101:${base}:${"a".repeat(40)}` });
		try {
			swarm.start();
			expect((await swarm.plan([reviewer("Audit")])).details).toMatchObject({ error: expect.stringContaining("Fetch or restore them") });
			expect((await swarm.finalize()).details).not.toMatchObject({ state: "ready" });
		} finally {
			swarm.shutdown();
			fs.rmSync(root, { recursive: true, force: true });
		}
	});

});

for (const move of ["forward", "rewind"] as const) {
	test(`the launch's DEV commit survives a real remote ${move} while a stage is redone`, async () => {
		const root = fs.mkdtempSync(path.join(os.tmpdir(), "swarm-immutable-dev-"));
		const { issue, repo, dev } = makeGroupRepo(root);
		addDevRemote(root, repo, dev);
		const swarm = bootSwarm(root, issue, { "swarm-issues": "7,8", "swarm-base": "upstream/dev" });
		try {
			swarm.start();
			const nodes = [...groupWorkflow(7, "issue/7"), ...groupWorkflow(8)];
			expect((await swarm.plan(nodes))?.details).not.toHaveProperty("error");
			useJudge(request => opinion(request, "unsupported"));
			await swarm.finish("Investigate7");
			expect(swarm.messages).toHaveLength(1);
			useJudge();
			const remote = path.join(root, "remote.git");
			const moved = move === "forward"
				? git(remote, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.test",
					"commit-tree", `${dev}^{tree}`, "-p", dev, "-m", "next DEV")
				: git(remote, "rev-parse", `${dev}^`);
			git(remote, "update-ref", "refs/heads/dev", moved);
			git(repo, "fetch", "upstream", "+dev:refs/remotes/upstream/dev");
			expect(git(repo, "rev-parse", groupDevRef)).toBe(moved);
			expect((await swarm.decide("Investigate7", "redo")).details).not.toHaveProperty("error");
			expect((await swarm.plan(nodes)).details).not.toHaveProperty("error");
			for (const n of nodes) {
				if (n.stage === "implement") await swarm.implement(n.id, `${repo}.worktrees/issue-${n.issues[0]}`, { [n.id]: "change\n" });
				else await swarm.finish(n.id);
			}
			expect((await swarm.finalize()).details).toMatchObject({ state: "ready" });
			for (const iid of [7, 8]) expect(git(`${repo}.worktrees/issue-${iid}`, "rev-parse", "HEAD")).toBe(dev);
		} finally {
			swarm.shutdown();
			useJudge();
			fs.rmSync(root, { recursive: true, force: true });
		}
	});
}

test("singleton all-verify launch uses a read-only detached DEV checkout, not an issue branch", async () => {
	const root = fs.mkdtempSync(path.join(os.tmpdir(), "swarm-finalize-verify-"));
	const { repo, base } = makeReviewRepo(root);
	const launchId = "0123456789abcdef";
	const verify = `${repo}.worktrees/verify-7-${launchId}`;
	addDevRemote(root, repo, base);
	git(repo, "worktree", "add", "--detach", verify, base);
	const swarm = bootSwarm(root, verify, {
		"swarm-state": path.join(root, `${launchId}.json`),
		"swarm-base": "upstream/dev",
		"swarm-issues": "7",
		"swarm-triaged": true,
		"swarm-verify-only": "7",
	});
	try {
		swarm.start();
		const write = { path: path.join(verify, "blocked"), content: "must not write\n" };
		const beforePlan = swarm.toolCall("write", write);
		await swarm.plan([{
			id: "Verify", title: "Verify", needs: [], ...criteria,
			branch: "verify/issue-7", issues: [7], stage: "verify",
		}]);
		const blocked = { block: true, reason: expect.stringContaining("read-only") };
		expect([beforePlan, swarm.toolCall("write", write)]).toEqual([blocked, blocked]);
		await swarm.finish("Verify");
		expect((await swarm.finalize()).details).toMatchObject({ state: "ready", open: [] });
		expect(git(verify, "rev-parse", "HEAD")).toBe(base);
		fs.writeFileSync(path.join(verify, "unexpected"), "not read-only\n");
		expect((await swarm.finalize()).details).toMatchObject({
			state: "pending", open: [{ text: expect.stringContaining("changed after Verify checked it") }],
		});
	} finally {
		swarm.shutdown();
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("mixed launch guards bind workers to their read-only sibling through replans", async () => {
	const root = fs.mkdtempSync(path.join(os.tmpdir(), "swarm-mixed-guard-"));
	const { repo, issue, base } = makeReviewRepo(root);
	addDevRemote(root, repo, base);
	const launchId = "125ea471";
	const swarm = bootSwarm(root, issue, {
		"swarm-state": path.join(root, `${launchId}.json`),
		"swarm-base": "upstream/dev",
		"swarm-issues": "7,8",
		"swarm-triaged": true,
		"swarm-verify-only": "8",
	});
	try {
		swarm.start();
		const nodes = [
			{ id: "Sibling", title: "Verify sibling", needs: [], ...reads, branch: "verify/issue-8", issues: [8], stage: "verify" },
			{ id: "Investigate", title: "Investigate", needs: [], ...criteria, branch: "issue/7", issues: [7], stage: "investigate" },
			{ id: "Implement", title: "Implement", needs: ["Investigate"], ...criteria, branch: "issue/7", issues: [7], stage: "implement" },
			{ id: "Verify", title: "Verify", needs: ["Implement"], ...criteria, branch: "issue/7", issues: [], stage: "verify" },
		];
		const plan = await swarm.plan(nodes);
		const details = plan?.details as { worktrees?: { dir: string; issues: number[] }[] } | undefined;
		const verify = details?.worktrees?.find((wt) => wt.issues.includes(8));
		if (!verify) throw new Error(`mixed plan did not create the verification worktree: ${JSON.stringify(details)}`);

		const denied = { path: path.join(verify.dir, "example"), content: "change\n" };
		expect(swarm.toolCall("write", denied)).toMatchObject({
			block: true,
			reason: expect.stringContaining("read-only"),
		});
		const allowed = { path: path.join(issue, "example"), content: "change\n" };
		expect(swarm.toolCall("write", allowed)).toMatchObject({ block: true, reason: expect.stringContaining("task") });
		const { task } = swarm.assignment("Sibling", "Run checks");
		expect(task).toContain(verify.dir);
		expect(task).toContain(base);
		expect(task).toContain("detached and read-only");
		expect(swarm.toolCall("read", { path: "tracked" }, "Sibling")).toMatchObject({ block: true });
		await swarm.begin("Sibling");
		for (const replan of [false, true]) {
			if (replan) expect((await swarm.plan(nodes))?.details).toMatchObject({ worktrees: details?.worktrees });
			expect(swarm.toolCall("read", { path: "tracked" }, "Sibling")).toMatchObject({
				input: { path: path.join(verify.dir, "tracked") },
			});
			expect(swarm.toolCall("read", { path: "tracked" }, "Sibling-2")).toMatchObject({ block: true });
			for (const [tool, input] of [
				["write", denied],
				["edit", { path: denied.path }],
				["ast_edit", { paths: [denied.path] }],
			] as const) {
				expect(swarm.toolCall(tool, input, "Sibling")).toMatchObject({
					block: true, reason: expect.stringContaining("read-only"),
				});
			}
			expect(swarm.toolCall("bash", { cwd: issue, command: "git diff --check" }, "Sibling")).toMatchObject({
				block: true, reason: expect.stringContaining(verify.dir),
			});
		}
	} finally {
		swarm.shutdown();
		fs.rmSync(root, { recursive: true, force: true });
	}
});

describe("Swarm group worktree DEV boundary", () => {
	for (const [intent, dirIid, branch, onDev, reason, projectDefault, upstream] of [
		["by branch", 9, "topic/8", false, /not based on DEV/, undefined, undefined],
		["by directory", 8, "legacy/8", false, /not based on DEV/, undefined, undefined],
		["on a protected head", 8, "release", true, /protected branch/, undefined, undefined],
		["on the project's configured default", 8, "prod-eu", true, /protected branch/, "prod-eu", undefined],
		["tracking the project's configured default", 8, "legacy/8", true, /protected upstream/, "prod-eu", "prod-eu"],
		["belonging to another issue", 9, "topic/8", true, /belongs to issue #9/, undefined, undefined],
	] as const) {
		test(`refuses a registered worktree ${intent} before renaming the clean DEV lead`, async () => {
			const root = fs.mkdtempSync(path.join(os.tmpdir(), "swarm-group-reuse-"));
			const { repo, issue, dev, production } = makeGroupRepo(root);
			const existing = `${repo}.worktrees/issue-${dirIid}`;
			git(repo, "worktree", "add", "-b", branch, existing, onDev ? dev : production);
			if (upstream) {
				git(existing, "config", `branch.${branch}.remote`, "upstream");
				git(existing, "config", `branch.${branch}.merge`, `refs/heads/${upstream}`);
			}
			fs.writeFileSync(path.join(existing, "user-work"), "leave this alone\n");
			const before = git(repo, "worktree", "list", "--porcelain");
			const swarm = bootSwarm(root, issue, {
				"swarm-base": "upstream/dev", "swarm-issues": "7,8", "swarm-lead-branch": "issue/7",
				"swarm-default": projectDefault,
			});
			try {
				swarm.start();
				expect((await swarm.plan([...groupWorkflow(7), ...groupWorkflow(8)]))?.details)
					.toMatchObject({ error: expect.stringMatching(reason) });
				expect(git(repo, "worktree", "list", "--porcelain")).toBe(before);
				expect(fs.readFileSync(path.join(existing, "user-work"), "utf8")).toBe("leave this alone\n");
			} finally {
				swarm.shutdown();
				fs.rmSync(root, { recursive: true, force: true });
			}
		});
	}

	test("refuses a lead on a production-only commit even without a rename flag", async () => {
		const root = fs.mkdtempSync(path.join(os.tmpdir(), "swarm-group-lead-"));
		const { repo, issue, production } = makeGroupRepo(root);
		git(issue, "reset", "--hard", production);
		const before = git(repo, "worktree", "list", "--porcelain");
		const swarm = bootSwarm(root, issue, { "swarm-base": "upstream/dev", "swarm-issues": "7,8" });
		try {
			swarm.start();
			expect((await swarm.plan([...groupWorkflow(7), ...groupWorkflow(8)]))?.details)
				.toMatchObject({ error: expect.stringMatching(/not based on DEV/) });
			expect(git(repo, "worktree", "list", "--porcelain")).toBe(before);
		} finally {
			swarm.shutdown();
			fs.rmSync(root, { recursive: true, force: true });
		}
	});

	for (const [source, base, redirected] of [
		["a default branch", "main", false],
		["a branch or tag shadowing a missing remote ref", "upstream/dev", false],
		["a remote ref redirected to the production branch", "upstream/dev", true],
	] as const) {
		test(`rejects ${source} instead of remote DEV`, async () => {
			const root = fs.mkdtempSync(path.join(os.tmpdir(), "swarm-group-invalid-dev-"));
			const { repo, issue, dev } = makeGroupRepo(root);
			if (redirected) {
				git(repo, "symbolic-ref", groupDevRef, "refs/heads/main");
			} else {
				git(repo, "update-ref", "-d", groupDevRef);
				// Both a short-name branch and a fully-qualified-looking tag point at a valid commit.
				git(repo, "branch", "upstream/dev", dev);
				git(repo, "tag", groupDevRef, dev);
			}
			const before = git(repo, "worktree", "list", "--porcelain");
			const swarm = bootSwarm(root, issue, { "swarm-base": base, "swarm-issues": "7,8" });
			try {
				swarm.start();
				expect((await swarm.plan([...groupWorkflow(7), ...groupWorkflow(8)]))?.details)
					.toMatchObject({ error: expect.stringMatching(/remote DEV/) });
				expect(git(repo, "worktree", "list", "--porcelain")).toBe(before);
			} finally {
				swarm.shutdown();
				fs.rmSync(root, { recursive: true, force: true });
			}
		});
	}

	test("preserves DEV-based work and pins all new worktrees and the snapshot when the DEV ref moves", async () => {
		const root = fs.mkdtempSync(path.join(os.tmpdir(), "swarm-group-pin-dev-"));
		const { repo, issue, dev, production } = makeGroupRepo(root);
		const existing = `${repo}.worktrees/issue-8`;
		git(repo, "worktree", "add", "-b", "topic/8", existing, dev);
		git(existing, "config", "branch.topic/8.remote", "upstream");
		git(existing, "config", "branch.topic/8.merge", "refs/heads/dev");
		git(existing, "commit", "--allow-empty", "-m", "already implemented on DEV");
		const existingTip = git(existing, "rev-parse", "HEAD");
		fs.writeFileSync(path.join(existing, "user-work"), "keep this edit\n");
		git(repo, "tag", "upstream/dev", production);
		fs.writeFileSync(path.join(repo, ".git", "hooks", "post-checkout"),
			`#!/bin/sh\nexec git update-ref ${groupDevRef} ${production}\n`, { mode: 0o755 });
		const swarm = bootSwarm(root, issue, {
			"swarm-base": groupDevRef, "swarm-issues": "7,8,9,10", "swarm-lead-branch": "issue/7",
		});
		try {
			swarm.start();
			const planned = await swarm.plan([7, 8, 9, 10].flatMap((iid) => groupWorkflow(iid)));
			expect(planned?.details).toMatchObject({
				worktrees: expect.arrayContaining([
					expect.objectContaining({ dir: issue, realBranch: "topic/7" }),
					expect.objectContaining({ dir: existing, realBranch: "topic/8" }),
				]),
			});
			expect(git(repo, "rev-parse", groupDevRef)).toBe(production);
			expect(git(existing, "rev-parse", "HEAD")).toBe(existingTip);
			expect(fs.readFileSync(path.join(existing, "user-work"), "utf8")).toBe("keep this edit\n");
			for (const iid of [9, 10]) {
				expect(git(`${repo}.worktrees/issue-${iid}`, "rev-parse", "HEAD")).toBe(dev);
			}
			// Work is still checked against the launch's DEV, not against the moved ref.
			for (const iid of [7, 8, 9, 10]) await swarm.finish(`Investigate${iid}`);
		} finally {
			swarm.shutdown();
			fs.rmSync(root, { recursive: true, force: true });
		}
	});

	for (const change of ["off DEV", "onto another branch"]) {
		test(`refuses an existing mapping on replan after moving ${change}`, async () => {
			const root = fs.mkdtempSync(path.join(os.tmpdir(), "swarm-group-replan-"));
			const { repo, issue, production } = makeGroupRepo(root);
			const sibling = `${repo}.worktrees/issue-8`;
			const swarm = bootSwarm(root, issue, {
				"swarm-base": "upstream/dev", "swarm-issues": "7,8", "swarm-lead-branch": "issue/7",
			});
			try {
				swarm.start();
				expect((await swarm.plan([...groupWorkflow(7), ...groupWorkflow(8)]))?.details).toMatchObject({
					worktrees: expect.arrayContaining([expect.objectContaining({ dir: sibling })]),
				});
				if (change === "off DEV") git(sibling, "reset", "--hard", production);
				else git(sibling, "switch", "-c", "different/8");
				const before = git(repo, "worktree", "list", "--porcelain");
				expect((await swarm.plan([...groupWorkflow(7), ...groupWorkflow(8)]))?.details).toMatchObject({
					error: expect.stringMatching(change === "off DEV" ? /not based on DEV/ : /expected branch/),
				});
				expect(git(repo, "worktree", "list", "--porcelain")).toBe(before);
			} finally {
				swarm.shutdown();
				fs.rmSync(root, { recursive: true, force: true });
			}
		});
	}

	test("secondary detached verification survives a repeated plan and a subsequent launch", async () => {
		const root = fs.mkdtempSync(path.join(os.tmpdir(), "swarm-group-verify-lifetime-"));
		const { repo, issue, dev } = makeGroupRepo(root);
		addDevRemote(root, repo, dev);
		try {
			for (const launch of ["c441c441", "f322f322", "c441c441"]) {
				const swarm = bootSwarm(root, issue, {
					"swarm-state": path.join(root, `${launch}.json`),
					"swarm-base": "upstream/dev", "swarm-issues": "7,8", "swarm-triaged": true, "swarm-verify-only": "8",
				});
				try {
					swarm.start();
					const dir = `${repo}.worktrees/verify-8-${launch}`;
					expect((await swarm.plan([
						...groupWorkflow(7),
						{ id: "VerifySibling", title: "Verify", needs: [], ...reads, branch: "verify/8", issues: [8], stage: "verify" },
					]))?.details).toMatchObject({
						worktrees: expect.arrayContaining([expect.objectContaining({ dir, verifyOnly: true })]),
					});
					expect(git(dir, "rev-parse", "HEAD")).toBe(dev);
					expect(git(dir, "branch", "--show-current")).toBe("");
				} finally {
					swarm.shutdown();
				}
			}
			expect(git(repo, "worktree", "list", "--porcelain")).toContain(`worktree ${repo}.worktrees/verify-8-c441c441\n`);
			expect(git(repo, "worktree", "list", "--porcelain")).toContain(`worktree ${repo}.worktrees/verify-8-f322f322\n`);
		} finally {
			fs.rmSync(root, { recursive: true, force: true });
		}
	});

	test("rejects a verification lead aliasing the real branch of an implementation checkout", async () => {
		const root = fs.mkdtempSync(path.join(os.tmpdir(), "swarm-group-verify-alias-"));
		const { repo, dev } = makeGroupRepo(root);
		addDevRemote(root, repo, dev);
		const launchId = "a656eda5";
		const verify = `${repo}.worktrees/verify-7-${launchId}`;
		git(repo, "worktree", "add", "--detach", verify, dev);
		git(repo, "worktree", "add", "-b", "verify/dev", `${repo}.worktrees/issue-8`, dev);
		const before = git(repo, "worktree", "list", "--porcelain");
		const swarm = bootSwarm(root, verify, {
			"swarm-state": path.join(root, `${launchId}.json`),
			"swarm-base": "upstream/dev", "swarm-issues": "7,8,9", "swarm-triaged": true, "swarm-verify-only": "7",
		});
		try {
			swarm.start();
			const planned = await swarm.plan([
				{ id: "VerifyLead", title: "Verify", needs: [], ...reads, branch: "verify/dev", issues: [7], stage: "verify" },
				...groupWorkflow(8), ...groupWorkflow(9),
			]);
			expect(planned?.details).toMatchObject({ error: expect.stringMatching(/alias/) });
			expect(git(repo, "worktree", "list", "--porcelain")).toBe(before);
		} finally {
			swarm.shutdown();
			fs.rmSync(root, { recursive: true, force: true });
		}
	});

	test("rejects replanning two groups via the same existing planned and real aliases", async () => {
		const root = fs.mkdtempSync(path.join(os.tmpdir(), "swarm-group-replan-alias-"));
		const { repo, issue } = makeGroupRepo(root);
		fs.writeFileSync(path.join(issue, "not-renamed"), "user edit\n");
		const swarm = bootSwarm(root, issue, {
			"swarm-base": "upstream/dev", "swarm-issues": "7,8", "swarm-lead-branch": "issue/7",
		});
		try {
			swarm.start();
			const grouped = groupWorkflow(7).map((n) => ({ ...n, issues: n.issues.length ? [7, 8] : [] }));
			expect((await swarm.plan(grouped))?.details).toMatchObject({
				worktrees: [{ dir: issue, plannedBranch: "topic/7", realBranch: "issue/7", issues: [7, 8] }],
			});
			const before = git(repo, "worktree", "list", "--porcelain");
			expect((await swarm.plan([...groupWorkflow(7), ...groupWorkflow(8, "issue/7")]))?.details)
				.toMatchObject({ error: expect.stringMatching(/alias/) });
			expect(git(repo, "worktree", "list", "--porcelain")).toBe(before);
		} finally {
			swarm.shutdown();
			fs.rmSync(root, { recursive: true, force: true });
		}
	});

	test("checks a dirty detached verify-only lead before creating an implementation worktree", async () => {
		const root = fs.mkdtempSync(path.join(os.tmpdir(), "swarm-group-dirty-verify-"));
		const { repo, dev } = makeGroupRepo(root);
		addDevRemote(root, repo, dev);
		const launchId = "0123456789abcdef";
		const verify = `${repo}.worktrees/verify-7-${launchId}`;
		git(repo, "worktree", "add", "--detach", verify, dev);
		fs.writeFileSync(path.join(verify, "unexpected"), "dirty\n");
		const before = git(repo, "worktree", "list", "--porcelain");
		const swarm = bootSwarm(root, verify, {
			"swarm-state": path.join(root, `${launchId}.json`),
			"swarm-base": "upstream/dev", "swarm-issues": "7,8", "swarm-triaged": true, "swarm-verify-only": "7",
		});
		try {
			swarm.start();
			const planned = await swarm.plan([
				{ id: "VerifyLead", title: "Verify", needs: [], ...reads, branch: "verify/7", issues: [7], stage: "verify" },
				...groupWorkflow(8),
			]);
			expect(planned?.details).toMatchObject({ error: expect.stringMatching(/verify/) });
			expect(git(repo, "worktree", "list", "--porcelain")).toBe(before);
		} finally {
			swarm.shutdown();
			fs.rmSync(root, { recursive: true, force: true });
		}
	});
});
