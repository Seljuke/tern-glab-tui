import { expect, test } from "bun:test";
import {
	parseGoalSnapshot,
	type GoalEdge, type GoalFront, type GoalPlanCard, type GoalSnapshotV1, type GoalSpawnCard,
} from "./goal_snapshot";

const encoder = new TextEncoder();
const encode = (value: unknown) => encoder.encode(JSON.stringify(value));
const parse = (value: unknown) => parseGoalSnapshot(encode(value));

const notice = { reason: "criteria-unmet", next: "decide", card: "p2" } as const;
const requested = { kind: "return", from: "p2", to: "p2", round: 2, state: "requested", notice } as const;
const work = {
	kind: "plan", id: "p2", front: "f1", stage: "implement", state: "deciding", round: 1, starts: 1,
	title: "Reject empty names", criteria: { total: 3, verified: 0 },
} as const;
const retrying = { kind: "plan", id: "p3", front: "f2", stage: "verify", state: "pending", round: 1, starts: 1, retry: "requested" } as const;
const spawns = {
	total: 4, active: 1, queued: 1, stopUnconfirmed: 1, unlinked: 1, coverage: "partial", overflow: [],
} as const;
const baseline = {
	v: 1, seq: 8, updatedAt: 1_800_000_000_000, revision: 1, phase: "running", terminal: false, finalize: "pending",
	summary: { goal: "deliver-issues", issues: { admitted: 2, verifyOnly: 1, held: 1 }, spawns, notice },
	fronts: [{ id: "f1", kind: "implementation", issues: 1, iids: [7] }, { id: "f2", kind: "verify-only", issues: 1 }],
	cards: [
		{ kind: "plan", id: "p1", front: "f1", stage: "investigate", state: "accepted", round: 1, starts: 1 },
		work, retrying,
		{ kind: "spawn", id: "s1", name: "Build", front: "f1", role: "implement", state: "succeeded", generation: 1, attempt: { round: 1, ordinal: 1 }, superseded: true },
		{ kind: "spawn", id: "s2", front: "f1", role: "verify", state: "active", generation: 2, superseded: true },
		{ kind: "spawn", id: "s3", front: "f1", state: "queued", generation: 3 },
		{ kind: "spawn", id: "s4", state: "stop-unconfirmed" },
	],
	edges: [
		{ kind: "dependency", from: "p1", to: "p2" },
		{ kind: "dependency", from: "p2", to: "p3" },
		{ kind: "child", from: "p2", to: "s1" },
		{ kind: "child", from: "s1", to: "s2" },
		{ kind: "child", from: "s2", to: "s3" },
		requested,
	],
} as const satisfies GoalSnapshotV1;

const standalone = {
	...baseline,
	summary: {
		...baseline.summary, goal: "standalone", issues: { admitted: 0, verifyOnly: 0 },
	},
	fronts: [
		{ id: "f1", kind: "implementation", issues: 0, label: "Tarefas" },
		{ id: "f2", kind: "check-only", issues: 0 },
	],
} as const satisfies GoalSnapshotV1;

const accepted = { ...requested, state: "accepted", notice: { ...notice, next: "dispatch" } } as const;
const nextRound = { ...work, round: 2, starts: 0, state: "pending" } as const;
const newStart = { ...nextRound, state: "active", starts: 1 } as const;
const replaceWork = (value: unknown) => baseline.cards.map(card => card.id === "p2" ? value : card);
const replaceReturn = (value: unknown) => [...baseline.edges.slice(0, -1), value];
const planId = (n: number): `p${number}` => `p${n}`;
const spawnId = (n: number): `s${number}` => `s${n}`;
const frontId = (n: number): `f${number}` => `f${n}`;

test("keeps all visual facts alongside 72 plan cards, 16 physical roots and 64 active descendants", () => {
	const fronts: GoalFront[] = [];
	const cards: (GoalPlanCard | GoalSpawnCard)[] = [];
	const edges: GoalEdge[] = [];
	for (let f = 1; f <= 24; f++) {
		fronts.push({ id: frontId(f), kind: "implementation", issues: 1 });
		for (const [i, stage] of (["investigate", "implement", "verify"] as const).entries()) {
			const n = (f - 1) * 3 + i + 1;
			const state = i === 0 ? "accepted" : i === 2 ? "pending" : n === 2 ? "deciding" : "active";
			cards.push({ kind: "plan", id: planId(n), front: frontId(f), stage, state, round: 1, starts: i === 2 ? 0 : 1, title: "é".repeat(80) });
			if (i > 0) for (let dep = Math.max(1, f - 21); dep <= f; dep++) {
				edges.push({ kind: "dependency", from: planId(dep * 3 - 2), to: planId(n) });
			}
			if (i === 2) edges.push({ kind: "dependency", from: planId(n - 1), to: planId(n) });
		}
	}
	for (let n = 1; n <= 80; n++) {
		const f = 1 + Math.floor((n - 1) / 5);
		const generation = 1 + (n - 1) % 5;
		cards.push({ kind: "spawn", id: spawnId(n), name: "é".repeat(24), front: frontId(f), state: "active", generation, ...(f === 1 ? { superseded: true as const } : {}) });
		edges.push({ kind: "child", from: generation === 1 ? planId(f * 3 - 1) : spawnId(n - 1), to: spawnId(n) });
	}
	edges.push(requested);
	const value: GoalSnapshotV1 = {
		...baseline, fronts, cards, edges,
		summary: {
			goal: "deliver-issues", issues: { admitted: 24, verifyOnly: 0 }, notice,
			spawns: {
				total: 89, active: 83, queued: 5, stopUnconfirmed: 1, unlinked: 0, coverage: "complete",
				overflow: [
					{ at: "s4", counts: { total: 6, active: 2, queued: 4, stopUnconfirmed: 0, unlinked: 0 } },
					{ at: "p5", counts: { total: 3, active: 1, queued: 1, stopUnconfirmed: 1, unlinked: 0 } },
				],
			},
		},
	};
	const raw = encode(value);
	expect(raw.byteLength).toBeLessThan(192 * 1024);
	expect(parseGoalSnapshot(raw)).toEqual(value);
});

test("differentiates a pending decision, a stage sent back, its real start and a technical retry", () => {
	expect(parse(baseline)).toEqual(baseline);
	const cards = baseline.cards.map(card => card.id === "p2" ? nextRound : card);
	const waiting: GoalSnapshotV1 = { ...baseline, seq: 9, revision: 2, cards, edges: [...baseline.edges.slice(0, -1), accepted] };
	expect(parse(waiting)).toEqual(waiting);
	const started: GoalSnapshotV1 = {
		...waiting, seq: 10,
		cards: waiting.cards.map(card => card.id === "p2" ? newStart : card.id === "p3"
			? { ...retrying, state: "active", starts: 2, retry: "started" } : card),
		edges: [...baseline.edges.slice(0, -1), { ...accepted, state: "started" }],
	};
	expect(parse(started)).toEqual(started);
});

test("keeps a known child below an unresolved parent and counts unassigned overflow without guessing generation", () => {
	const partial: GoalSnapshotV1 = {
		...baseline,
		cards: [...baseline.cards, { kind: "spawn", id: "s5", state: "queued" }],
		edges: [...baseline.edges, { kind: "child", from: "s4", to: "s5" }],
		summary: {
			...baseline.summary,
			spawns: {
				...spawns, total: 7, active: 2, queued: 2, unlinked: 2,
				overflow: [{ at: "unassigned", counts: { total: 2, active: 1, queued: 0, stopUnconfirmed: 0, unlinked: 1 } }],
			},
		},
	};
	expect(parse(partial)).toEqual(partial);
});

test("preserves launch-scoped capacity without converting an absent field or an unlimited zero", () => {
	for (const capacity of [
		{ depth: 3, concurrency: 64 }, { depth: 0, concurrency: 0 }, { depth: 1 }, { concurrency: 8 },
		{ depth: 12, concurrency: 512 }, { depth: "unbounded", concurrency: 0 }, {},
	] as const) {
		expect(parse({ ...baseline, capacity })?.capacity).toEqual(capacity);
	}
	const unknown = parse({ ...baseline, seq: 9 });
	expect(unknown).toEqual({ ...baseline, seq: 9 });
	expect(unknown?.capacity).toBeUndefined();
});

test("keeps the current finalizer separate from phase and transport termination", () => {
	const cancelled = { ...baseline, phase: "cancelled", finalize: "blocked" };
	const ended = { ...baseline, phase: "ended", terminal: true };
	expect(parse(cancelled)).toEqual(cancelled);
	expect(parse({ ...cancelled, terminal: true })).toEqual({ ...cancelled, terminal: true });
	expect(parse(ended)).toEqual(ended);
	expect(parse({ ...ended, finalize: "ready" })?.finalize).toBe("ready");
	expect(parse({ ...cancelled, finalize: "ready" })).toBeUndefined();
	expect(parse({ ...baseline, phase: "paused" })).toBeUndefined();
	expect(parse({ ...baseline, terminal: true })).toBeUndefined();
});

const withSummary = (change: object) => ({ ...baseline, summary: { ...baseline.summary, ...change } });
const withSpawns = (change: object) => withSummary({ spawns: { ...spawns, ...change } });

test("the judge is only named for its own opinions, and always about a stage", () => {
	const opinion = { reason: "gap", next: "decide", card: "p2", judge: "rejected", areas: ["security", "tests"] };
	const frame = { ...withSummary({ notice: opinion }), edges: replaceReturn({ ...requested, notice: opinion }) };
	expect(parse(frame)).toEqual(frame);
	expect(parse(baseline)?.summary.notice).not.toHaveProperty("judge");
	for (const wrong of [{ judge: "Judge notes: private" }, { reason: "worker-blocked" }, { card: undefined }, { areas: ["everything"] }]) {
		expect(parse(withSummary({ notice: { ...opinion, ...wrong } }))).toBeUndefined();
	}
});

test("a standalone chat carries arbitrary task lanes under the 24-stage bound", () => {
	expect(parse(standalone)).toEqual(standalone);
	const cards = Array.from({ length: 24 }, (_, i) => ({
		kind: "plan", id: planId(i + 1), front: "f1", stage: "implement", state: "pending", round: 1, starts: 0,
	}));
	const graph = {
		...standalone,
		cards,
		edges: [],
		fronts: [{ id: "f1", kind: "implementation", issues: 0, label: "Tarefas" }],
		summary: {
			goal: "standalone", issues: { admitted: 0, verifyOnly: 0 },
			spawns: { total: 0, active: 0, queued: 0, stopUnconfirmed: 0, unlinked: 0, coverage: "complete", overflow: [] },
		},
	};
	expect(parse(graph)).toEqual(graph);
	expect(parse({ ...graph, cards: [...cards, { ...cards[0]!, id: planId(25) }] })).toBeUndefined();
});

test.each([
	["an MR iid", { ...standalone, summary: { ...standalone.summary, iid: 12 } }],
	["an admitted issue", { ...standalone, summary: { ...standalone.summary, issues: { admitted: 1, verifyOnly: 0 } } }],
	["a verify-only issue", { ...standalone, summary: { ...standalone.summary, issues: { admitted: 1, verifyOnly: 1 } } }],
	["a held issue", { ...standalone, summary: { ...standalone.summary, issues: { admitted: 0, verifyOnly: 0, held: 1 } } }],
	["an existing issue", { ...standalone, summary: { ...standalone.summary, issues: { admitted: 0, verifyOnly: 0, existing: 1 } } }],
	["a counted front issue", { ...standalone, fronts: [{ ...standalone.fronts[0], issues: 1 }, standalone.fronts[1]] }],
	["an issue id on a front", { ...standalone, fronts: [{ ...standalone.fronts[0], iids: [7] }, standalone.fronts[1]] }],
	["an empty issue id list on a front", { ...standalone, fronts: [{ ...standalone.fronts[0], iids: [] }, standalone.fronts[1]] }],
	["a verify-only front", { ...standalone, fronts: [{ ...standalone.fronts[0], kind: "verify-only" }, standalone.fronts[1]] }],
	["a review front", { ...standalone, fronts: [{ ...standalone.fronts[0], kind: "review" }, standalone.fronts[1]] }],
	["an implementation front classified as check-only", { ...standalone, fronts: [{ ...standalone.fronts[0], kind: "check-only" }, standalone.fronts[1]] }],
	["a verify-only front classified as implementation", { ...standalone, fronts: [standalone.fronts[0], { ...standalone.fronts[1], kind: "implementation" }] }],
])("rejects %s instead of inventing issue scope for a standalone chat", (_label, value) => {
	expect(parse(value)).toBeUndefined();
});

test("a review shows which areas each reviewer covers", () => {
	const review = {
		...baseline, fronts: [{ id: "f1", kind: "review", issues: 0 }], edges: [],
		cards: [{ kind: "plan", id: "p1", front: "f1", stage: "review", state: "active", round: 1, starts: 1, covers: ["behavior", "errors"], criteria: { total: 2, verified: 1 } }],
		summary: { goal: "review-mr", iid: 101, issues: { admitted: 0, verifyOnly: 0 }, spawns: { ...spawns, total: 0, active: 0, queued: 0, stopUnconfirmed: 0, unlinked: 0 } },
	};
	expect(parse(review)).toEqual(review);
	expect(parse({ ...review, cards: [{ ...review.cards[0], covers: ["private"] }] })).toBeUndefined();
});

test("settled history is bounded, linked to an older attempt, and cannot carry an active action", () => {
	const record = { card: "p2", round: 1, ordinal: 1, reason: "unsupported", judge: "rejected" };
	const ready = {
		...withSummary({ notice: undefined }), finalize: "ready",
		cards: replaceWork({ ...work, round: 2, state: "accepted" }),
		edges: baseline.edges.filter(e => e.kind !== "return"),
	};
	expect(parse({ ...ready, resolvedReturns: [record] })?.resolvedReturns).toEqual([record]);
	// A result the lead kept as it was stays in its own round.
	const kept = { ...ready, cards: replaceWork({ ...work, state: "accepted", kept: true }), resolvedReturns: [{ ...record, kept: true }] };
	expect(parse(kept)).toEqual(kept);
	for (const resolvedReturns of [
		[record, record], [{ ...record, round: 2 }], [{ ...record, ordinal: 0 }], [{ ...record, card: "p9" }],
		[{ ...record, next: "decide" }], [{ ...record, reason: "no-result" }],
	]) expect(parse({ ...ready, resolvedReturns })).toBeUndefined();
});

test.each([
	["session/path metadata", { ...baseline, sessionId: "/home/example/private.json" }],
	["a private nested branch", { ...baseline, fronts: [{ ...baseline.fronts[0], branch: "feature/private" }, baseline.fronts[1]] }],
	["a raw-looking front alias", { ...baseline, fronts: [{ ...baseline.fronts[0], id: "internal/root:f1" }, baseline.fronts[1]] }],
	["an agent id in a spawn field", { ...baseline, cards: [...baseline.cards.slice(0, -1), { ...baseline.cards[6], agentId: "child-private" }] }],
	["a worker name used as its display role", { ...baseline, cards: [...baseline.cards.slice(0, -1), { ...baseline.cards[6], role: "Feature maintainer" }] }],
	["a worker name used as a front label", { ...baseline, fronts: [{ ...baseline.fronts[0], kind: "Worker" }, baseline.fronts[1]] }],
	["a result object copied into a card", { ...baseline, cards: replaceWork({ ...work, result: { outcome: "done" } }) }],
	["a key inside criteria counts", { ...baseline, cards: replaceWork({ ...work, criteria: { ...work.criteria, evidence: "private" } }) }],
	["arbitrary goal prose", withSummary({ goal: "Implement the private export" })],
	["arbitrary reason prose", withSummary({ notice: { ...notice, reason: "Export the secret" } })],
	["a title with control characters", { ...baseline, cards: replaceWork({ ...work, title: "line\u0000break" }) }],
	["a title that is not a short label", { ...baseline, cards: replaceWork({ ...work, title: "x".repeat(161) }) }],
	["a URL in an otherwise valid action", withSummary({ notice: { ...notice, next: "https://example.invalid/secret" } })],
	["unapproved runtime settings", { ...baseline, capacity: { depth: 3, concurrency: 64, threads: 8 } }],
])("rejects %s rather than forwarding or trimming it", (_label, value) => {
	expect(parse(value)).toBeUndefined();
});

test.each([
	["duplicate fronts", { ...baseline, fronts: [...baseline.fronts, baseline.fronts[0]] }],
	["duplicate plan cards", { ...baseline, cards: [...baseline.cards, work] }],
	["duplicate physical spawns", { ...baseline, cards: [...baseline.cards, baseline.cards[3]] }],
	["a missing front", { ...baseline, cards: replaceWork({ ...work, front: "f9" }) }],
	["a missing dependency card", { ...baseline, edges: [...baseline.edges, { kind: "dependency", from: "p9", to: "p3" }] }],
	["a duplicate dependency", { ...baseline, edges: [...baseline.edges, baseline.edges[0]] }],
	["a dependency cycle", { ...baseline, edges: [...baseline.edges, { kind: "dependency", from: "p3", to: "p1" }] }],
	["a second parent", { ...baseline, edges: [...baseline.edges, { kind: "child", from: "p1", to: "s1" }] }],
	["a child crossing fronts", { ...baseline, cards: baseline.cards.map(card => card.id === "s2" ? { ...card, front: "f2" } : card) }],
	["a false generation", { ...baseline, cards: baseline.cards.map(card => card.id === "s3" ? { ...card, generation: 12 } : card) }],
	["an unresolved child cycle", {
		...baseline,
		cards: [...baseline.cards, { kind: "spawn", id: "s5", state: "failed" }],
		edges: [...baseline.edges, { kind: "child", from: "s4", to: "s5" }, { kind: "child", from: "s5", to: "s4" }],
		summary: { ...baseline.summary, spawns: { ...spawns, total: 5, unlinked: 0 } },
	}],
	["a return to a missing stage", { ...baseline, edges: replaceReturn({ ...requested, to: "p9" }) }],
	["two open returns for one stage", { ...baseline, edges: [...baseline.edges, { ...requested, from: "finalizer" }] }],
	["a pending decision on a stage that is not waiting", { ...baseline, cards: replaceWork({ ...work, state: "accepted" }) }],
	["a start declared before observation", { ...baseline, cards: replaceWork(nextRound), edges: replaceReturn({ ...accepted, state: "started" }) }],
	["an unobserved active plan card", { ...baseline, cards: replaceWork({ ...work, state: "active", starts: 0 }) }],
	["more approved criteria than exist", { ...baseline, cards: replaceWork({ ...work, criteria: { total: 1, verified: 2 } }) }],
])("rejects %s instead of drawing unsupported topology or activity", (_label, value) => {
	expect(parse(value)).toBeUndefined();
});

test.each([
	["invented active work", withSpawns({ active: 2, queued: 0 })],
	["complete coverage with an unresolved parent", withSpawns({ coverage: "complete" })],
	["an overflow bucket without a real anchor", withSpawns({
		total: 5, overflow: [{ at: "s99", counts: { total: 1, active: 0, queued: 0, stopUnconfirmed: 0, unlinked: 0 } }],
	})],
	["overflow claiming more active/queued than observed", withSpawns({
		total: 5, active: 2, queued: 2,
		overflow: [{ at: "s2", counts: { total: 1, active: 1, queued: 1, stopUnconfirmed: 0, unlinked: 0 } }],
	})],
	["duplicate overflow under one anchor", withSpawns({
		total: 6, overflow: [1, 2].map(() => ({ at: "s2", counts: { total: 1, active: 0, queued: 0, stopUnconfirmed: 0, unlinked: 0 } })),
	})],
	["more than 24 selected issues", withSummary({ issues: { admitted: 24, verifyOnly: 0, held: 1 } })],
	["verify-only count outside admitted scope", withSummary({ issues: { admitted: 2, verifyOnly: 3 } })],
	["a verify-only front above the admitted verify-only subtotal", withSummary({ issues: { ...baseline.summary.issues, verifyOnly: 0 } })],
	["negative effective depth", { ...baseline, capacity: { depth: -1 } }],
	["fractional effective concurrency", { ...baseline, capacity: { concurrency: 0.5 } }],
	["null in place of unknown capacity", { ...baseline, capacity: null }],
])("rejects %s rather than showing misleading counts or limits", (_label, value) => {
	expect(parse(value)).toBeUndefined();
});

test("keeps admitted verify-only issues even when a front is not yet represented", () => {
	const partial = withSummary({ issues: { admitted: 3, verifyOnly: 2, held: 1 } });
	expect(parse(partial)).toEqual(partial);
});

test("reserves the 72-node plan budget for multi-issue goals without counting spawns as plan slots", () => {
	const cards = Array.from({ length: 25 }, (_, i) => ({ ...work, id: planId(i + 1), state: "pending", starts: 0 }));
	const graph = {
		...baseline, cards, edges: [], fronts: [{ ...baseline.fronts[0], issues: 1 }],
		summary: {
			goal: "deliver-issue", issues: { admitted: 1, verifyOnly: 0 },
			spawns: { total: 0, active: 0, queued: 0, stopUnconfirmed: 0, unlinked: 0, coverage: "complete", overflow: [] },
		},
	};
	for (const goal of ["deliver-issue", "review-mr"] as const) {
		const issueCount = goal === "review-mr" ? 0 : 1;
		const summary = { ...graph.summary, goal, issues: { admitted: issueCount, verifyOnly: 0 } };
		const fronts = [{ ...graph.fronts[0], issues: issueCount }];
		expect(parse({ ...graph, fronts, summary })).toBeUndefined();
		expect(parse({ ...graph, fronts, cards: cards.slice(0, 24), summary })?.cards).toHaveLength(24);
	}
	const tooMany = Array.from({ length: 73 }, (_, i) => ({ ...cards[0], id: planId(i + 1) }));
	expect(parse({
		...graph, cards: tooMany, summary: { ...graph.summary, goal: "deliver-issues" },
		capacity: { depth: "unbounded", concurrency: 1_000 },
	})).toBeUndefined();
});

test("uses overflow for physical detail above the independent spawn-card budget", () => {
	const count = 129;
	const root = { ...work, state: "active", starts: 1 } as const;
	const children = Array.from({ length: count }, (_, i): GoalSpawnCard => ({
		kind: "spawn", id: spawnId(i + 1), front: "f1", state: "active", generation: 1,
	}));
	const links: GoalEdge[] = children.map(c => ({ kind: "child", from: root.id, to: c.id }));
	const exact = {
		...baseline, cards: [root, ...children], edges: links,
		summary: {
			...baseline.summary,
			spawns: { total: count, active: count, queued: 0, stopUnconfirmed: 0, unlinked: 0, coverage: "complete", overflow: [] },
		},
		capacity: { concurrency: 0 },
	};
	expect(parse(exact)).toBeUndefined();
	const bounded: GoalSnapshotV1 = {
		...baseline, capacity: exact.capacity, cards: [root, ...children.slice(0, -1)], edges: links.slice(0, -1),
		summary: {
			...baseline.summary,
			spawns: {
				...exact.summary.spawns, coverage: "complete",
				overflow: [{ at: root.id, counts: { total: 1, active: 1, queued: 0, stopUnconfirmed: 0, unlinked: 0 } }],
			},
		},
	};
	expect(parse(bounded)).toEqual(bounded);
});

test("rejects shadowed fields even when the last value on the wire is safe", () => {
	const json = JSON.stringify(baseline).replace('"goal":"deliver-issues"', '"goal":"private","g\\u006fal":"deliver-issues"');
	expect(parseGoalSnapshot(encoder.encode(json))).toBeUndefined();
});

test("rejects malformed UTF-8, bad envelopes and frames over the byte budget", () => {
	expect(parseGoalSnapshot(new Uint8Array())).toBeUndefined();
	expect(parseGoalSnapshot(new Uint8Array([0xc0, 0x80]))).toBeUndefined();
	expect(parseGoalSnapshot(encoder.encode('{"v":1'))).toBeUndefined();
	expect(parse({ ...baseline, v: 2 })).toBeUndefined();
	expect(parse({ ...baseline, terminal: undefined })).toBeUndefined();
	expect(parse({ ...baseline, seq: Number.MAX_SAFE_INTEGER + 1 })).toBeUndefined();
	const raw = encode(baseline);
	const padded = new Uint8Array(192 * 1024 + 1).fill(0x20);
	padded.set(raw);
	expect(parseGoalSnapshot(padded.subarray(0, -1))).toEqual(baseline);
	expect(parseGoalSnapshot(padded)).toBeUndefined();
});
