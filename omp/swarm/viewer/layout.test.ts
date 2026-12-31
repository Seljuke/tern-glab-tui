import { describe, expect, test } from "bun:test";
import { parseGoalSnapshot, type GoalSnapshotV1 } from "../logic/goal_snapshot";
import { layoutGoal, type GoalLayout, type Placed, type Point, type Wire } from "./layout";

type Stage = "investigate" | "implement" | "verify" | "review" | "step";
type Row = { lane: number; stage?: Stage; needs?: number[]; state?: string; title?: string; starts?: number; round?: number };
type Extra = {
	returns?: { from: number | "finalizer"; to: number; state?: "requested" | "accepted" | "started" }[];
	agents?: { of: number | string; id: string; name?: string; state?: string }[]; finalize?: string; labels?: string[]; goal?: string;
};

/** A plan written by row numbers (from 1), checked by the real decoder so no test draws an impossible Swarm. */
function plan(rows: Row[], extra: Extra = {}): GoalSnapshotV1 {
	const lanes = Math.max(...rows.map(r => r.lane));
	const waiting = new Set((extra.returns ?? []).filter(r => (r.state ?? "requested") === "requested").map(r => r.to));
	const cards: Record<string, unknown>[] = rows.map((r, i) => {
		const state = r.state ?? (waiting.has(i + 1) ? "deciding" : "pending");
		return {
			kind: "plan", id: `p${i + 1}`, front: `f${r.lane}`, stage: r.stage ?? "implement", state, round: r.round ?? 1,
			starts: r.starts ?? (state === "pending" ? 0 : 1), title: r.title ?? `Etapa número ${i + 1}`,
		};
	});
	const generation = new Map<string, number>();
	const spawns = (extra.agents ?? []).map(a => {
		const parent = typeof a.of === "number" ? `p${a.of}` : a.of;
		const depth = typeof a.of === "number" ? 1 : generation.get(parent)! + 1;
		generation.set(a.id, depth);
		const owner = typeof a.of === "number" ? cards[a.of - 1]!.front : undefined;
		return { card: { kind: "spawn", id: a.id, name: a.name ?? a.id, state: a.state ?? "active", generation: depth, front: owner }, parent };
	});
	for (const s of spawns) s.card.front ??= spawns.find(o => o.card.id === s.parent)?.card.front;
	const count = (state: string) => spawns.filter(s => s.card.state === state).length;
	const raw = {
		v: 1, seq: 1, updatedAt: 10, revision: 1, phase: "running", terminal: false, finalize: extra.finalize ?? "pending",
		summary: {
			goal: extra.goal ?? "deliver-issues", issues: { admitted: extra.goal ? 0 : lanes, verifyOnly: 0 },
			spawns: { total: spawns.length, active: count("active"), queued: count("queued"), stopUnconfirmed: 0, unlinked: 0, coverage: "complete", overflow: [] },
		},
		fronts: Array.from({ length: lanes }, (_, i) => ({
			id: `f${i + 1}`,
			kind: extra.goal === "standalone"
				? rows.some(r => r.lane === i + 1 && (r.stage ?? "implement") !== "verify") ? "implementation" : "check-only"
				: extra.goal ? "review" : "implementation",
			issues: extra.goal ? 0 : 1, ...(extra.labels?.[i] && { label: extra.labels[i] }),
		})),
		cards: [...cards, ...spawns.map(s => s.card)],
		edges: [
			...rows.flatMap((r, i) => (r.needs ?? []).map(n => ({ kind: "dependency", from: `p${n}`, to: `p${i + 1}` }))),
			...spawns.map(s => ({ kind: "child", from: s.parent, to: s.card.id })),
			...(extra.returns ?? []).map(r => ({
				kind: "return", from: r.from === "finalizer" ? r.from : `p${r.from}`, to: `p${r.to}`, state: r.state ?? "requested",
				round: (rows[r.to - 1]!.round ?? 1) + Number((r.state ?? "requested") === "requested"), notice: { reason: "incomplete", next: "decide", card: `p${r.to}` },
			})),
		],
	};
	const snapshot = parseGoalSnapshot(new TextEncoder().encode(JSON.stringify(raw)));
	if (!snapshot) throw new Error("invalid fixture");
	return snapshot;
}
/** Investigate, implement and verify, one lane per issue. */
const lanes = (n: number, extra?: Extra, links: [number, number][] = []) => plan(Array.from({ length: n }, (_, i) => (["investigate", "implement", "verify"] as const)
	.map((stage, j) => ({ lane: i + 1, stage, needs: [...(j ? [i * 3 + j] : []), ...links.filter(([, to]) => to === i * 3 + j + 1).map(([from]) => from)] }))).flat(), extra);

type Box = { name: string; x1: number; y1: number; x2: number; y2: number };
/** The ink of a node: its emblem, and its words as wide as they can be. */
function ink(n: Placed): Box[] {
	const at = (name: string, x1: number, y1: number, x2: number, y2: number) => ({ name: `${n.id} ${name}`, x1: n.x + x1, y1: n.y + y1, x2: n.x + x2, y2: n.y + y2 });
	if (n.kind === "lane") return [at("name", 0, 0, n.width, n.height)];
	const half = { goal: 32, stage: 22, gate: 29, final: 29, human: 27 }[n.kind];
	const emblem = at("emblem", n.cx - half, n.cy - half, n.cx + half, n.cy + half);
	if ((n.kind === "human" || n.kind === "goal") && n.cx > n.cy) return [emblem, at("words", n.width / 2 - 85, n.cy * 2 + 7, n.width / 2 + 85, n.cy * 2 + 43)];
	const lines = n.lines * 19 + 17, top = n.cy - lines / 2;
	return [emblem, at("words", n.cx + 41, top, n.width, top + lines + (n.agents.length + Number(n.more > 0)) * 18)];
}
type Segment = { wire: Wire; a: Point; b: Point };
const segments = (graph: GoalLayout): Segment[] => graph.wires.flatMap(wire => wire.points.slice(1).map((b, i) => ({ wire, a: wire.points[i]!, b })));

/** The promises of the drawing: nothing overlaps, nothing crosses words, every crossing has a bridge. */
function clear(graph: GoalLayout) {
	const boxes = graph.nodes.flatMap(ink);
	for (const [i, a] of boxes.entries()) for (const b of boxes.slice(i + 1)) {
		if (a.name.split(" ")[0] !== b.name.split(" ")[0] && a.x1 < b.x2 && b.x1 < a.x2 && a.y1 < b.y2 && b.y1 < a.y2) throw new Error(`${a.name} over ${b.name}`);
	}
	for (const b of boxes) if (b.x1 < -1 || b.x2 > graph.width + 1 || b.y2 > graph.height) throw new Error(`${b.name} outside the drawing`);
	const all = segments(graph);
	for (const { wire, a, b } of all) {
		const x1 = Math.min(a.x, b.x), x2 = Math.max(a.x, b.x), y1 = Math.min(a.y, b.y), y2 = Math.max(a.y, b.y);
		if (!(x1 >= 0 && x2 <= graph.width && y1 >= 0 && y2 <= graph.height)) throw new Error(`${wire.id} leaves the drawing`);
		if (a.x !== b.x && a.y !== b.y && !(wire.from === "finalizer")) throw new Error(`${wire.id} is not straight: ${JSON.stringify(wire.points)}`);
		for (const box of boxes) {
			const own = box.name.endsWith("emblem") && (box.name.startsWith(`${wire.from} `) || box.name.startsWith(`${wire.to} `));
			if (!own && x1 < box.x2 - 1 && x2 > box.x1 + 1 && y1 < box.y2 - 1 && y2 > box.y1 + 1) throw new Error(`${wire.id} runs over ${box.name}`);
		}
	}
	for (const [i, s] of all.entries()) for (const o of all.slice(i + 1)) {
		if (s.wire === o.wire) continue;
		const upright = s.a.x === s.b.x;
		if (upright !== (o.a.x === o.b.x)) continue;
		const across = upright ? Math.abs(s.a.x - o.a.x) : Math.abs(s.a.y - o.a.y);
		const lo = (p: Segment) => upright ? Math.min(p.a.y, p.b.y) : Math.min(p.a.x, p.b.x), hi = (p: Segment) => upright ? Math.max(p.a.y, p.b.y) : Math.max(p.a.x, p.b.x);
		const along = Math.min(hi(s), hi(o)) - Math.max(lo(s), lo(o));
		// A branch leaves its trunk on a short curve; nothing else may share a track.
		if (across < 9 && along > 20) throw new Error(`${s.wire.id} and ${o.wire.id} share ${Math.round(along)}px: ${JSON.stringify([s.wire.points, o.wire.points])}`);
	}
	for (const v of all) for (const h of all) {
		if (v.wire === h.wire || v.a.x !== v.b.x || h.a.y !== h.b.y) continue;
		const { x } = v.a, { y } = h.a;
		if (y <= Math.min(v.a.y, v.b.y) + 9 || y >= Math.max(v.a.y, v.b.y) - 9 || x <= Math.min(h.a.x, h.b.x) + 3 || x >= Math.max(h.a.x, h.b.x) - 3) continue;
		if (!v.wire.hops.some(d => { const [, hx, hy] = /^M([\d.]+) ([\d.]+)/.exec(d)!; return Math.abs(Number(hx) - x) < 1 && Math.abs(Number(hy) - y) < 20; })) throw new Error(`${v.wire.id} crosses ${h.wire.id} without a bridge`);
	}
	for (const n of graph.nodes) if (n.kind === "stage" || n.kind === "gate") {
		const tips = graph.wires.filter(w => w.to === n.id && Math.abs(w.points.at(-1)!.y - (n.y + n.cy - (n.kind === "gate" ? 29 : 22) - 3)) < 1);
		if (tips.length !== 1) throw new Error(`${n.id} is reached by ${tips.length} lines`);
	}
}
const node = (graph: GoalLayout, id: string) => graph.nodes.find(n => n.id === id)!;
const center = (graph: GoalLayout, id: string) => ({ x: node(graph, id).x + node(graph, id).cx, y: node(graph, id).y + node(graph, id).cy });
const wire = (graph: GoalLayout, id: string) => graph.wires.find(w => w.id === id)!;

describe("the lane map", () => {
	const reference = () => plan([
		{ lane: 1, stage: "investigate", title: "Definir contrato" }, { lane: 1, title: "Implementar API", needs: [1] }, { lane: 1, stage: "verify", title: "Gate da API", needs: [2] },
		{ lane: 2, stage: "investigate", title: "Desenhar interface" }, { lane: 2, title: "Integrar Web", needs: [4, 6] },
		{ lane: 3, title: "Preparar mocks", needs: [1] }, { lane: 3, stage: "verify", title: "Testar contrato", needs: [3, 6] },
	], { labels: ["API", "Web", "QA"], returns: [{ from: 3, to: 2 }, { from: "finalizer", to: 5 }] });

	test("three connected fronts read like the reference: own column and color, joints where lines meet", () => {
		const graph = layoutGoal(reference(), { width: 1200, height: 900 });
		clear(graph);
		// The front that connects the other two sits between them, and starts below what it waits for.
		expect(center(graph, "p1").x).toBeLessThan(center(graph, "p6").x);
		expect(center(graph, "p6").x).toBeLessThan(center(graph, "p4").x);
		expect(center(graph, "p6").y).toBeGreaterThan(center(graph, "p1").y);
		expect(new Set(graph.nodes.filter(n => n.kind === "lane").map(n => n.tone)).size).toBe(3);
		expect(graph.nodes.filter(n => n.kind === "gate").map(n => n.id).sort()).toEqual(["p3", "p7"]);
		// The line that opens a front already wears its color; the others keep where they came from.
		expect(wire(graph, "p1-p6").tone).toBe(node(graph, "p6").tone!);
		expect(wire(graph, "p6-p5").tone).toBe(node(graph, "p6").tone!);
		expect(wire(graph, "p6-p5").dots.map(p => p.x)).toContain(center(graph, "p5").x);
		expect(wire(graph, "return-p2")).toMatchObject({ tone: "amber", from: "p3", dashed: true, label: { text: "R2", pill: true } });
		expect(wire(graph, "return-p5").label!.text).toBe("Correção Web · R2");
		expect(wire(graph, "deliver")).toMatchObject({ dashed: true, label: { text: "Se aprovado" } });
	});

	test("a wide panel shows every front side by side; a narrow one wraps them into even bands", () => {
		for (const [n, width, columns] of [[3, 1000, 3], [4, 760, 2], [5, 760, 3], [6, 1500, 6], [3, 500, 2], [2, 340, 1]] as const) {
			const graph = layoutGoal(lanes(n), { width, height: 900 });
			clear(graph);
			const xs = new Set(graph.nodes.filter(n => n.kind === "stage").map(n => n.x + n.cx));
			expect([n, width, xs.size]).toEqual([n, width, columns]);
			expect(graph.width).toBeLessThanOrEqual(width);
		}
	});

	test("one issue is a straight line down, with the goal beside its words", () => {
		const graph = layoutGoal(lanes(1), { width: 700, height: 900 });
		clear(graph);
		expect(new Set(["goal", "p1", "p2", "p3", "finalizer", "human"].map(id => center(graph, id).x)).size).toBe(1);
	});

	test("before the plan exists, only the way ahead is drawn", () => {
		const planning = { ...plan([{ lane: 1 }]), phase: "planning" as const, fronts: [], cards: [], edges: [] };
		const graph = layoutGoal(planning, { width: 900, height: 900 });
		clear(graph);
		expect(graph.nodes.map(n => n.id)).toEqual(["goal", "finalizer", "human"]);
		expect(graph.wires.map(w => [w.from, w.to, w.dashed])).toEqual([["goal", "finalizer", true], ["finalizer", "human", true]]);
	});

	test("spare height becomes air, and never pushes the drawing out of the panel", () => {
		const tight = layoutGoal(lanes(3), { width: 1000 }), airy = layoutGoal(lanes(3), { width: 1000, height: tight.height + 120 });
		expect(airy.height).toBeGreaterThan(tight.height + 60);
		expect(airy.height).toBeLessThanOrEqual(tight.height + 121);
		clear(airy);
	});

	test("live agents appear under their own stage, nested ones indented, the rest counted", () => {
		const agents = [{ of: 2, id: "s1", name: "BuildApi" }, { of: "s1", id: "s2", name: "Testes" }, ...Array.from({ length: 8 }, (_, i) => ({ of: "s2", id: `s${i + 3}` }))];
		const rows: Row[] = [{ lane: 1, state: "accepted" }, { lane: 1, state: "active", needs: [1] }, { lane: 2, state: "accepted" }];
		const graph = layoutGoal(plan(rows, { agents }), { width: 700, height: 900 });
		clear(graph);
		expect(node(graph, "p2").agents.map(a => [a.name, a.depth])).toEqual([["BuildApi", 0], ["Testes", 1], ["s3", 2], ["s4", 2]]);
		expect(node(graph, "p2").more).toBe(6);
		// Once the stage is done its agents move to the details, and the drawing gets quiet again.
		expect(layoutGoal(plan(rows.map(r => ({ ...r, state: "accepted" })), { agents }), { width: 700, height: 900 }).nodes.every(n => !n.agents.length)).toBe(true);
	});

	test("agents and returns come and go without moving the stages or the scale", () => {
		const rows: Row[] = [1, 2, 3].flatMap(lane => [{ lane, state: "accepted" }, { lane, state: "active", needs: [lane * 3 - 2] }, { lane, stage: "verify" as const, needs: [lane * 3 - 1] }]);
		const still = layoutGoal(plan(rows), { width: 1000, height: 960 });
		const busy = layoutGoal(plan(rows, { agents: [{ of: 2, id: "s1" }, { of: "s1", id: "s2" }, { of: 5, id: "s3" }] }), { width: 1000, height: 960 });
		const again = layoutGoal(plan(rows.map((r, i) => i === 1 ? { ...r, state: "deciding" } : r), { returns: [{ from: 2, to: 2 }] }), { width: 1000, height: 960 });
		const centers = (graph: GoalLayout) => rows.map((_, i) => center(graph, `p${i + 1}`));
		expect(centers(busy)).toEqual(centers(still));
		expect(centers(again)).toEqual(centers(still));
		// A crowd still pushes what is below it, but never changes the scale that was chosen.
		const crowd = layoutGoal(plan(rows, { agents: Array.from({ length: 9 }, (_, i) => ({ of: 2, id: `s${i + 1}` })) }), { width: 1000, height: 960 });
		clear(crowd);
		expect(center(crowd, "p2")).toEqual(center(still, "p2"));
		expect(crowd.quiet).toBe(still.height);
		expect(crowd.height).toBeGreaterThan(still.height);
	});

	test("only confirmed work moves: an accepted stage feeding a running one", () => {
		const graph = layoutGoal(plan([{ lane: 1, state: "accepted" }, { lane: 1, state: "active", needs: [1] }, { lane: 1, needs: [2] }, { lane: 2, state: "active" }]), { width: 900, height: 900 });
		expect(graph.wires.filter(w => w.active).map(w => w.id).sort()).toEqual(["goal-p4", "p1-p2"]);
	});

	test("an open decision is dashed; once the lead sends it back the loop is solid", () => {
		const rows: Row[] = [{ lane: 1, state: "accepted" }, { lane: 1, needs: [1] }];
		for (const [state, dashed, round, stage] of [["requested", true, 1, "deciding"], ["accepted", false, 2, "pending"], ["started", false, 2, "active"]] as const) {
			const graph = layoutGoal(plan([rows[0]!, { ...rows[1]!, state: stage, round, starts: state === "accepted" ? 0 : 1 }], { returns: [{ from: 2, to: 2, state }] }), { width: 600, height: 700 });
			clear(graph);
			expect(wire(graph, "return-p2")).toMatchObject({ dashed, active: state === "started", label: { text: "R2" } });
		}
	});

	test("a standalone chat names implementing lanes as Frente and only verification as Checagem", () => {
		const graph = layoutGoal(plan([
			{ lane: 1, stage: "implement", title: "Implementar", state: "active" },
			{ lane: 1, stage: "verify", title: "Verificar", needs: [1] },
			{ lane: 2, stage: "verify", title: "Testar" },
		], { goal: "standalone", agents: [{ of: 1, id: "s1", name: "Worker" }] }), { width: 900, height: 900 });
		clear(graph);
		expect(graph.index.lanes.map(l => `${l.letter} ${l.name}`)).toEqual(["A Frente", "B Checagem"]);
		expect(graph.index.lanes.map(l => l.front.kind)).toEqual(["implementation", "check-only"]);
		expect(graph.index.lanes.every(l => l.front.issues === 0 && l.front.iids === undefined)).toBe(true);
		expect(graph.index.dependencies).toEqual([{ kind: "dependency", from: "p1", to: "p2" }]);
		expect(node(graph, "p1").agents.map(a => a.name)).toEqual(["Worker"]);
	});

	test("reviewers are named by what they review", () => {
		const review = plan([{ lane: 1, stage: "review" }, { lane: 2, stage: "review" }], { goal: "review-mr", labels: ["Fluxo"] });
		const covered = { ...review, cards: review.cards.map(c => c.id === "p2" && c.kind === "plan" ? { ...c, covers: ["security", "tests"] as const } : c) };
		expect(layoutGoal(covered, { width: 800 }).index.lanes.map(l => `${l.letter} ${l.name}`)).toEqual(["A Fluxo", "B Segurança +1"]);
	});

	test("the same plan always draws the same way, and a heartbeat moves nothing", () => {
		const snapshot = reference(), first = layoutGoal(snapshot, { width: 900, height: 900 });
		const second = layoutGoal({ ...snapshot, seq: 2, updatedAt: 20 }, { width: 900, height: 900 });
		expect(second.wires).toEqual(first.wires);
		expect(second.nodes).toEqual(first.nodes);
	});

	test("24 fronts with links between them stay readable at every width", () => {
		const links: [number, number][] = [[3, 9], [6, 9], [1, 5], [2, 20], [27, 33], [45, 70], [60, 57]];
		for (const width of [360, 700, 1100, 1900, 3840, 7680]) clear(layoutGoal(lanes(24, { returns: [{ from: "finalizer", to: 38 }, { from: 6, to: 5 }, { from: 72, to: 70 }] }, links.filter(([a, b]) => a < b)), { width, height: 900 }));
	});

	test("fronts that wait for each other swap sides without sharing a line", () => {
		const graph = layoutGoal(plan([
			{ lane: 1 }, { lane: 1, needs: [1, 4] }, { lane: 1, needs: [2] }, { lane: 2 }, { lane: 2, needs: [4, 1] }, { lane: 2, needs: [5] },
		]), { width: 760, height: 900 });
		clear(graph);
		expect(graph.wires.flatMap(w => w.hops).length).toBeGreaterThan(0);
	});

	test("random plans never tangle", () => {
		// Deterministic pseudo-random plans: any valid graph, not only the tidy ones.
		let seed = 7;
		const random = (n: number) => (seed = (seed * 48271) % 2147483647) % n;
		for (let round = 0; round < 400; round++) {
			const fronts = 1 + random(7), size = Math.max(fronts, 2 + random(16));
			const rows: Row[] = Array.from({ length: size }, (_, i) => ({
				lane: i < fronts ? i + 1 : 1 + random(fronts), stage: (["investigate", "implement", "verify"] as const)[random(3)]!,
				needs: i ? [...new Set(Array.from({ length: random(4) }, () => 1 + random(i)))] : [], title: "x".repeat(4 + random(60)),
			}));
			const target = 1 + random(size), later = Math.min(size, target + random(3));
			const returns = random(3) ? [{ from: random(2) ? "finalizer" as const : later, to: target }] : [];
			const width = 330 + random(1200);
			const graph = layoutGoal(plan(rows, { returns }), { width, height: 900 });
			try {
				clear(graph);
			} catch (error) {
				throw new Error(`plan ${round} at ${width}px: ${error instanceof Error ? error.message : error}\n${JSON.stringify({ rows: rows.map(r => ({ l: r.lane, s: r.stage, n: r.needs })), returns })}`);
			}
		}
	});
});
