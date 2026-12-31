import { afterEach, expect, test } from "bun:test";
import { spawn } from "node:child_process";
import { copyFileSync, mkdirSync, mkdtempSync, readFileSync, renameSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createInterface } from "node:readline";
import { once } from "node:events";
import { setImmediate } from "node:timers/promises";
import { connect } from "node:net";
import type { GoalSnapshotV1 } from "../logic/goal_snapshot";
import { serveGoalViewer } from "./server";

const capability = "ab".repeat(32);
const other = "cd".repeat(32);
const assets = new Map([
	["index.html", Buffer.from("<div id=root></div>")], ["app.js", Buffer.from("'use strict';")],
	["app.css", Buffer.from("body{margin:0}")], ["private", Buffer.from("not an asset")],
]);

function snapshot(seq: number, terminal = false): GoalSnapshotV1 {
	return {
		v: 1, seq, terminal, phase: terminal ? "ended" : "running", revision: 1, updatedAt: 1_800_000_000_000,
		finalize: "pending", fronts: [], cards: [], edges: [],
		summary: {
			goal: "deliver-issues", issues: { admitted: 1, verifyOnly: 0 },
			spawns: { total: 0, active: 0, queued: 0, stopUnconfirmed: 0, unlinked: 0, coverage: "complete", overflow: [] },
		},
	};
}

const cleanups: (() => Promise<void>)[] = [];
afterEach(async () => {
	for (const cleanup of cleanups.splice(0)) await cleanup();
});

async function launch(token = capability) {
	let feed!: ReadableStreamDefaultController<GoalSnapshotV1>;
	const snapshots = new ReadableStream<GoalSnapshotV1>({ start(controller) { feed = controller; } });
	const server = await serveGoalViewer({ assets, snapshots, capability: token });
	cleanups.push(server.stop);
	const base = `http://127.0.0.1:${server.port}`;
	const get = (path: string, init?: RequestInit) => fetch(base + path, { redirect: "manual", signal: AbortSignal.timeout(1500), ...init });
	const events = (key = token) => get("/events", { headers: { authorization: `Bearer ${key}`, origin: base } });
	return { ...server, feed, base, get, events };
}

function rawStatus(port: number, path: string, headers: string): Promise<number> {
	const socket = connect(port, "127.0.0.1", () => socket.write(`GET ${path} HTTP/1.1\r\n${headers}\r\nConnection: close\r\n\r\n`));
	return once(socket, "data", { signal: AbortSignal.timeout(1000) })
		.then(([data]) => Number(data.toString().split(" ")[1]))
		.finally(() => socket.destroy());
}

test("revokes_terminal_stream_without_allowing_reconnect", async () => {
	const a = await launch();
	const b = await launch(other);
	a.feed.enqueue(snapshot(1));
	const stream = await a.events();
	expect(stream.status).toBe(200);
	expect(stream.headers.get("content-type")).toContain("ndjson");
	expect(stream.headers.get("cache-control")).toContain("no-store");
	expect((await a.events()).status).toBe(403);
	expect((await b.events(capability)).status).toBe(403);
	a.feed.enqueue(snapshot(2, true));
	expect(await stream.text()).toBe([snapshot(1), snapshot(2, true)].map(s => JSON.stringify(s) + "\n").join(""));
	await expect(a.events()).rejects.toThrow();
	await expect(a.get("/")).rejects.toThrow();
	b.feed.enqueue(snapshot(3));
	const independent = await b.events();
	b.feed.close();
	expect(await independent.text()).toBe(JSON.stringify(snapshot(3)) + "\n");
});

test("serves only the offline shell without permitting writes, cross-origin reads or redirects", async () => {
	const { get, events, port, feed } = await launch();
	for (const [path, name, mime] of [["/", "index.html", "text/html"], ["/app.css", "app.css", "text/css"], ["/app.js", "app.js", "javascript"]] as const) {
		const res = await get(path);
		expect(await res.text()).toBe(assets.get(name)!.toString());
		expect(res.headers.get("content-type")).toContain(mime);
		expect(res.headers.get("cache-control")).toContain("no-store");
		expect(res.headers.get("referrer-policy")).toBe("no-referrer");
		const csp = res.headers.get("content-security-policy");
		expect(csp).toContain("default-src 'none'");
		expect(csp).toContain("script-src 'self'");
		expect(csp).toContain("connect-src 'self'");
		expect(csp).not.toContain("unsafe-eval");
	}
	for (const path of ["/private", "/index.html", "/app.js?x", "/%61pp.js", "/events/", "/events?q=1", "/cancel", "/resume"]) {
		const res = await get(path, { headers: { authorization: `Bearer ${capability}` } });
		expect(res.status).toBeGreaterThanOrEqual(400);
		expect(res.headers.get("location")).toBeNull();
		expect(await res.text()).not.toContain(capability);
	}
	for (const method of ["HEAD", "POST", "OPTIONS", "PUT", "DELETE"]) {
		const res = await get("/events", { method, headers: { authorization: `Bearer ${capability}` } });
		expect(res.status).toBe(405);
		expect(res.headers.get("access-control-allow-origin")).toBeNull();
	}
	const host = `Host: 127.0.0.1:${port}`;
	const origin = `Origin: http://127.0.0.1:${port}`;
	const auth = `Authorization: Bearer ${capability}`;
	for (const headers of [host, `${host}\r\nAuthorization: Bearer ${other}`, `${host}\r\nAuthorization: Basic ${capability}`,
		`Host: localhost:${port}\r\n${auth}`, `${host}\r\nOrigin: null\r\n${auth}`, `${host}\r\n${host}\r\n${auth}`,
		`${host}\r\n${origin}\r\n${origin}\r\n${auth}`, `${host}\r\n${auth}\r\n${auth}`]) {
		expect(await rawStatus(port, "/events", headers)).toBeGreaterThanOrEqual(400);
	}
	feed.enqueue(snapshot(1));
	const stream = await events();
	expect(stream.status).toBe(200);
	feed.close();
	expect(await stream.text()).toBe(JSON.stringify(snapshot(1)) + "\n");
});

test("coalesces before connect and rejects private, oversize and non-monotonic frames including false terminal", async () => {
	const { feed, events } = await launch();
	for (let seq = 1; seq <= 50; seq++) feed.enqueue(snapshot(seq));
	const stream = await events();
	expect(stream.status).toBe(200);
	feed.enqueue({ ...snapshot(55), private: "/home/someone" } as GoalSnapshotV1);
	feed.enqueue({ ...snapshot(56), private: "a".repeat(196608) } as GoalSnapshotV1);
	feed.enqueue({ ...snapshot(57, true), phase: "running" });
	feed.enqueue(snapshot(49));
	feed.enqueue(snapshot(50, true));
	feed.enqueue(snapshot(51, true));
	expect(await stream.text()).toBe(`${JSON.stringify(snapshot(50))}\n${JSON.stringify(snapshot(51, true))}\n`);
});

test("terminal before subscription or publisher EOF never leaves a readable listener", async () => {
	for (const ended of [false, true]) {
		const { feed, events } = await launch();
		if (ended) feed.enqueue(snapshot(1, true));
		else feed.close();
		await setImmediate();
		await expect(events()).rejects.toThrow();
	}
});

test("disconnect revokes the listener and stop is bounded even with a stalled request", async () => {
	const { port, get, feed, stop } = await launch();
	const stalled = connect(port, "127.0.0.1");
	const closed = once(stalled, "close");
	stalled.write("GET / HTTP/1.1\r\n");
	feed.enqueue(snapshot(1));
	const viewer = connect(port, "127.0.0.1");
	viewer.write(`GET /events HTTP/1.1\r\nHost: 127.0.0.1:${port}\r\nAuthorization: Bearer ${capability}\r\n\r\n`);
	const [data] = await once(viewer, "data");
	viewer.destroy();
	expect(data.toString()).toContain("200");
	await closed;
	await expect(get("/")).rejects.toThrow();
	await Promise.all([stop(), stop()]);
}, 2000);

test("stopping while a producer is idle immediately releases its subscription", async () => {
	const pending = Promise.withResolvers<IteratorResult<GoalSnapshotV1>>();
	let subscribed = true;
	const snapshots = {
		[Symbol.asyncIterator]() { return this; },
		next() { return pending.promise; },
		async return() {
			subscribed = false;
			pending.resolve({ done: true, value: undefined });
			return pending.promise;
		},
	};
	const server = await serveGoalViewer({ assets, snapshots, capability });
	await server.stop();
	expect(subscribed).toBe(false);
});

test("a subscriber that stops reading cannot hold the terminal drain open", async () => {
	const { port, feed, closed, get } = await launch();
	const reader = connect(port, "127.0.0.1");
	try {
		feed.enqueue(snapshot(1));
		reader.write(`GET /events HTTP/1.1\r\nHost: 127.0.0.1:${port}\r\nAuthorization: Bearer ${capability}\r\n\r\n`);
		const [data] = await once(reader, "data");
		expect(data.toString()).toContain("200");
		reader.pause();
		// Valid dense DAG: enough data to exceed the real socket's send buffer.
		const cards = Array.from({ length: 72 }, (_, i) => ({
			kind: "plan", id: `p${i + 1}`, stage: "step", state: "pending", round: 1, starts: 0, front: "f1",
		} as const));
		const edges = cards.flatMap(({ id: to }, i) => cards.slice(0, i).map(({ id: from }) => ({ kind: "dependency", from, to } as const)));
		const large = { ...snapshot(2), cards, edges, fronts: [{ id: "f1", kind: "implementation", issues: 1 }] } as const;
		for (let seq = 2; seq < 48; seq++) feed.enqueue({ ...large, seq });
		feed.enqueue(snapshot(48, true));
		await closed;
		await expect(get("/")).rejects.toThrow();
	} finally {
		reader.destroy();
	}
}, 2500);

test("no empty bundle or malformed capability can acquire a listener", async () => {
	for (const [files, key] of [[new Map(), capability], [assets, ""], [assets, "0".repeat(63)]] as const) {
		const result = serveGoalViewer({ assets: files, snapshots: new ReadableStream(), capability: key });
		result.then(server => cleanups.push(server.stop), () => {});
		await expect(result).rejects.toThrow();
	}
});

// Run the real Node entry under an isolated package root. No joint build,
// launch-time loader, installed dependencies or UI sources are involved.
function fixture(acceleratedClock = false) {
	const dir = mkdtempSync(join(tmpdir(), "goal-viewer-"));
	for (const subdir of ["viewer", "logic", "swarm"]) mkdirSync(join(dir, subdir));
	const entry = join(dir, "viewer", "server.ts");
	const source = new URL("./server.ts", import.meta.url);
	if (acceleratedClock) {
		// Scale only this private module's monotonic clock. Keep Node, the
		// restricted listener, actual stdin ownership and HTTP client real.
		writeFileSync(entry, "const performance = {now: () => globalThis.performance.now() * 200};\n" + readFileSync(source, "utf8"));
	} else copyFileSync(source, entry);
	const codec = ["goal_snapshot.ts", "types.ts"];
	for (const name of codec) copyFileSync(new URL(`../logic/${name}`, import.meta.url), join(dir, "logic", name));
	for (const [name, bytes] of assets) writeFileSync(join(dir, "viewer", name), bytes);
	const id = "12345678abcdef";
	const goal = join(dir, "swarm", `${id}.goal-v1.json`);
	const publish = (frame: GoalSnapshotV1, path = goal) => {
		writeFileSync(path + ".tmp", JSON.stringify(frame), { mode: 0o600 });
		renameSync(path + ".tmp", path);
	};
	cleanups.push(async () => rmSync(dir, { recursive: true, force: true }));
	function start(path = goal) {
		// The unbundled test entry additionally needs the codec; production
		// inlines it and grants only the four artifacts and one projection.
		const reads = [entry, ...codec.map(name => join(dir, "logic", name)), path,
			...["index.html", "app.js", "app.css"].map(name => join(dir, "viewer", name))];
		const args = ["--permission", "--allow-net", ...reads.map(file => `--allow-fs-read=${file}`), entry, id, path];
		const proc = spawn("/usr/bin/node", args, { cwd: dir, env: { PATH: "/usr/bin:/bin" } });
		const lines = createInterface({ input: proc.stdout })[Symbol.asyncIterator]();
		let stderr = "";
		proc.stderr.on("data", data => { stderr += data; });
		// Node 26 prints a process-wide warning for --allow-net; the service
		// itself may never emit a path, launch argument or binding on stderr.
		const netWarning = /^\(node:\d+\) ExperimentalWarning: The flag --allow-net is under experimental phase\.\n\(Use `node --trace-warnings \.\.\.` to show where the warning was created\)\n$/;
		const exited = once(proc, "close").then(([status]) => ({ status, diagnostic: stderr !== "" && !netWarning.test(stderr) }));
		cleanups.unshift(async () => {
			proc.kill("SIGKILL");
			await exited;
		});
		async function binding() {
			const { value } = await lines.next();
			const match = /^http:\/\/127\.0\.0\.1:(\d+)\/#([a-f0-9]{64})$/.exec(value ?? "");
			if (!match) throw new Error("No private viewer binding");
			const base = `http://127.0.0.1:${match[1]}`;
			return { base, key: match[2]!, port: Number(match[1]) };
		}
		return { proc, lines, exited, binding };
	}
	return { dir, goal, publish, start };
}

if (process.platform === "linux") test("parallel Node viewers have distinct 15-character Linux process names", async () => {
	const { start } = fixture();
	const a = start(), b = start();
	await Promise.all([a.binding(), b.binding()]);
	const names = [a, b].map(({ proc }) => readFileSync(`/proc/${proc.pid}/comm`, "utf8"));
	expect(names.every(name => /^v[0-9a-f]{14}\n$/.test(name))).toBe(true);
	expect(names[0] !== names[1]).toBe(true);
}, 3000);

test("Node admits a single browser before the CLI session starts and delivers only real frames", async () => {
	const { start, publish } = fixture();
	const child = start();
	const { base, key } = await child.binding();
	const subscribe = () => fetch(base + "/events", {
		headers: { authorization: `Bearer ${key}` }, signal: AbortSignal.timeout(2000),
	});
	const stream = await subscribe();
	expect(stream.status).toBe(200);
	expect((await subscribe()).status).toBe(403);
	const first = { ...snapshot(1), phase: "planning" as const, updatedAt: Date.now() };
	publish(first);
	const reader = stream.body!.getReader();
	expect(new TextDecoder().decode((await reader.read()).value)).toBe(`${JSON.stringify(first)}\n`);
	child.proc.stdin.end();
	expect((await reader.read()).done).toBe(true);
	expect(await child.exited).toEqual({ status: 0, diagnostic: false });
}, 3000);

test("the orchestrator owns the feed across reloads; only the exact approved response receives projections", async () => {
	const { start, publish } = fixture();
	const child = start();
	const { base, key } = await child.binding();
	const first = { ...snapshot(1), updatedAt: Date.now() };
	publish(first);
	const open = (headers: Record<string, string>) => fetch(base + "/events", { headers, signal: AbortSignal.timeout(3000) });
	const auth = { authorization: `Bearer ${key}` };
	const initial = await open(auth);
	const reader = initial.body!.getReader();
	const decode = (data?: Uint8Array) => new TextDecoder().decode(data);
	expect(decode((await reader.read()).value)).toBe(JSON.stringify(first) + "\n");
	expect((await child.lines.next()).value).toBe("connected");
	await reader.cancel();
	expect((await child.lines.next()).value).toBe("detached");
	expect((await fetch(base)).status).toBe(200);
	expect((await open(auth)).status).toBe(403);
	expect((await open({})).status).toBe(403);

	const reload = async () => {
		const response = await open({ "x-swarm-reload": "1" });
		const tag = response.headers.get("x-swarm-reload");
		expect(tag).toMatch(/^[0-9a-f]{32}$/);
		expect((await child.lines.next()).value).toBe(`reload ${tag}`);
		return { tag, reader: response.body!.getReader() };
	};
	const abandoned = await reload();
	await abandoned.reader.cancel();
	expect((await child.lines.next()).value).toBe("withdrawn");
	const resumed = await reload();
	expect(resumed.tag).not.toBe(abandoned.tag);
	child.proc.stdin.write(`reload ${abandoned.tag}\n`);
	expect((await open(auth)).status).toBe(403);
	child.proc.stdin.write(`reload ${resumed.tag}\n`);
	expect((await child.lines.next()).value).toBe("connected");
	expect(decode((await resumed.reader.read()).value)).toBe(JSON.stringify(first) + "\n");
	const latest = { ...snapshot(2), updatedAt: Date.now() };
	publish(latest);
	expect(decode((await resumed.reader.read()).value)).toBe(JSON.stringify(latest) + "\n");
	const final = { ...snapshot(3, true), updatedAt: Date.now() };
	publish(final);
	expect(decode((await resumed.reader.read()).value)).toBe(JSON.stringify(final) + "\n");
	expect((await resumed.reader.read()).done).toBe(true);
	expect(await child.exited).toEqual({ status: 0, diagnostic: false });
	await expect(fetch(base)).rejects.toThrow();
}, 4000);

test("a supervised handoff keeps the same stream, requires owner proof for F5 and revokes on close", async () => {
	const { start, publish } = fixture();
	const child = start();
	const { base, key } = await child.binding();
	const secret = "e7".repeat(16);
	const owner = (action: string, proof = secret) => fetch(base + "/owner", {
		method: "POST", headers: { authorization: `Owner ${proof}`, "x-swarm-control": action },
		signal: AbortSignal.timeout(2500),
	});
	const live = await fetch(base + "/events", { headers: { authorization: `Bearer ${key}` } });
	const reader = live.body!.getReader();
	expect((await child.lines.next()).value).toBe("connected");
	expect((await owner("status")).status).toBe(403);
	child.proc.stdin.end(`handoff ${secret}\n`);
	expect((await child.lines.next()).value).toBe("handoff");
	expect((await owner("close", "0".repeat(32))).status).toBe(403);
	expect(await (await owner("status")).text()).toBe("connected");
	const first = { ...snapshot(1), updatedAt: Date.now() };
	publish(first);
	expect(new TextDecoder().decode((await reader.read()).value)).toBe(JSON.stringify(first) + "\n");
	await reader.cancel();
	const next = await fetch(base + "/events", { headers: { "x-swarm-reload": "1" } });
	const tag = next.headers.get("x-swarm-reload");
	expect(tag).toMatch(/^[a-f0-9]{32}$/);
	expect(await (await owner("status")).text()).toBe(`reload ${tag}`);
	expect((await owner(`reload ${tag}`, "0".repeat(32))).status).toBe(403);
	expect(await (await owner(`reload ${tag}`)).text()).toBe("connected");
	expect(await (await owner("close")).text()).toBe("closed");
	expect(await next.text()).toBe(JSON.stringify(first) + "\n");
	expect(await child.exited).toEqual({ status: 0, diagnostic: false });
	await expect(fetch(base)).rejects.toThrow();
}, 4500);

test("a reload outside the owning pane receives no bytes, even when the orchestrator ends", async () => {
	const { start, publish } = fixture();
	publish({ ...snapshot(1), updatedAt: Date.now() });
	const child = start();
	const { base, key } = await child.binding();
	const live = await fetch(base + "/events", { headers: { authorization: `Bearer ${key}` } });
	expect((await child.lines.next()).value).toBe("connected");
	const pending = await fetch(base + "/events", { headers: { "x-swarm-reload": "1" } });
	expect((await child.lines.next()).value).toBe(`reload ${pending.headers.get("x-swarm-reload")}`);
	child.proc.stdin.write(`reload ${"0".repeat(32)}\n`);
	const final = { ...snapshot(2, true), updatedAt: Date.now() };
	publish(final);
	expect((await live.text()).endsWith(JSON.stringify(final) + "\n")).toBe(true);
	expect(await pending.text()).toBe("");
	expect(await child.exited).toEqual({ status: 0, diagnostic: false });
});

test("a browser with no published frame is released independently of the host or subscriber", async () => {
	const child = fixture(true).start();
	const { base, key } = await child.binding();
	const stream = await fetch(base + "/events", { headers: { authorization: `Bearer ${key}` } });
	expect(stream.status).toBe(200);
	expect((await child.lines.next()).value).toBe("connected");
	expect(await stream.text()).toBe("");
	expect((await child.lines.next()).value).toBe("stale");
	expect(await child.exited).toEqual({ status: 0, diagnostic: false });
	await expect(fetch(base)).rejects.toThrow();
}, 3500);

test("a planning gap beyond 20s does not lose the subscriber; stale frames cannot revive it", async () => {
	const { start, publish } = fixture(true);
	const first = { ...snapshot(7), phase: "planning" as const, updatedAt: Date.now() };
	publish(first);
	const child = start();
	const { base, key } = await child.binding();
	const auth = { headers: { authorization: `Bearer ${key}` }, signal: AbortSignal.timeout(1800) };
	const stream = await fetch(base + "/events", auth);
	const reader = stream.body!.getReader(), decoder = new TextDecoder();
	const next = async () => decoder.decode((await reader.read()).value);
	expect(await next()).toBe(`${JSON.stringify(first)}\n`);
	publish({ ...snapshot(8), updatedAt: Date.now() - 60_000 });
	expect((await child.lines.next()).value).toBe("connected");
	expect((await child.lines.next()).value).toBe("delayed");
	expect((await fetch(base + "/events", auth)).status).toBe(403);
	const planned = { ...snapshot(9), updatedAt: Date.now() };
	publish(planned);
	expect(await next()).toBe(`${JSON.stringify(planned)}\n`);
	const terminal = { ...snapshot(10, true), updatedAt: Date.now() };
	publish(terminal);
	expect(await next()).toBe(`${JSON.stringify(terminal)}\n`);
	expect((await reader.read()).done).toBe(true);
	expect(await child.exited).toEqual({ status: 0, diagnostic: false });
}, 2500);

test("after the first projection a frozen CLI expires on its shorter observation window", async () => {
	const { start, publish } = fixture(true);
	const first = { ...snapshot(7), updatedAt: Date.now() };
	publish(first);
	const child = start();
	const { base, key } = await child.binding();
	const stream = await fetch(base + "/events", { headers: { authorization: `Bearer ${key}` } });
	expect((await child.lines.next()).value).toBe("connected");
	expect(await stream.text()).toBe(`${JSON.stringify(first)}\n`);
	expect((await child.lines.next()).value).toBe("delayed");
	expect((await child.lines.next()).value).toBe("stale");
	expect(await child.exited).toEqual({ status: 0, diagnostic: false });
}, 1500);

test("Node honors host EOF while still waiting for the first atomic projection", async () => {
	const child = fixture().start();
	const { base } = await child.binding();
	child.proc.stdin.end();
	expect(await child.exited).toEqual({ status: 0, diagnostic: false });
	await expect(fetch(base)).rejects.toThrow();
});

test("Node serves only the launch sibling; stdin EOF revokes and explicit live reopen gets a different capability", async () => {
	const { goal, start, publish } = fixture();
	const first = { ...snapshot(7), updatedAt: Date.now() };
	publish(snapshot(99, true), goal.replace(".goal-v1", ""));
	publish(snapshot(98, true), goal.replace(".goal-v1", ".mailbox"));
	publish(first);
	const owner = start();
	const initial = await owner.binding();
	const request = (base: string, key: string) => fetch(base + "/events", {
		headers: { authorization: `Bearer ${key}` }, signal: AbortSignal.timeout(1500),
	});
	const stream = await request(initial.base, initial.key);
	expect(stream.status).toBe(200);
	owner.proc.stdin.end();
	expect(await stream.text()).toBe(`${JSON.stringify(first)}\n`);
	expect(await owner.exited).toEqual({ status: 0, diagnostic: false });
	await expect(fetch(initial.base)).rejects.toThrow();

	const reopen = start();
	const second = await reopen.binding();
	expect(initial.key === second.key).toBe(false);
	expect((await request(second.base, initial.key)).status).toBe(403);
	const auth = `Authorization: Bearer ${second.key}`;
	expect(await rawStatus(second.port, "/events", `Host: 127.0.0.1:${second.port}\r\n${auth}\r\n${auth}`)).toBeGreaterThanOrEqual(400);
	const next = await request(second.base, second.key);
	const final = { ...snapshot(8, true), updatedAt: Date.now() };
	publish(final);
	expect(await next.text()).toBe(`${JSON.stringify(first)}\n${JSON.stringify(final)}\n`);
	expect(await reopen.exited).toEqual({ status: 0, diagnostic: false });
	const late = start();
	expect((await late.lines.next()).value).toBe("terminal");
	expect(await late.exited).toEqual({ status: 0, diagnostic: false });
});

test("Node fails closed on absent assets, stale state, path substitution or a symlink to another launch", async () => {
	const { dir, goal, start, publish } = fixture();
	const other = goal.replace("12345678abcdef", "87654321");
	publish({ ...snapshot(1), updatedAt: Date.now() }, other);
	symlinkSync(other, goal);
	for (const source of [other, goal]) {
		const child = start(source);
		expect(await child.exited).toEqual({ status: 1, diagnostic: false });
		expect((await child.lines.next()).done).toBe(true);
	}
	publish({ ...snapshot(1), updatedAt: Date.now() - 60000 });
	const stale = start();
	expect((await stale.lines.next()).value).toBe("stale");
	expect(await stale.exited).toEqual({ status: 0, diagnostic: false });
	publish({ ...snapshot(2), updatedAt: Date.now() });
	rmSync(join(dir, "viewer", "app.js"));
	const missing = start();
	expect(await missing.exited).toEqual({ status: 1, diagnostic: false });
	expect((await missing.lines.next()).done).toBe(true);
});
