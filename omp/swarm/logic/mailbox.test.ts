import { describe, expect, test } from "bun:test";
import * as fs from "fs";
import * as os from "os";
import * as path from "path";
import {
	MAILBOX_MAX_BYTES,
	MAILBOX_MAX_IIDS,
	MAILBOX_TERMINAL_TTL_MS,
	MAILBOX_TTL_MS,
	MailboxWriter,
	type MailboxRecord,
	type MailboxState,
	mailboxPathForLaunch,
	mailboxRecordFromState,
	parseMailboxPayload,
	validateMailboxRequest,
} from "./mailbox";

/** (a)-(i) from the Task 3 brief. Injected FS/clock; no real disk side effects
 *  except through the injected writer under test. */

function rec(over: Partial<MailboxRecord> = {}): MailboxRecord {
	return { v: 1, iids: [], ...over };
}

describe("mailbox request validation (both halves)", () => {
	test("only a genuinely empty terminal request can close without iids", () => {
		expect(validateMailboxRequest([], [10, 20])).toBeNull();
		expect(validateMailboxRequest([], [10, 20], { terminal: true })).toEqual(rec({ terminal: true }));
		expect(validateMailboxRequest([99], [10, 20], { terminal: true })).toBeNull();
	});
	test("(f) non-subset request rejected", () => {
		// A request with only non-subset ids is rejected; a mixed request
		// drops the non-subset ids and keeps the admitted subset.
		expect(validateMailboxRequest([10, 99], [10, 20])).toEqual(rec({ iids: [10] }));
		expect(validateMailboxRequest([99], [10, 20])).toBeNull();
	});
	test("(e) iid outside eligible subset dropped, subset kept", () => {
		expect(validateMailboxRequest([10, 99, 20], [10, 20])).toEqual(rec({ iids: [10, 20] }));
		expect(validateMailboxRequest([99], [10, 20])).toBeNull();
	});
	test("duplicates and order normalized; >24 rejected; empty-after-filter rejected", () => {
		expect(validateMailboxRequest([20, 10, 10], [10, 20])).toEqual(rec({ iids: [10, 20] }));
		expect(validateMailboxRequest(Array.from({ length: 25 }, (_, i) => i + 1),
			Array.from({ length: 25 }, (_, i) => i + 1))).toBeNull();
		expect(validateMailboxRequest([0, -1, 1.5, "10" as never], [10])).toBeNull();
	});
	test("terminal flag preserved only when true", () => {
		expect(validateMailboxRequest([10], [10], { terminal: true })).toEqual(
			rec({ iids: [10], terminal: true }),
		);
		expect(validateMailboxRequest([10], [10], { terminal: false })).toEqual(rec({ iids: [10] }));
	});
});

describe("mailbox payload parsing", () => {
	test("(h) only {v, iids, terminal?}; sorted unique; <=24; <=4 KiB", () => {
		// Stored payloads must be canonical (sorted ascending, unique);
		// unsorted stored snapshots are rejected.
		expect(parseMailboxPayload('{"v":1,"iids":[20,10]}')).toBeNull();
		expect(parseMailboxPayload('{"v":1,"iids":[10,20]}')).toEqual(rec({ iids: [10, 20] }));
		expect(parseMailboxPayload('{"v":1,"iids":[10],"terminal":true}')).toEqual(
			rec({ iids: [10], terminal: true }),
		);
		// Close-only terminal: exactly {v:1, iids:[], terminal:true} is
		// allowed; an empty non-terminal payload is not.
		expect(parseMailboxPayload('{"v":1,"iids":[],"terminal":true}')).toEqual(
			rec({ iids: [], terminal: true }),
		);
		expect(parseMailboxPayload('{"v":1,"iids":[]}')).toBeNull();
		// Extra keys (titles/text/URLs/host) are not a mailbox payload.
		expect(parseMailboxPayload('{"v":1,"iids":[10],"title":"x"}')).toBeNull();
		expect(parseMailboxPayload('{"v":1,"iids":[10],"host":"h"}')).toBeNull();
		expect(parseMailboxPayload('{"v":1,"iids":[10],"terminal":"yes"}')).toBeNull();
		expect(parseMailboxPayload('{"v":2,"iids":[10]}')).toBeNull();
		expect(parseMailboxPayload('{"v":1,"iids":[10,10]}')).toBeNull();
		expect(parseMailboxPayload('{"v":1,"iids":[10,0]}')).toBeNull();
		expect(parseMailboxPayload("not json")).toBeNull();
		expect(parseMailboxPayload('{"v":1}')).toBeNull();
		expect(parseMailboxPayload(`{"v":1,"iids":[${Array.from({ length: 25 }, (_, i) => i + 1).join(",")}]}`)).toBeNull();
		expect(parseMailboxPayload("x".repeat(MAILBOX_MAX_BYTES + 1))).toBeNull();
		expect(MAILBOX_MAX_IIDS).toBe(24);
		expect(MAILBOX_MAX_BYTES).toBe(4096);
	});
});

describe("mailbox record from accepted state", () => {
	const state = (iids: number[], terminal?: boolean): MailboxState => ({
		eligible: [10, 20, 30],
		accepted: new Set(iids),
		terminal,
	});
	test("monotonic: adds only new accepted ids, sorted unique", () => {
		expect(mailboxRecordFromState(state([20, 10]))).toEqual(rec({ iids: [10, 20] }));
		expect(mailboxRecordFromState(state([]))).toBeNull();
		expect(mailboxRecordFromState(state([], true))).toEqual(rec({ terminal: true }));
		expect(mailboxRecordFromState(state([99], true))).toBeNull();
		expect(mailboxRecordFromState(state([30], true))).toEqual(
			rec({ iids: [30], terminal: true }),
		);
		expect(mailboxRecordFromState(state([99]))).toBeNull(); // not eligible
		// No admitted implementables → no close-only record either.
		expect(
			mailboxRecordFromState({ eligible: [], accepted: new Set(), terminal: true }),
		).toBeNull();
	});
});

describe("mailbox path", () => {
	test("keyed by launch id inside the swarm-state directory", () => {
		const p = mailboxPathForLaunch("/data/swarm", "abcdef0123456789");
		expect(p).toBe("/data/swarm/abcdef0123456789.mailbox.json");
		expect(mailboxPathForLaunch("/data/swarm", "../evil")).toBeNull();
		expect(mailboxPathForLaunch("/data/swarm", "")).toBeNull();
		expect(mailboxPathForLaunch("relative/swarm", "abcdef01")).toBeNull();
	});
});

describe("mailbox writer (injected fs)", () => {
	test("(h) atomic tmp+rename leaves no partial file", () => {
		const dir = fs.mkdtempSync(path.join(os.tmpdir(), "mb-"));
		const written: string[] = [];
		const fsImpl = {
			writeFileSync: (p: string, data: string) => {
				written.push(p);
				fs.writeFileSync(p, data, { mode: 0o600 });
			},
			renameSync: (from: string, to: string) => fs.renameSync(from, to),
			mkdirSync: (p: string) => fs.mkdirSync(p, { recursive: true }),
		};
		const w = new MailboxWriter(dir, fsImpl);
		w.publish("abcdef0123456789", rec({ iids: [10, 20] }));
		expect(written).toEqual([path.join(dir, "abcdef0123456789.mailbox.json.tmp")]);
		expect(fs.existsSync(path.join(dir, "abcdef0123456789.mailbox.json.tmp"))).toBe(false);
		expect(JSON.parse(fs.readFileSync(path.join(dir, "abcdef0123456789.mailbox.json"), "utf8"))).toEqual(
			{ v: 1, iids: [10, 20] },
		);
	});
	test("(g) host-consumed clear removes the file", () => {
		const removes: string[] = [];
		const w = new MailboxWriter("/data/swarm", {
			writeFileSync: () => {},
			renameSync: () => {},
			mkdirSync: () => {},
			removeSync: (p: string) => removes.push(p),
			existsSync: () => true,
		});
		w.snapshot("abcdef0123456789", rec({ iids: [10] }));
		expect(w.hasSnapshot("abcdef0123456789")).toBe(true);
		w.clear("abcdef0123456789", "host_consumed");
		expect(w.hasSnapshot("abcdef0123456789")).toBe(false);
		expect(removes).toEqual(["/data/swarm/abcdef0123456789.mailbox.json"]);
	});
	test("active run older than the 300s handshake TTL still publishes", () => {
		let now = 1000;
		const dir = fs.mkdtempSync(path.join(os.tmpdir(), "mb-"));
		const w = new MailboxWriter(dir, {
			writeFileSync: (p: string, data: string) => fs.writeFileSync(p, data, { mode: 0o600 }),
			renameSync: (from: string, to: string) => fs.renameSync(from, to),
			mkdirSync: (p: string) => fs.mkdirSync(p, { recursive: true }),
			removeSync: (p: string) => fs.rmSync(p, { force: true }),
			existsSync: (p: string) => fs.existsSync(p),
		}, () => now);
		w.snapshot("abcdef0123456789", rec({ iids: [10] }));
		now += MAILBOX_TTL_MS * 2;
		expect(w.expire("abcdef0123456789")).toBe(false);
		expect(w.hasSnapshot("abcdef0123456789")).toBe(true);
		expect(w.publish("abcdef0123456789", rec({ iids: [10, 20] }))).toBe(true);
		expect(JSON.parse(fs.readFileSync(path.join(dir, "abcdef0123456789.mailbox.json"), "utf8"))).toEqual(
			{ v: 1, iids: [10, 20] },
		);
		fs.rmSync(dir, { recursive: true, force: true });
	});
	for (const failure of ["mkdir", "write", "rename"] as const) {
		test(`failed ${failure} preserves the last valid mailbox, including at shutdown`, () => {
			const dir = fs.mkdtempSync(path.join(os.tmpdir(), "mb-"));
			const launchId = "abcdef0123456789";
			const target = mailboxPathForLaunch(dir, launchId)!;
			let fail = false;
			const reports: string[] = [];
			try {
				const w = new MailboxWriter(dir, {
					mkdirSync: (p) => {
						if (fail && failure === "mkdir") throw new Error("directory is unavailable");
						fs.mkdirSync(p, { recursive: true });
					},
					writeFileSync: (p, data) => {
						// Simulate a partial write before running out of disk.
						fs.writeFileSync(p, fail && failure === "write" ? data.slice(0, 1) : data);
						if (fail && failure === "write") throw new Error("disk is full");
					},
					renameSync: (from, to) => {
						if (fail && failure === "rename") throw new Error("rename denied");
						fs.renameSync(from, to);
					},
					removeSync: (p) => fs.rmSync(p, { force: true }),
					existsSync: fs.existsSync,
				}, undefined, () => { reports.push("publication failed"); });
				expect(w.publish(launchId, rec({ iids: [10] }))).toBe(true);
				fail = true;
				const newer = rec({ iids: [10, 20] });
				expect(w.publish(launchId, newer)).toBe(false);
				expect(w.drain(launchId, true)).toBe(false);
				expect(w.read(launchId)).toEqual({ v: 1, iids: [10] });
				expect(fs.existsSync(`${target}.tmp`)).toBe(false);
				expect(reports).toEqual(["publication failed"]);
			} finally {
				fs.rmSync(dir, { recursive: true, force: true });
			}
		});
	}
	test("terminal drain leaves the file on disk for host consumption", () => {
		const dir = fs.mkdtempSync(path.join(os.tmpdir(), "mb-"));
		const w = new MailboxWriter(dir, {
			writeFileSync: (p: string, data: string) => fs.writeFileSync(p, data, { mode: 0o600 }),
			renameSync: (from: string, to: string) => fs.renameSync(from, to),
			mkdirSync: (p: string) => fs.mkdirSync(p, { recursive: true }),
			removeSync: (p: string) => fs.rmSync(p, { force: true }),
			existsSync: (p: string) => fs.existsSync(p),
		});
		w.snapshot("abcdef0123456789", rec({ iids: [10] }));
		expect(w.drain("abcdef0123456789", true)).toBe(true);
		const p = path.join(dir, "abcdef0123456789.mailbox.json");
		expect(fs.existsSync(p)).toBe(true);
		expect(JSON.parse(fs.readFileSync(p, "utf8"))).toEqual({ v: 1, iids: [10], terminal: true });
		expect(w.hasSnapshot("abcdef0123456789")).toBe(false);
		w.drain("abcdef0123456789", true);
		expect(w.read("abcdef0123456789")).toEqual(rec({ iids: [10], terminal: true }));
		fs.rmSync(dir, { recursive: true, force: true });
	});
	test("closing before any implement start writes a readable close-only file", () => {
		const dir = fs.mkdtempSync(path.join(os.tmpdir(), "mb-"));
		try {
			const w = new MailboxWriter(dir);
			const launchId = "abcdef0123456789";
			expect(w.drain(launchId, false)).toBe(false);
			expect(w.drain(launchId, true)).toBe(true);
			expect(w.read(launchId)).toEqual(rec({ terminal: true }));
		} finally {
			fs.rmSync(dir, { recursive: true, force: true });
		}
	});
	test("an empty snapshot drains as a close-only terminal", () => {
		const dir = fs.mkdtempSync(path.join(os.tmpdir(), "mb-"));
		try {
			const w = new MailboxWriter(dir);
			const launchId = "abcdef0123456789";
			w.snapshot(launchId, rec({ terminal: true }));
			expect(w.drain(launchId, true)).toBe(true);
			expect(w.read(launchId)).toEqual(rec({ terminal: true }));
		} finally {
			fs.rmSync(dir, { recursive: true, force: true });
		}
	});
	test("non-terminal drain still publishes the accepted iids", () => {
		const dir = fs.mkdtempSync(path.join(os.tmpdir(), "mb-"));
		try {
			const w = new MailboxWriter(dir);
			const launchId = "abcdef0123456789";
			w.snapshot(launchId, rec({ iids: [10] }));
			expect(w.drain(launchId, false)).toBe(true);
			expect(w.read(launchId)).toEqual(rec({ iids: [10] }));
		} finally {
			fs.rmSync(dir, { recursive: true, force: true });
		}
	});
	test("terminal snapshot expires only past the post-terminal bound", () => {
		let now = 1000;
		const w = new MailboxWriter("/data/swarm", {
			writeFileSync: () => {},
			renameSync: () => {},
			mkdirSync: () => {},
			removeSync: () => {},
			existsSync: () => true,
		}, () => now);
		w.snapshot("abcdef0123456789", rec({ iids: [10], terminal: true }));
		now += MAILBOX_TTL_MS + 1;
		expect(w.expire("abcdef0123456789")).toBe(false);
		now += MAILBOX_TERMINAL_TTL_MS;
		expect(w.expire("abcdef0123456789")).toBe(true);
		expect(MAILBOX_TTL_MS).toBe(300_000);
	});
});
