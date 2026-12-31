import { randomBytes, timingSafeEqual } from "node:crypto";
import { once } from "node:events";
import { closeSync, constants, fstatSync, openSync, readSync, realpathSync } from "node:fs";
import { createServer, type IncomingMessage, type ServerResponse } from "node:http";
import { basename, dirname, isAbsolute, join } from "node:path";
import { createInterface } from "node:readline";
import { setTimeout as delay } from "node:timers/promises";
import { fileURLToPath } from "node:url";
import { GOAL_SNAPSHOT_MAX_BYTES, parseGoalSnapshot, type GoalSnapshotV1 } from "../logic/goal_snapshot.ts";

const routes: Record<string, { name: string; mime: string }> = {
	"/": { name: "index.html", mime: "text/html" },
	"/app.css": { name: "app.css", mime: "text/css" },
	"/app.js": { name: "app.js", mime: "text/javascript" },
};
const headers = {
	"Cache-Control": "no-store",
	"Content-Security-Policy": "default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
	"Cross-Origin-Resource-Policy": "same-origin",
	"Referrer-Policy": "no-referrer",
	"X-Content-Type-Options": "nosniff",
	Connection: "close",
};

function sameOrigin(req: IncomingMessage, host: string): boolean {
	// Node collapses repeated Host and Authorization fields in req.headers.
	let hosts = 0, origins = 0, tokens = 0;
	for (let i = 0; i < req.rawHeaders.length; i += 2) {
		switch (req.rawHeaders[i]!.toLowerCase()) {
			case "host": hosts++; break;
			case "origin": origins++; break;
			case "authorization": tokens++; break;
		}
	}
	return hosts === 1 && origins <= 1 && tokens <= 1 && req.headers.host === host
		&& (!origins || req.headers.origin === `http://${host}`);
}

type ViewerOptions = {
	assets: ReadonlyMap<string, Uint8Array>;
	snapshots: AsyncIterable<GoalSnapshotV1>;
	capability: string;
};

export function serveGoalViewer(options: ViewerOptions) {
	return listen(options, candidate => {
		const json = JSON.stringify(candidate);
		const frame = parseGoalSnapshot(Buffer.from(json));
		if (frame) return { frame, json };
	});
}

// Keep the producer's own iterator: wrapping a blocked next() in an async
// generator would postpone return() indefinitely on observer disconnect.
async function listen(
	{ assets, snapshots, capability }: ViewerOptions,
	encode: (value: GoalSnapshotV1) => { frame: GoalSnapshotV1; json: string } | undefined,
	notifyOwner?: (event: string) => void,
) {
	if (!/^[a-f0-9]{64}$/.test(capability) || Object.values(routes).some(({ name }) => !assets.get(name)?.byteLength)) {
		throw new Error("Viewer unavailable");
	}
	const expected = Buffer.from(`Bearer ${capability}`);
	let subscriber: ServerResponse | undefined;
	let pending: { tag: string; res: ServerResponse; timer: NodeJS.Timeout } | undefined;
	let latest: string | undefined;
	let warming: NodeJS.Timeout | undefined;
	let paused = false;
	let dirty = false;
	let stopping = false;
	let authenticated = false;
	let supervisor: Buffer | undefined;
	let lease: NodeJS.Timeout | undefined;

	// A linked-plugin reload replaces the parent's Luau VM and closes its
	// stdin. Only an explicitly transferred, already authenticated viewer
	// can survive that EOF. No successor within the lease means revocation.
	function renew() {
		clearTimeout(lease);
		lease = setTimeout(() => finish(), 15_000);
	}

	function handoff(key: string) {
		if (!notifyOwner || !authenticated || stopping || supervisor || !/^[a-f0-9]{32}$/.test(key)) return false;
		supervisor = Buffer.from(`Owner ${key}`);
		renew();
		return true;
	}

	// Retain just the newest validated frame, even between documents. Replaying
	// it must never advance the orchestrator's sequence or heartbeat deadline.
	function flush() {
		const res = subscriber;
		if (!res || !dirty || paused || stopping) return;
		dirty = false;
		paused = !res.write(latest ?? "\n");
		if (paused) res.once("drain", () => {
			if (subscriber !== res) return;
			paused = false;
			flush();
		});
	}

	function attach(res: ServerResponse) {
		const previous = subscriber;
		subscriber = res;
		authenticated = true;
		previous?.end();
		expected.fill(0);
		paused = false;
		dirty = latest !== undefined || res.headersSent;
		clearInterval(warming);
		const detach = () => {
			if (subscriber !== res || stopping) return;
			subscriber = undefined;
			clearInterval(warming);
			// F5 closes the old stream before WebKit requests the new shell.
			// Only the launch owner or its projection may end a supervised feed.
			if (notifyOwner) notifyOwner("detached");
			else finish();
		};
		res.once("close", detach).once("error", detach);
		if (!res.headersSent) {
			res.writeHead(200, { ...headers, "Content-Type": "application/x-ndjson; charset=utf-8" });
			res.flushHeaders();
		}
		// Blank lines only keep the pre-session connection open. The first
		// byte of a reload also confirms that its owner approved this stream.
		if (!latest) warming = setInterval(() => {
			dirty = true;
			flush();
		}, 5000);
		flush();
		notifyOwner?.("connected");
	}

	function retirePending() {
		if (!pending) return;
		clearTimeout(pending.timer);
		pending.res.end();
		pending = undefined;
		if (!stopping) notifyOwner?.("withdrawn");
	}

	function approve(tag: string) {
		if (stopping || !pending || pending.tag !== tag || pending.res.destroyed) return;
		const { res, timer } = pending;
		clearTimeout(timer);
		pending = undefined;
		attach(res);
	}

	const server = createServer({ maxHeaderSize: 4096, headersTimeout: 5000, requestTimeout: 5000 }, (req, res) => {
		const reject = (status: number) => res.writeHead(status, headers).end();
		if (stopping) return reject(410);
		const path = req.url ?? "";
		if (req.method !== "GET" && !(req.method === "POST" && path === "/owner")) return reject(405);
		if (!sameOrigin(req, host) || req.headers["transfer-encoding"] || Number(req.headers["content-length"] ?? 0) !== 0) {
			return reject(403);
		}
		if (req.method === "POST") {
			// Only the replacement host can renew supervision. This channel
			// cannot subscribe or return any projection or browser credential.
			const proof = req.headers.authorization;
			if (!supervisor || req.headers.origin !== undefined || !proof || !/^Owner [a-f0-9]{32}$/.test(proof)
				|| !timingSafeEqual(supervisor, Buffer.from(proof))) return reject(403);
			const command = req.headers["x-swarm-control"];
			if (command === "close") {
				res.writeHead(200, headers).end("closed");
				return finish();
			}
			if (typeof command !== "string" || !/^(status|reload [a-f0-9]{32})$/.test(command)) return reject(400);
			if (command !== "status") approve(command.slice(7));
			renew();
			res.writeHead(200, headers).end(pending ? `reload ${pending.tag}` : subscriber ? "connected" : "detached");
			return;
		}
		if (path !== "/events") {
			if (!Object.hasOwn(routes, path)) return reject(404);
			const { name, mime } = routes[path]!;
			return res.writeHead(200, { ...headers, "Content-Type": `${mime}; charset=utf-8` }).end(assets.get(name));
		}
		const token = req.headers.authorization;
		if (req.headers["x-swarm-reload"] !== undefined) {
			if (!notifyOwner || token !== undefined || req.headers["x-swarm-reload"] !== "1") return reject(403);
			// Public per-response selector, not a bearer. The window must see it
			// in the original driven pane before the host approves via stdin.
			// Until then there are no bytes of projection, even on terminal EOF.
			retirePending();
			const tag = randomBytes(16).toString("hex");
			pending = { tag, res, timer: setTimeout(retirePending, 12_000) };
			const discard = () => {
				if (pending?.res === res) retirePending();
			};
			res.once("close", discard).once("error", discard);
			res.writeHead(200, { ...headers, "Content-Type": "application/x-ndjson; charset=utf-8", "X-Swarm-Reload": tag });
			res.flushHeaders();
			notifyOwner(`reload ${tag}`);
			return;
		}
		if (subscriber || !token || !/^Bearer [a-f0-9]{64}$/.test(token) || !timingSafeEqual(Buffer.from(token), expected)) {
			return reject(403);
		}
		attach(res);
	});
	server.maxConnections = 16;
	server.listen(0, "127.0.0.1");
	await once(server, "listening");
	const { port } = server.address() as { port: number };
	const host = `127.0.0.1:${port}`;
	const iterator = snapshots[Symbol.asyncIterator]();
	const closed = once(server, "close").then(() => {});

	function finish(terminal?: string) {
		if (stopping) return;
		stopping = true;
		clearTimeout(lease);
		clearInterval(warming);
		retirePending();
		// Revoke before draining. A slow subscriber or partial HTTP request
		// may not retain a launch after it has ended.
		server.close();
		const force = setTimeout(() => server.closeAllConnections(), 350);
		closed.then(() => clearTimeout(force));
		subscriber?.end(terminal);
		void iterator.return?.().catch(() => {}); // A hung source must not delay revocation.
	}

	function stop() {
		finish();
		return closed;
	}

	async function pump() {
		let seq = -1;
		while (!stopping) {
			const next = await iterator.next();
			if (stopping || next.done) return;
			const packet = encode(next.value);
			if (!packet || packet.frame.seq <= seq) continue;
			if (seq < 0) clearInterval(warming);
			seq = packet.frame.seq;
			if (packet.frame.terminal) return finish(packet.json + "\n");
			latest = packet.json + "\n";
			dirty = true;
			flush();
		}
	}
	void pump().then(stop, stop);
	return { port, stop, closed, approve, handoff };
}

// The extension replaces one private file atomically. Never follow a link,
// open a FIFO for a blocking read, or size a buffer from an unbounded stat.
const flags = constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK;
function readFile(path: string, limit: number, previous?: string) {
	const fd = openSync(path, flags);
	try {
		const info = fstatSync(fd);
		const { size, ino, mtimeMs, nlink } = info;
		if (!nlink) return; // Superseded between open and fstat.
		if (!info.isFile() || nlink !== 1 || !size || size > limit) throw new Error("Invalid viewer input");
		const version = `${ino}:${size}:${mtimeMs}`;
		if (version === previous) return;
		const bytes = Buffer.allocUnsafe(size);
		if (readSync(fd, bytes) !== size) throw new Error("Incomplete viewer input");
		return { bytes, version };
	} finally {
		closeSync(fd);
	}
}

type ProjectionFile = { bytes: Buffer; version: string };
function readProjection(path: string, version?: string): ProjectionFile | undefined {
	try {
		// Check the exact path without asking Node for a directory grant.
		if (realpathSync.native(path) !== path) throw new Error("Invalid viewer path");
		return readFile(path, GOAL_SNAPSHOT_MAX_BYTES, version);
	} catch (error) {
		if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error;
	}
}

async function* projection(path: string, signal: AbortSignal, file: ProjectionFile | undefined) {
	let version: string | undefined;
	let seq = -1;
	// Cold start gets the launch window. A listening process, WebKit
	// keepalive or malformed file never counts as a projection heartbeat.
	let deadline = performance.now() + 300_000;
	let delayed = false;
	while (!signal.aborted) {
		const now = performance.now();
		if (now >= deadline) {
			process.stdout.write("stale\n");
			return;
		}
		if (file) {
			version = file.version;
			const frame = parseGoalSnapshot(file.bytes);
			if (!frame && seq < 0) throw new Error("Invalid initial projection");
			if (frame && frame.seq > seq) {
				if (frame.terminal) {
					process.stdout.write("terminal\n");
					yield frame;
					return;
				}
				if (Math.abs(Date.now() - frame.updatedAt) <= 20_000) {
					// A delayed CLI may catch up on this authenticated stream. No
					// process heartbeat or replay may extend the observation lease.
					seq = frame.seq;
					deadline = now + 120_000;
					delayed = false;
					yield frame;
				} else if (seq < 0) {
					process.stdout.write("stale\n");
					return;
				}
			}
		}
		if (seq >= 0 && !delayed && now >= deadline - 100_000) {
			delayed = true;
			process.stdout.write("delayed\n");
		}
		try {
			await delay(150, undefined, { signal });
		} catch (error) {
			if (signal.aborted) return;
			throw error;
		}
		file = readProjection(path, version);
	}
}

async function run() {
	const [id, path] = process.argv.slice(2);
	// Fit Linux's 15-byte comm so unrelated live viewers don't share a name.
	process.title = `v${randomBytes(7).toString("hex")}`;
	if (!id || !/^[0-9a-fA-F]{8,64}$/.test(id) || !path || !isAbsolute(path)
		|| basename(dirname(path)) !== "swarm" || join(dirname(path), `${id}.goal-v1.json`) !== path) {
		throw new Error("Invalid viewer launch");
	}
	const dir = dirname(fileURLToPath(import.meta.url));
	const policy = process.permission;
	if (!policy?.has("net") || policy.has("child") || policy.has("fs.write")
		|| policy.has("fs.read", dir) || policy.has("fs.read", dirname(path))) {
		throw new Error("Restricted viewer runtime required");
	}
	const assets = new Map<string, Uint8Array>();
	for (const { name } of Object.values(routes)) assets.set(name, readFile(join(dir, name), 16 * 1024 * 1024)!.bytes);

	const lifetime = new AbortController();
	const revoke = () => lifetime.abort();
	let transferred = false;
	const pipeClosed = () => { if (!transferred) revoke(); };
	process.stdin.once("end", pipeClosed).once("error", pipeClosed).resume();
	process.stdout.once("error", pipeClosed);
	try {
		// Existing terminal/stale/unsafe files must still fail before bind.
		// A new CLI has no file until session_start. Bind now; only the
		// authenticated subscriber and live host can keep this wait alive.
		const initial = readProjection(path);
		const frames = projection(path, lifetime.signal, initial);
		const first = initial ? await frames.next() : undefined;
		if (first?.done || first?.value?.terminal || lifetime.signal.aborted) return;
		async function* snapshots() {
			if (first?.value) yield first.value;
			yield* frames;
		}
		const capability = randomBytes(32).toString("hex");
		const viewer = await listen(
			{ assets, snapshots: snapshots(), capability },
			// The raw file passed the codec before any sequence or heartbeat update.
			frame => ({ frame, json: JSON.stringify(frame) }),
			event => process.stdout.write(event + "\n"),
		);
		if (lifetime.signal.aborted) return await viewer.stop();
		lifetime.signal.addEventListener("abort", viewer.stop, { once: true });
		const control = createInterface({ input: process.stdin });
		control.on("line", line => {
			if (transferred) return;
			if (/^reload [0-9a-f]{32}$/.test(line)) viewer.approve(line.slice(7));
			if (line.startsWith("handoff ") && viewer.handoff(line.slice(8))) {
				transferred = true;
				clearInterval(heartbeat);
				process.stdout.write("handoff\n");
			}
		});
		process.stdout.write(`http://127.0.0.1:${viewer.port}/#${capability}\n`);
		const heartbeat = setInterval(() => process.stdout.write("alive\n"), 2000);
		await viewer.closed;
		clearInterval(heartbeat);
		control.close();
	} finally {
		revoke();
		process.stdin.destroy();
	}
}

if (isAbsolute(process.argv[1] ?? "") && realpathSync(process.argv[1]!) === fileURLToPath(import.meta.url)) {
	// Never log arguments, filesystem errors or the private binding.
	void run().catch(() => { process.exitCode = 1; });
}
