import { expect, spyOn, test } from "bun:test";
import { createHash } from "crypto";
import * as fs from "fs";
import * as path from "path";
import { GoalRelay, GoalWorker, type SessionIdentity, type WorkerPolicy } from "./goal_relay";
import type { SpawnRef } from "./goal_projection";

const events = { on: () => undefined };
const policy: WorkerPolicy = { readOnly: false, model: null, place: { kind: "worker", worktree: "/project/issue-7" } };

function session(file: string, id: string, parent?: string): SessionIdentity {
	return {
		agent: parent ? { kind: "sub", id, depth: 1, parentId: "main" } : { kind: "main", id, depth: 0 },
		sessionManager: {
			getSessionFile: () => file,
			getSessionId: () => id,
			getHeader: () => ({ id, parentSession: parent }),
		},
	};
}

// The original address is shared by independent extension runtimes.
function route(base: string, file: string) {
	return path.join(base, `omp-swarm-${createHash("sha256").update(file).digest("hex").slice(0, 40)}`);
}

type Fixture = {
	primary: string;
	runtime: string;
	file: string;
	childFile: string;
	main: SessionIdentity;
	child: SessionIdentity;
	ref: SpawnRef;
	relay: GoalRelay;
	worker: GoalWorker;
	signals: string[];
};

function fixture(root: string): Fixture {
	const primary = path.join(root, "tmp");
	const runtime = path.join(root, "run");
	fs.mkdirSync(primary, { mode: 0o700 });
	fs.mkdirSync(runtime, { mode: 0o700 });
	const file = path.join(root, "root.jsonl");
	const childFile = path.join(root, "root", "Build.jsonl");
	const main = session(file, "main");
	const child = session(childFile, "Build", file);
	const ref: SpawnRef = { parentSession: file, callId: "build", item: 0, childId: "Build", attemptId: "try-build" };
	const signals: string[] = [];
	const relay = new GoalRelay(main, attempt => attempt === ref.attemptId ? policy : undefined, signal => signals.push(signal.kind));
	return { primary, runtime, file, childFile, main, child, ref, relay, worker: new GoalWorker(), signals };
}

function withRelay(run: (f: Fixture) => Promise<void>) {
	return async () => {
		const root = fs.mkdtempSync("/var/tmp/gr-");
		const prior = { TMPDIR: process.env.TMPDIR, XDG_RUNTIME_DIR: process.env.XDG_RUNTIME_DIR };
		let f: Fixture | undefined;
		try {
			f = fixture(root);
			process.env.TMPDIR = f.primary;
			process.env.XDG_RUNTIME_DIR = f.runtime;
			await run(f);
		} finally {
			f?.worker.close();
			f?.relay.close();
			for (const [name, value] of Object.entries(prior)) {
				if (value === undefined) delete process.env[name];
				else process.env[name] = value;
			}
			fs.rmSync(root, { recursive: true, force: true });
		}
	};
}

async function expectLease({ relay, worker, child, childFile, ref }: Fixture) {
	relay.prepare(ref);
	await worker.connect(child, events);
	expect(await worker.guard(child)).toBeUndefined();
	expect(relay.confirm(childFile, ref)).toBe(true);
	expect(await worker.guard(child)).toEqual(policy);
}

async function expectNoLease({ relay, worker, child, childFile, ref }: Fixture) {
	relay.prepare(ref);
	expect(relay.confirm(childFile, ref)).toBe(true);
	await worker.connect(child, events);
	expect(await worker.guard(child)).toBeUndefined();
}

test.serial("the primary relay grants a live lease even when runtime and temp are the same directory", withRelay(async f => {
	process.env.XDG_RUNTIME_DIR = f.primary;
	await f.relay.listen();
	await expectLease(f);
	expect(f.relay.unavailable).toBe(false);
}));

test.serial("an unsearchable optional runtime directory does not disable the primary channel", withRelay(async f => {
	fs.chmodSync(f.runtime, 0o600);
	try {
		await f.relay.listen();
		await expectLease(f);
	} finally {
		fs.chmodSync(f.runtime, 0o700);
	}
}));

test.serial("a quota failure creating the primary channel still grants a lease through runtime storage", withRelay(async f => {
	const quota = spyOn(fs, "mkdirSync").mockImplementationOnce(() => {
		throw Object.assign(new Error("quota"), { code: "EDQUOT" });
	});
	try { await f.relay.listen(); }
	finally { quota.mockRestore(); }
	await expectLease(f);
	expect(fs.lstatSync(path.join(route(f.runtime, f.file), "bus")).isSocket()).toBe(true);
	expect(f.relay.unavailable).toBe(false);
	expect(f.signals).toEqual([]);
}));

test.serial("a partial key write on the primary route does not leave an ambiguous channel", withRelay(async f => {
	const quota = spyOn(fs, "writeFileSync").mockImplementationOnce(() => {
		throw Object.assign(new Error("quota"), { code: "EDQUOT" });
	});
	try { await f.relay.listen(); }
	finally { quota.mockRestore(); }
	await expectLease(f);
}));

test.serial("storage exhaustion reports an unavailable file-backed relay without private details", withRelay(async f => {
	const quota = spyOn(fs, "mkdirSync").mockImplementation(() => {
		throw Object.assign(new Error("quota"), { code: "EDQUOT" });
	});
	try { await f.relay.listen(); }
	finally { quota.mockRestore(); }
	expect(f.relay.unavailable).toBe(true);
	expect(f.signals).toEqual(["partial"]);
	await expectNoLease(f);
}));

test.serial("a missing route grants no lease; deliberately fileless main is not a startup failure", withRelay(async f => {
	await expectNoLease(f);
	const fileless = new GoalRelay({ agent: f.main.agent }, () => undefined, () => {});
	try {
		await fileless.listen();
		expect(fileless.unavailable).toBe(false);
	} finally { fileless.close(); }
}));

test.serial("a stale channel denies startup without changing its contents or opening another route", withRelay(async f => {
	const stale = route(f.primary, f.file);
	fs.mkdirSync(stale, { mode: 0o700 });
	const marker = path.join(stale, "sentinel");
	fs.writeFileSync(marker, "stale");
	await f.relay.listen();
	expect(f.relay.unavailable).toBe(true);
	expect(f.signals).toEqual(["partial"]);
	expect(fs.readFileSync(marker, "utf8")).toBe("stale");
	await expectNoLease(f);
}));

test.serial("a live fallback is not replaced after the primary temp directory becomes available", withRelay(async f => {
	fs.rmdirSync(f.primary);
	await f.relay.listen();
	fs.mkdirSync(f.primary, { mode: 0o700 });
	const competing = new GoalRelay(f.main, () => undefined, () => {});
	try {
		await competing.listen();
		expect(competing.unavailable).toBe(true);
		await expectLease(f);
	} finally { competing.close(); }
}));

test.serial("a worker refuses multiple matching routes even if one would grant a lease", withRelay(async f => {
	await f.relay.listen();
	fs.mkdirSync(route(f.runtime, f.file), { mode: 0o700 });
	await expectNoLease(f);
}));

test.serial("a worker never authenticates with a key readable by other users", withRelay(async f => {
	await f.relay.listen();
	fs.chmodSync(path.join(route(f.primary, f.file), "key"), 0o644);
	await expectNoLease(f);
}));

test.serial("the orchestrator approves read-only glab calls and refuses mutations", withRelay(async f => {
	await f.relay.listen();
	await expectLease(f);
	expect(await f.worker.glab(f.child, ["glab", "issue", "view", "5"])).toEqual({ allow: true });
	expect(await f.worker.glab(f.child, ["glab", "mr", "merge", "5"])).toMatchObject({ allow: false });
}));
