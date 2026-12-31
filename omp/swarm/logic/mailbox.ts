/**
 * Monotonic mailbox for launch-scoped board writes.
 *
 * The extension publishes only `{ v: 1, iids: number[], terminal?: true }`
 * (sorted unique eligible IDs, ≤24, ≤4 KiB) at the generated swarm-state
 * directory keyed by launch id. Writes are atomic tmp+rename. The host
 * revalidates trust/pin/project/subset before any board write; the state
 * file is never authority. Mailbox contents never mean "launch started is
 * implement started" — only accepted `task:subagent:lifecycle` `started`
 * events on exact current registered `implement` nodes count.
 */
import * as fs from "fs";
import * as path from "path";

export const MAILBOX_VERSION = 1;
export const MAILBOX_MAX_IIDS = 24;
export const MAILBOX_MAX_BYTES = 4096;
/** Handshake TTL (AGENT_LAUNCH_TTL_MS) — launch admission only. */
export const MAILBOX_TTL_MS = 300_000;
/** Active runs never expire on the handshake TTL; terminal snapshots get
 *  a generous post-terminal bound for stale cleanup only. */
export const MAILBOX_TERMINAL_TTL_MS = 24 * 60 * 60 * 1000;

export type MailboxRecord = {
	v: 1;
	iids: number[];
	terminal?: true;
};

/** Pure view of accepted implement starts used to build a mailbox record. */
export type MailboxState = {
	/** Eligible subset admitted by preflight; only these may ever appear. */
	eligible: number[];
	/** Accepted implement-started iids (any order; normalized on build). */
	accepted: ReadonlySet<number>;
	terminal?: boolean;
};

function isHexId(id: unknown): id is string {
	return (
		typeof id === "string" &&
		id.length >= 8 &&
		id.length <= 64 &&
		/^[0-9a-fA-F]+$/.test(id)
	);
}

function sortedUniqueValid(raw: unknown[]): number[] | null {
	const out: number[] = [];
	const seen = new Set<number>();
	for (const x of raw) {
		if (typeof x !== "number" || !Number.isInteger(x) || x <= 0) return null;
		if (!seen.has(x)) {
			seen.add(x);
			out.push(x);
		}
	}
	out.sort((a, b) => a - b);
	return out;
}

/**
 * Validate a mailbox request against the eligible subset. Non-subset iids
 * are dropped; an empty or fully-dropped request is rejected (null).
 * Returns a normalized record or null.
 */
export function validateMailboxRequest(
	rawIids: readonly unknown[],
	eligible: readonly number[],
	opts?: { terminal?: boolean },
): MailboxRecord | null {
	const uniq = sortedUniqueValid(rawIids as unknown[]);
	if (!uniq || uniq.length > MAILBOX_MAX_IIDS) return null;
	const allowed = new Set(eligible);
	const kept = uniq.filter((n) => allowed.has(n));
	// A request containing only out-of-subset ids is rejected outright;
	// an empty request is the close-only terminal marker.
	if (uniq.length > 0 && kept.length === 0) return null;
	if (uniq.length === 0 && opts?.terminal !== true) return null;
	const rec: MailboxRecord = { v: 1, iids: kept };
	if (opts?.terminal === true) rec.terminal = true;
	return rec;
}

/** Parse a stored payload. Strict: only `{ v, iids, terminal? }`, ≤24, ≤4 KiB. */
export function parseMailboxPayload(raw: string): MailboxRecord | null {
	if (typeof raw !== "string" || raw.length === 0 || raw.length > MAILBOX_MAX_BYTES) {
		return null;
	}
	let parsed: unknown;
	try {
		parsed = JSON.parse(raw);
	} catch {
		return null;
	}
	if (typeof parsed !== "string" && (typeof parsed !== "object" || parsed === null || Array.isArray(parsed))) {
		return null;
	}
	const obj = parsed as Record<string, unknown>;
	const keys = Object.keys(obj);
	if (keys.length === 0 || keys.some((k) => k !== "v" && k !== "iids" && k !== "terminal")) {
		return null;
	}
	if (obj.v !== MAILBOX_VERSION || !Array.isArray(obj.iids)) return null;
	if (obj.iids.length > MAILBOX_MAX_IIDS) return null;
	const iids = sortedUniqueValid(obj.iids);
	if (!iids) return null;
	// Stored payloads must be canonical: sorted ascending, unique, and
	// (except for the close-only terminal) non-empty. Unsorted or
	// duplicate stored snapshots are not accepted.
	if (iids.length !== obj.iids.length) return null;
	for (let i = 0; i < obj.iids.length; i++) {
		if (obj.iids[i] !== iids[i]) return null;
	}
	if (obj.iids.length === 0 && obj.terminal !== true) return null;
	if ("terminal" in obj && obj.terminal !== true) return null;
	const rec: MailboxRecord = { v: 1, iids };
	if (obj.terminal === true) rec.terminal = true;
	if (new TextEncoder().encode(JSON.stringify(rec)).length > MAILBOX_MAX_BYTES) return null;
	return rec;
}

/**
 * Build the next mailbox record from accepted state. Empty non-terminal
 * is null; an empty terminal record is the close-only `{v:1, iids:[]}`
 * marker, emitted only for admitted runs finishing before any
 * implement start (eligible non-empty, nothing accepted).
 */
export function mailboxRecordFromState(state: MailboxState): MailboxRecord | null {
	const allowed = new Set(state.eligible);
	const kept = [...state.accepted].filter((n) => allowed.has(n));
	if (kept.length === 0) {
		// Close-only only when nothing was accepted at all (all accepted
		// ids outside the eligible set → no close record).
		if (state.terminal === true && state.eligible.length > 0 && state.accepted.size === 0) {
			return { v: 1, iids: [], terminal: true };
		}
		return null;
	}
	const rec: MailboxRecord = { v: 1, iids: kept.sort((a, b) => a - b) };
	if (state.terminal === true) rec.terminal = true;
	return rec;
}

/**
 * `<dir>/<launchId>.mailbox.json` — the generated swarm-state directory
 * (parent of the `<launchId>.json` state file), keyed by launch id only.
 */
export function mailboxPathForLaunch(dir: string, launchId: string): string | null {
	if (typeof dir !== "string" || !dir.startsWith("/") || !isHexId(launchId)) {
		return null;
	}
	return path.join(dir, `${launchId}.mailbox.json`);
}

export type MailboxFs = {
	writeFileSync: (p: string, data: string, opts: { mode: number }) => void;
	renameSync: (from: string, to: string) => void;
	mkdirSync: (p: string, opts: { recursive: boolean }) => void;
	removeSync?: (p: string) => void;
	existsSync?: (p: string) => boolean;
};

const realFs: MailboxFs = {
	writeFileSync: (p, data, opts) => fs.writeFileSync(p, data, opts),
	renameSync: (from, to) => fs.renameSync(from, to),
	mkdirSync: (p, opts) => fs.mkdirSync(p, opts),
	removeSync: (p) => fs.rmSync(p, { force: true }),
	existsSync: (p) => fs.existsSync(p),
};

/** In-memory snapshot + atomic writer for an optional board channel. */
export class MailboxWriter {
	private snapshots = new Map<string, { record: MailboxRecord; at: number }>();
	private reportedFailure = false;

	constructor(
		private readonly dir: string,
		private readonly fsys: MailboxFs = realFs,
		private readonly nowMs: () => number = () => Date.now(),
		private readonly onIoError?: () => void,
	) {}

	private reportIoError(): void {
		if (this.reportedFailure) return;
		this.reportedFailure = true;
		try {
			this.onIoError?.();
		} catch {
			// A diagnostic must not interrupt worker lifecycle either.
		}
	}

	/** Read the stored payload for a launch, or null if absent/invalid. */
	read(launchId: string): MailboxRecord | null {
		const target = mailboxPathForLaunch(this.dir, launchId);
		if (!target) return null;
		try {
			if (!this.fsys.existsSync?.(target)) return null;
			return parseMailboxPayload(fs.readFileSync(target, "utf8"));
		} catch {
			this.reportIoError();
			return null;
		}
	}

	/** Record the current accepted set without writing yet. */
	snapshot(launchId: string, record: MailboxRecord): void {
		this.snapshots.set(launchId, { record, at: this.nowMs() });
	}

	hasSnapshot(launchId: string): boolean {
		return this.snapshots.has(launchId);
	}

	/** Record an accepted snapshot and try to publish it atomically. */
	publish(launchId: string, record: MailboxRecord): boolean {
		return this.publishInternal(launchId, record, true);
	}

	private publishInternal(launchId: string, record: MailboxRecord, track: boolean): boolean {
		const target = mailboxPathForLaunch(this.dir, launchId);
		if (!target) return false;
		// Non-terminal empty snapshots are never published; the only
		// empty payload is the close-only terminal marker.
		if (record.iids.length === 0 && record.terminal !== true) return false;
		if (track) this.snapshot(launchId, record);
		const tmp = `${target}.tmp`;
		let writing = false;
		try {
			this.fsys.mkdirSync(this.dir, { recursive: true });
			writing = true;
			this.fsys.writeFileSync(tmp, JSON.stringify(record), { mode: 0o600 });
			this.fsys.renameSync(tmp, target);
		} catch {
			if (writing) {
				try {
					this.fsys.removeSync?.(tmp);
				} catch {
					// Never remove the target: the host may still need its last valid snapshot.
				}
			}
			this.reportIoError();
			return false;
		}
		return true;
	}

	/**
	 * Publish the terminal record for host consumption, then drop the
	 * in-memory snapshot on success. Never unlink the last valid file.
	 */
	drain(launchId: string, terminal: boolean): boolean {
		const snap = this.snapshots.get(launchId);
		// Closing before any implement start (no snapshot) still writes
		// the close-only terminal marker when terminal; non-terminal
		// drain with nothing to drain is a no-op. A second drain never
		// overwrites an already-published file.
		if (!snap) {
			const target = terminal ? mailboxPathForLaunch(this.dir, launchId) : null;
			if (!target) return false;
			try {
				if (this.fsys.existsSync?.(target)) return false;
			} catch {
				this.reportIoError();
				return false;
			}
			return this.publishInternal(launchId, { v: 1, iids: [], terminal: true }, false);
		}
		const record: MailboxRecord = { v: 1, iids: snap.record.iids };
		if (terminal) record.terminal = true;
		if (!this.publishInternal(launchId, record, false)) return false;
		this.snapshots.delete(launchId);
		return true;
	}

	/**
	 * Expire only terminal snapshots past the post-terminal bound.
	 * Active (non-terminal) runs live for the whole run — the 300 s
	 * handshake TTL never drops them. Returns true when one was dropped.
	 */
	expire(launchId: string): boolean {
		const snap = this.snapshots.get(launchId);
		if (!snap || snap.record.terminal !== true) return false;
		if (this.nowMs() - snap.at <= MAILBOX_TERMINAL_TTL_MS) return false;
		this.snapshots.delete(launchId);
		return true;
	}

	/** Host-consumed cleanup: drop snapshot and remove the mailbox file. */
	clear(launchId: string, _reason: "host_consumed" | "unload" | "expiry" | "close"): void {
		this.snapshots.delete(launchId);
		const target = mailboxPathForLaunch(this.dir, launchId);
		if (!target || !this.fsys.removeSync) return;
		try {
			if (this.fsys.existsSync?.(target)) this.fsys.removeSync(target);
		} catch {
			this.reportIoError();
		}
	}
}
