import { createHash, randomUUID } from "crypto";
import * as fs from "fs";
import * as net from "net";
import * as os from "os";
import { glabInvocationAllowed } from "./glab_bridge";
import * as path from "path";
import type { SpawnRef, SpawnSignal } from "./goal_projection";
import type { WorkerImageRef } from "./image_access";

export type SessionIdentity = {
	agent?: { kind?: string; id?: string; parentId?: string; depth?: number };
	sessionManager?: {
		getSessionId?: () => string;
		getSessionFile?: () => string | undefined;
		getHeader?: () => { id?: string; parentSession?: string; forkTrigger?: string } | null;
	};
};
export type WorkerPolicy = {
	place: { kind: "worker"; worktree: string };
	readOnly: boolean;
	model: string | null;
	readableAgents?: readonly string[];
	/** Exact image references assigned to this attempt; never a directory scope. */
	images?: readonly WorkerImageRef[];
};
type Session = { file: string; sid: string; id: string; depth: number; parentFile?: string; parentId?: string };
type Slot = {
	ref: SpawnRef; at: number; ticket: number; started?: boolean; done?: boolean; revoked?: boolean;
	retiredFiles?: Set<string>;
};
type Claim = {
	session: Session;
	slots: Map<string, Slot>;
	admitted: number;
	calls?: Map<string, boolean | Set<number>>;
	disconnected?: boolean;
};
type Link = { attempt: string; parent: string; active: boolean; at: number };
type Body = Record<string, unknown>;
type Events = { on: (name: string, handler: (raw: unknown) => unknown) => unknown };
type Emit = (s: SpawnSignal) => void;
const MAX_LINE = 32_768;

function key(value: unknown): value is string {
	return typeof value === "string" && value.length > 0 && value.length <= 4096 && !value.includes("\0");
}

/** v19.8.15 structured-subagent: leaseArtifacts, executor: subtaskSessionFile. No session files are opened. */
export function childFileMatches(parent: string, id: string, file: unknown): file is string {
	return key(file) && key(id) && !/[/\\]/.test(id) && parent.endsWith(".jsonl") && file === `${parent.slice(0, -6)}/${id}.jsonl`;
}

export function allocatedSuffix(label: string, id: string) {
	return id.startsWith(label) && /^-(?:[2-9]|[1-9]\d+)$/.test(id.slice(label.length));
}

function allocationCandidate(parent: Session, ref: SpawnRef, id: string) {
	const label = ref.childId;
	if (label === id) return true; // Preallocated physical ID.
	if (parent.depth === 0) return allocatedSuffix(label, id); // Plan IDs are already allocator-safe.
	if (!id.startsWith(`${parent.id}.`)) return false;
	const segment = id.slice(parent.id.length + 1);
	// v19.8.15 task/name-generator:sanitizeAgentId and AgentOutputManager.allocate.
	// Empty names and call:index get a generated name. Digits may be prefixed
	// in cross-instance mode. This only permits registration, never a start.
	const name = label.trim().replace(/[^A-Za-z0-9_-]+/g, "").slice(0, 48);
	if (!name || label === `${ref.callId}:${ref.item}`) return /^[A-Za-z0-9_-]+$/.test(segment);
	if (segment === name || allocatedSuffix(name, segment)) return true;
	if (!/^\d+$/.test(name)) return false;
	const numeric = `Agent${name}`;
	return segment === numeric || allocatedSuffix(numeric, segment);
}

function identity(ctx: SessionIdentity, file: string | undefined): Session | undefined {
	const { agent, sessionManager } = ctx;
	const sid = sessionManager?.getSessionId?.();
	const depth = agent?.depth;
	if (!key(file) || !file.endsWith(".jsonl") || !path.isAbsolute(file) || path.normalize(file) !== file
		|| !key(sid) || !key(agent?.id) || typeof depth !== "number" || !Number.isSafeInteger(depth)) return;
	const header = sessionManager?.getHeader?.();
	if (header?.id !== undefined && header.id !== sid) return;
	if (agent.kind === "main" && depth === 0) return { file, sid, id: agent.id, depth };
	const parentFile = header?.parentSession;
	if (agent.kind !== "sub" || depth < 1 || !key(agent.parentId) || !key(parentFile)
		|| (header?.forkTrigger && header.forkTrigger !== "task") || !childFileMatches(parentFile, agent.id, file)) return;
	return { file, sid, id: agent.id, depth, parentFile, parentId: agent.parentId };
}

function tempUnavailable(error: unknown) {
	switch ((error as NodeJS.ErrnoException | undefined)?.code) {
		case "EDQUOT": case "ENOSPC": case "EROFS": case "EACCES": case "EPERM":
		case "ENOENT": case "ENOTDIR": case "ENAMETOOLONG": case "ELOOP": return true;
		default: return false;
	}
}

function exists(file: string) {
	try {
		fs.lstatSync(file);
		return true;
	} catch (error) {
		const code = (error as NodeJS.ErrnoException).code;
		if (code === "ENOENT" || code === "ENOTDIR") return false;
		throw error;
	}
}

function privateOwner(stat: fs.Stats, uid: number) {
	return stat.uid === uid && !(stat.mode & 0o077);
}

/** A shared temp ancestor must prevent other users from replacing its entries. */
function safeBase(base: string, uid: number, runtime: boolean) {
	const dir = fs.lstatSync(base);
	if (runtime && !privateOwner(dir, uid)) return;
	for (let current = base, stat = dir; ; ) {
		if (!stat.isDirectory() || (stat.uid !== uid && stat.uid !== 0)
			|| ((stat.mode & 0o022) && !(stat.mode & 0o1000))) return;
		const parent = path.dirname(current);
		if (parent === current) return dir;
		current = parent;
		stat = fs.lstatSync(current);
	}
}

/** The digest is a rendezvous address, NOT authority. A fresh owner-only capability authenticates each launch. */
function addresses(session: Session, uid: number): string[] {
	let root = session.file;
	for (let i = 0; i < session.depth; i++) {
		const parent = path.dirname(root);
		if (parent === "/" || parent === root) return [];
		root = `${parent}.jsonl`;
	}
	const name = `omp-swarm-${createHash("sha256").update(root).digest("hex").slice(0, 40)}`;
	const dirs: string[] = [];
	const seen = new Set<string>();
	for (const [base, runtime] of [[os.tmpdir(), false], [process.env.XDG_RUNTIME_DIR, true], ["/var/tmp", false]] as const) {
		if (!base || !path.isAbsolute(base)) continue;
		try {
			const canonical = fs.realpathSync(base);
			const dir = path.join(canonical, name);
			if (Buffer.byteLength(dir) >= 96) continue;
			const stat = safeBase(canonical, uid, runtime);
			if (!stat) continue;
			fs.accessSync(canonical, fs.constants.X_OK);
			const id = `${stat.dev}:${stat.ino}`;
			if (seen.has(id)) continue;
			seen.add(id);
			dirs.push(dir);
		} catch (error) {
			if (!tempUnavailable(error)) throw error;
		}
	}
	return dirs;
}

function readSecret(token: string, uid: number) {
	const { O_RDONLY, O_NOFOLLOW, O_NONBLOCK } = fs.constants;
	const fd = fs.openSync(token, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
	try {
		const stat = fs.fstatSync(fd);
		if (!stat.isFile() || !privateOwner(stat, uid) || stat.nlink !== 1 || stat.size !== 36) return;
		const bytes = Buffer.allocUnsafe(stat.size);
		if (fs.readSync(fd, bytes, 0, bytes.length, 0) !== bytes.length) return;
		const secret = bytes.toString("utf8");
		if (/^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/.test(secret)) return secret;
	} finally { fs.closeSync(fd); }
}

function readFrames(socket: net.Socket, handle: (frame: Body) => void) {
	let buffer = "";
	socket.setEncoding("utf8");
	socket.on("data", chunk => {
		buffer += chunk;
		let end: number;
		while ((end = buffer.indexOf("\n")) !== -1 && end <= MAX_LINE) {
			let frame: unknown;
			try { frame = JSON.parse(buffer.slice(0, end)); } catch { return socket.destroy(); }
			buffer = buffer.slice(end + 1);
			if (!frame || typeof frame !== "object" || Array.isArray(frame)) return socket.destroy();
			handle(frame as Body);
		}
		if (buffer.length > MAX_LINE) socket.destroy();
	});
}

/** Main owns the only server. Worker messages can never invoke the plan lifecycle, finalizer or Board callback. */
export class GoalRelay {
	readonly root: Session | undefined;
	private readonly claims = new Map<string, Claim>();
	private readonly links = new Map<string, Link>();
	private readonly connections = new Set<net.Socket>();
	private readonly awaitingClaim = new Map<string, { slot: Slot; accept: () => void }>();
	private ticket = 0;
	private server?: net.Server;
	private startup?: Promise<void>;
	private closed = false;
	private startupFailed = false;
	private readonly fileBacked: boolean;

	constructor(ctx: SessionIdentity, private readonly policy: (attempt: string) => WorkerPolicy | undefined, private readonly emit: Emit) {
		const file = ctx.sessionManager?.getSessionFile?.();
		this.fileBacked = file !== undefined;
		this.root = ctx.agent?.kind === "main" ? identity(ctx, file) : undefined;
	}

	get unavailable(): boolean { return this.fileBacked && (this.startupFailed || this.closed); }

	listen(): Promise<void> | undefined {
		if (this.closed) return;
		const root = this.root;
		if (!root) {
			this.startupFailed = this.fileBacked;
			this.emit({ kind: "partial" });
			return;
		}
		return this.startup ??= this.startListening(root);
	}

	private async startListening(root: Session) {
		try {
			const uid = process.getuid?.();
			if (uid !== undefined) {
				const dirs = addresses(root, uid);
				if (!dirs.some(exists)) {
					this.claims.set(root.file, { session: root, slots: new Map(), admitted: 0 });
					for (const dir of dirs) {
						if (this.closed) return;
						try {
							await this.listenAt(dir, root, uid);
							return;
						} catch (error) {
							if (!tempUnavailable(error)) break;
						}
					}
				}
			}
		} catch { /* An unverified address is not permission to publish a different route. */ }
		if (this.closed) return;
		this.startupFailed = true;
		this.claims.clear();
		this.emit({ kind: "partial" });
	}

	private async listenAt(dir: string, root: Session, uid: number) {
		const token = path.join(dir, "key");
		const sock = path.join(dir, "bus");
		fs.mkdirSync(dir, { mode: 0o700 });
		const owned = fs.lstatSync(dir);
		let keyCreated = false;
		const cleanup = () => {
			try {
				const current = fs.lstatSync(dir);
				if (current.dev !== owned.dev || current.ino !== owned.ino) return;
			} catch { return; }
			if (keyCreated) try { fs.unlinkSync(token); } catch { /* already gone */ }
			try { fs.rmdirSync(dir); } catch { /* do not remove unknown contents */ }
		};
		try {
			// Recompute after reserving: a previously missing temp root might now have a route.
			const dirs = addresses(root, uid);
			if (!owned.isDirectory() || !privateOwner(owned, uid) || !dirs.includes(dir)
				|| dirs.some(other => other !== dir && exists(other))) {
				throw new Error("Relay channel is not exclusive");
			}
			const secret = randomUUID();
			const fd = fs.openSync(token, "wx", 0o600);
			keyCreated = true;
			try { fs.writeFileSync(fd, secret); } finally { fs.closeSync(fd); }
			const { promise, resolve, reject } = Promise.withResolvers<void>();
			const server = this.server = net.createServer(socket => this.accept(socket, secret));
			let listening = false;
			server.once("close", () => {
				cleanup();
				if (this.closed) resolve();
				else if (!listening) reject(new Error("Relay listener closed before startup"));
			});
			server.on("error", error => {
				if (!listening) return reject(error);
				this.emit({ kind: "partial" });
				this.close();
			});
			server.listen(sock, () => {
				listening = true;
				server.unref();
				resolve();
			});
			await promise;
		} catch (error) {
			this.server = undefined;
			cleanup();
			throw error;
		}
	}

	private accept(socket: net.Socket, secret: string) {
		if (this.closed) return socket.destroy();
		this.connections.add(socket);
		let claim: Claim | undefined;
		socket.on("error", () => socket.destroy());
		socket.once("close", () => {
			this.connections.delete(socket);
			if (claim) claim.disconnected = true;
		});
		readFrames(socket, msg => {
			if (this.closed) return socket.destroy();
			if (claim) {
				if (claim.disconnected) return socket.destroy();
				if (msg.kind === "disconnect") {
					claim.disconnected = true;
					return socket.end("{}\n");
				}
				const response = this.receive(claim, msg);
				socket.write(response ? JSON.stringify(response) + "\n" : "{}\n");
				return;
			}
			if (msg.kind !== "hello" || msg.secret !== secret) return socket.destroy();
			const { file, sid, id, parentFile, parentId, depth } = msg;
			const parent = key(parentFile) && this.claims.get(parentFile);
			if (!parent || parent.disconnected || !key(sid) || !key(id) || parentId !== parent.session.id || depth !== parent.session.depth + 1
				|| !childFileMatches(parent.session.file, id, file) || this.claims.has(file)) return socket.destroy();
			const link = this.links.get(file);
			// If registration beats start it must already have an admitted reservation.
			// A pre-claim must never inherit a *future* attempt that uses the same id.
			if (link ? !link.active || link.parent !== parent.session.file : !this.pendingChild(parent, id, file)) return socket.destroy();
			claim = { session: { file, sid, id, depth, parentId, parentFile: parent.session.file }, slots: new Map(), admitted: this.ticket };
			this.claims.set(file, claim);
			this.awaitingClaim.get(file)?.accept();
			this.awaitingClaim.delete(file);
			// Registration alone never grants policy.
			socket.write('{"ok":true}\n');
		});
	}

	// Eligibility for a pending connection only. Never choose a slot by label;
	// the immediate parent's call + item select it, including repeated labels.
	private pendingChild(parent: Claim, id: string, file: string) {
		for (const slot of parent.slots.values()) {
			if (slot.started || slot.done || slot.revoked || slot.retiredFiles?.has(file) || Date.now() - slot.at >= 45_000) continue;
			if (allocationCandidate(parent.session, slot.ref, id)) return true;
		}
		return false;
	}

	prepare(ref: SpawnRef) {
		this.claims.get(ref.parentSession)?.slots.set(JSON.stringify([ref.callId, ref.item]), { ref, at: Date.now(), ticket: ++this.ticket });
	}

	private clearClaims(slot: Slot) {
		for (const [file, waiting] of this.awaitingClaim) {
			if (waiting.slot === slot) this.awaitingClaim.delete(file);
		}
	}

	stop(ref: SpawnRef, file?: string) {
		const slot = this.claims.get(ref.parentSession)?.slots.get(JSON.stringify([ref.callId, ref.item]));
		if (slot) {
			slot.done = true;
			this.clearClaims(slot);
		}
		const link = file && this.links.get(file);
		if (link && link.attempt === ref.attemptId) link.active = false;
	}

	revokeQueued() {
		for (const { session, slots, calls } of this.claims.values()) {
			if (!session.depth) continue;
			if (calls) for (const call of calls.keys()) calls.set(call, false);
			for (const slot of slots.values()) if (!slot.started && !slot.done && !slot.revoked) {
				slot.revoked = true;
				this.clearClaims(slot);
				this.emit({ kind: "stop-unconfirmed", ref: slot.ref });
			}
		}
	}

	/** A child session_start normally follows the immediate parent's started frame. */
	awaitChild(file: string, ref: SpawnRef, accept: () => void) {
		const slot = this.claims.get(ref.parentSession)?.slots.get(JSON.stringify([ref.callId, ref.item]));
		if (!slot || slot.retiredFiles?.has(file) || this.closed) return;
		const existing = this.awaitingClaim.get(file);
		if (this.claims.has(file) || this.links.has(file) || (existing && existing.slot !== slot) || this.awaitingClaim.size >= 256) {
			return this.emit({ kind: "partial" });
		}
		this.awaitingClaim.set(file, { slot, accept });
	}

	forgetChild(file: string, ref: SpawnRef) {
		const slot = this.claims.get(ref.parentSession)?.slots.get(JSON.stringify([ref.callId, ref.item]));
		if (!slot || slot.started) return;
		(slot.retiredFiles ??= new Set()).add(file);
		if (this.awaitingClaim.get(file)?.slot === slot) this.awaitingClaim.delete(file);
	}

	/** Aliases require an independently rebound child context, not a numeric suffix alone. */
	claimed(file: string, ref: SpawnRef) {
		const worker = this.claims.get(file);
		const slot = this.claims.get(ref.parentSession)?.slots.get(JSON.stringify([ref.callId, ref.item]));
		return !!worker && !worker.disconnected && !!slot && slot.ticket <= worker.admitted
			&& !slot.done && !slot.revoked && !slot.retiredFiles?.has(file) && !this.links.has(file)
			&& slot.ref.attemptId === ref.attemptId && worker.session.parentFile === ref.parentSession;
	}

	/** An exact ID can precede worker registration, but never take another slot's binding. */
	confirm(file: string, ref: SpawnRef): boolean {
		const slot = this.claims.get(ref.parentSession)?.slots.get(JSON.stringify([ref.callId, ref.item]));
		const waiting = this.awaitingClaim.get(file);
		if (this.links.has(file) || (waiting && waiting.slot !== slot) || (this.claims.has(file) && !this.claimed(file, ref))
			|| (slot && (slot.done || slot.revoked || slot.started || slot.retiredFiles?.has(file) || slot.ref.attemptId !== ref.attemptId))) {
			this.emit({ kind: "partial" });
			return false;
		}
		if (slot) {
			slot.started = true;
			this.clearClaims(slot);
		}
		this.links.set(file, { attempt: ref.attemptId, parent: ref.parentSession, active: true, at: Date.now() });
		return true;
	}

	checkCoverage(terminal: boolean) {
		for (const { slot } of this.awaitingClaim.values()) {
			if (terminal || Date.now() - slot.at >= 1_500) return false;
		}
		for (const [file, link] of this.links) {
			const claim = this.claims.get(file);
			if (claim?.disconnected && link.active) return false;
			if (!claim && (terminal || Date.now() - link.at >= 1_500)) return false;
		}
		return true;
	}

	/** Queued starts require the same live, fully linked ancestry as tool access. */
	private livePolicy(link: Link) {
		for (let current = link; ; ) {
			const parent = this.claims.get(current.parent);
			if (!current.active || current.attempt !== link.attempt || !parent || parent.disconnected) return;
			if (parent.session === this.root) return this.policy(link.attempt);
			const next = this.links.get(current.parent);
			if (!next) return;
			current = next;
		}
	}

	private receive(claim: Claim, msg: Body): Record<string, unknown> | undefined {
		const { session, slots } = claim;
		const link = this.links.get(session.file);
		if (!link) return;
		const { id, call, item } = msg;
		if (msg.kind === "glab") {
			const policy = this.livePolicy(link);
			if (!policy) return;
			if (!Array.isArray(msg.argv) || msg.argv.length < 1 || msg.argv.length > 128
				|| !msg.argv.every(arg => typeof arg === "string")) {
				return { glab: { allow: false, reason: "swarm: invalid glab request." } };
			}
			return { glab: glabInvocationAllowed(msg.argv as string[]) };
		}
		if (msg.kind === "settled" && key(call) && Array.isArray(msg.pending)) {
			const pending = new Set<number>(msg.pending.filter(Number.isSafeInteger));
			const calls = claim.calls ??= new Map();
			if (calls.get(call) !== false) calls.set(call, pending);
			for (const slot of slots.values()) {
				if (slot.ref.callId !== call || slot.started || slot.done || pending.has(slot.ref.item)) continue;
				this.stop(slot.ref);
				this.emit({ kind: "stopped", ref: slot.ref });
			}
			return;
		}
		if (msg.kind !== "check" && (!key(call) || typeof item !== "number" || !Number.isSafeInteger(item) || item < 0)) return;
		if (msg.kind === "event") {
			const slot = slots.get(JSON.stringify([call, item]));
			if (!slot || slot.done) return;
			const { status, file } = msg;
			if (!key(id)) {
				if (status === "started" && !slot.started) this.emit({ kind: "partial" });
				return;
			}
			if (status === "started") {
				if (slot.started || slot.revoked || claim.disconnected || Date.now() - slot.at >= 45_000 || !this.livePolicy(link)) return;
				if (!childFileMatches(session.file, id, file) || !allocationCandidate(session, slot.ref, id)) {
					this.emit({ kind: "partial" });
					return;
				}
				const label = slot.ref.childId;
				if (label !== id && !this.claimed(file, slot.ref)) {
					this.awaitChild(file, slot.ref, () => this.receive(claim, msg));
					return;
				}
				if (!this.confirm(file, slot.ref)) return;
				slot.ref = { ...slot.ref, childId: id };
				this.emit({ kind: "started", ref: slot.ref, childSession: file, allocatedFrom: label });
			} else if (status === "completed" || status === "failed" || status === "aborted" || status === "cancelled" || status === "canceled") {
				if (file !== undefined && !childFileMatches(session.file, id, file)) return;
				if (typeof file === "string") this.forgetChild(file, slot.ref);
				if (id !== slot.ref.childId) return;
				this.stop(slot.ref, slot.started ? `${session.file.slice(0, -6)}/${id}.jsonl` : undefined);
				this.emit({ kind: status === "failed" ? "failed" : status === "completed" && slot.started ? "succeeded" : "stopped", ref: slot.ref });
			}
			return;
		}
		const policy = this.livePolicy(link);
		if (!policy) return;
		if (msg.kind === "check") {
			if (key(call) && !claim.calls?.has(call)) (claim.calls ??= new Map()).set(call, true);
			return { policy };
		}
		if (msg.kind !== "reserve" || !key(id) || !key(call) || typeof item !== "number" || slots.has(JSON.stringify([call, item]))) return;
		const queued = claim.calls?.get(call);
		if (queued === false || (queued instanceof Set && !queued.has(item))) return;
		const ref = { attemptId: link.attempt, childId: id, callId: call, item, parentSession: session.file };
		this.prepare(ref);
		this.emit({ kind: "queued", ref });
		return { policy };
	}

	close() {
		if (this.closed) return;
		this.closed = true;
		for (const socket of this.connections) socket.destroy();
		this.server?.close();
		this.awaitingClaim.clear();
		this.claims.clear();
		this.links.clear();
	}
}

/** Single connection bound once to this SDK session. No reconnect, no ambient listener in a child. */
export class GoalWorker {
	private session?: Session;
	private socket?: net.Socket;
	private unsubscribe?: () => void;
	private readonly pending: ((result?: Body) => void)[] = [];
	/** No Swarm relay was found for this child session, so it is an ordinary subagent. */
	private inert = false;

	/** True when this session is not a Swarm worker and the extension must stay dormant. */
	isInert(): boolean {
		return this.inert;
	}

	async connect(ctx: SessionIdentity, events: Events) {
		const session = this.session = identity(ctx, ctx.sessionManager?.getSessionFile?.());
		const uid = process.getuid?.();
		if (!session || uid === undefined) return;
		try {
			let dir: string | undefined;
			for (const candidate of addresses(session, uid)) {
				if (!exists(candidate)) continue;
				if (dir) return; // No probing or retrying when multiple addresses claim this session.
				dir = candidate;
			}
			if (!dir) {
				this.inert = true;
				return;
			}
			const stat = fs.lstatSync(dir);
			if (!stat.isDirectory() || !privateOwner(stat, uid)) return;
			const addr = path.join(dir, "bus");
			const bus = fs.lstatSync(addr);
			if (!bus.isSocket() || bus.uid !== uid) return;
			const secret = readSecret(path.join(dir, "key"), uid);
			if (!secret) return;
			const socket = this.socket = net.createConnection(addr);
			socket.on("error", () => this.close());
			socket.once("close", () => this.close());
			readFrames(socket, reply => this.pending.shift()?.(reply));
			const hello = await this.send({ kind: "hello", secret, ...session });
			if (!hello?.ok || !this.socket) return this.close();
			const dispose = events.on("task:subagent:lifecycle", raw => {
				if (!raw || typeof raw !== "object") return;
				const { status, id, index, parentToolCallId, sessionFile } = raw as Body;
				return this.send({ kind: "event", status, id, item: index, call: parentToolCallId, file: sessionFile });
			});
			if (typeof dispose === "function") this.unsubscribe = dispose as () => void;
		} catch { this.close(); }
	}

	private send(message: Body): Promise<Body | undefined> | undefined {
		const socket = this.socket;
		if (!socket || socket.destroyed) return;
		const data = JSON.stringify(message) + "\n";
		if (data.length > MAX_LINE || this.pending.length >= 1024) { this.close(); return; }
		const { promise, resolve } = Promise.withResolvers<Body | undefined>();
		const timer = setTimeout(() => this.close(), 2_000);
		this.pending.push(result => { clearTimeout(timer); resolve(result); });
		socket.write(data);
		return promise;
	}

	private bound(ctx: SessionIdentity) {
		const current = identity(ctx, ctx.sessionManager?.getSessionFile?.());
		const prior = this.session;
		return !!current && !!prior && current.sid === prior.sid && current.id === prior.id && current.file === prior.file
			&& current.parentId === prior.parentId && current.depth === prior.depth;
	}

	async settled(ctx: SessionIdentity, call: string, progress?: unknown[]) {
		if (!this.bound(ctx)) return;
		const pending: number[] = [];
		if (progress) for (const row of progress) {
			if (!row || typeof row !== "object") continue;
			const { index, status } = row as Body;
			if (typeof index === "number" && (status === "pending" || status === "queued" || status === "running")) pending.push(index);
		}
		await this.send({ kind: "settled", call, pending });
	}

	async guard(ctx: SessionIdentity, spawn?: { spawnKey?: string; parentToolCallId?: string; itemIndex?: number }, taskCall?: string) {
		if (!this.bound(ctx)) return;
		const result = await this.send(spawn
			? { kind: "reserve", id: spawn.spawnKey, call: spawn.parentToolCallId, item: spawn.itemIndex }
			: { kind: "check", call: taskCall });
		return result?.policy as WorkerPolicy | undefined;
	}

	async glab(ctx: SessionIdentity, argv: string[]) {
		if (!this.bound(ctx)) return;
		const result = await this.send({ kind: "glab", argv });
		return result?.glab as { allow: boolean; reason?: string } | undefined;
	}

	/** Drain earlier observations and acknowledge loss of coverage before the
	 * worker's session_shutdown returns. Transport loss also marks the claim. */
	async disconnect() {
		this.session = undefined;
		if (this.socket) await this.send({ kind: "disconnect" });
		this.close();
	}

	close() {
		this.unsubscribe?.();
		this.unsubscribe = undefined;
		this.socket?.destroy();
		this.socket = undefined;
		for (const pending of this.pending.splice(0)) pending();
	}
}
