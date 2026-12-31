/**
 * One lane per front, drawn as a transit map.
 *
 * Every line runs either down a column, along a channel between two rows, or in
 * a gutter between two lanes, and each run gets its own track. Lines therefore
 * never share ink or pass over a label; where two of them cross, one hops.
 */
import type {
	GoalCard, GoalFront, GoalPlanCard, GoalReturnEdge, GoalSnapshotV1, GoalSpawnCard,
} from "../logic/goal_snapshot";
import { areaNames } from "./state";

export type Point = { x: number; y: number };
/** A lane color, or the role of a line that belongs to no lane. */
export type Tone = number | "neutral" | "amber" | "muted";
export type Agent = { id: string; name: string; state: GoalSpawnCard["state"]; depth: number };
export type Placed = Point & {
	id: string; kind: "goal" | "stage" | "gate" | "final" | "human" | "lane"; width: number; height: number;
	/** Center of the emblem, relative to the box. */
	cx: number; cy: number; tone?: Tone; lines: number; agents: Agent[]; more: number;
};
export type Wire = {
	id: string; kind: "start" | "dependency" | "join" | "return" | "deliver"; tone: Tone; from: string; to: string;
	d: string; hops: string[]; arrows: string[]; dots: Point[]; points: Point[];
	active: boolean; dashed: boolean; label?: Point & { text: string; pill?: boolean };
};
export type Lane = { front: GoalFront; letter: string; name: string; tone: number; stages: GoalPlanCard[] };
export type GoalIndex = {
	cards: Map<string, GoalCard>; lanes: Lane[]; laneOf: Map<string, Lane>;
	agents: Map<string, GoalSpawnCard[]>; parent: Map<string, string>; returns: Map<string, GoalReturnEdge>;
	dependencies: { from: string; to: string }[]; hot: Set<string>;
};
export type GoalLayout = {
	width: number; height: number; bands: number; nodes: Placed[]; wires: Wire[]; index: GoalIndex;
	/** Height before any agent is listed, so the scale does not change as they come and go. */
	quiet: number;
};

const RING = 22, GATE = 29, GOAL = 32, FINAL = 31, HUMAN = 27;
const TEXT = 41, LINE = 19, SUBLINE = 17, AGENT = 18, MAX_AGENTS = 5;
const TRACK = 16, RAIL = 14, LANE_MIN = 186, LANE_MAX = 320, LABEL = 30, BEND = 18, HOP = 6, LOOP = 30, DELIVER = 50, MAX_AIR = 44;

function letterOf(i: number): string {
	return i < 26 ? String.fromCharCode(65 + i) : letterOf(Math.floor(i / 26) - 1) + letterOf(i % 26);
}

const kinds = { implementation: "Frente", "verify-only": "Verificação", "check-only": "Checagem", review: "Revisão" };
function laneName({ front, stages }: Pick<Lane, "front" | "stages">): string {
	if (front.label) return front.label;
	const { iids } = front;
	const covers = stages.flatMap(s => s.covers ?? []);
	if (covers.length) return areaNames[covers[0]!] + (covers.length > 1 ? ` +${covers.length - 1}` : "");
	if (!iids?.length) return kinds[front.kind];
	return iids.length > 3 ? `#${iids[0]} +${iids.length - 1}` : iids.map(n => `#${n}`).join(" ");
}

export function indexGoal(snapshot: GoalSnapshotV1): GoalIndex {
	const cards = new Map<string, GoalCard>(), parent = new Map<string, string>(), agents = new Map<string, GoalSpawnCard[]>();
	const returns = new Map<string, GoalReturnEdge>(), dependencies: GoalIndex["dependencies"] = [], hot = new Set<string>();
	for (const card of snapshot.cards) cards.set(card.id, card);
	for (const edge of snapshot.edges) {
		if (edge.kind === "dependency") dependencies.push(edge);
		else if (edge.kind === "return") returns.set(edge.to, edge);
		else parent.set(edge.to, edge.from);
	}
	const lanes: Lane[] = [], laneOf = new Map<string, Lane>(), byFront = new Map<string, Lane>();
	for (const front of snapshot.fronts) {
		const lane: Lane = { front, letter: letterOf(lanes.length), name: "", tone: lanes.length % 6, stages: [] };
		lanes.push(lane);
		byFront.set(front.id, lane);
	}
	for (const card of snapshot.cards) {
		if (card.kind === "plan") {
			const lane = byFront.get(card.front)!;
			lane.stages.push(card);
			laneOf.set(card.id, lane);
			if (card.state === "active" && card.starts > 0) hot.add(card.id);
			continue;
		}
		// Nested agents belong to the stage their first ancestor works on.
		let owner = parent.get(card.id);
		while (owner && cards.get(owner)?.kind === "spawn") owner = parent.get(owner);
		if (!owner) continue;
		if (!agents.has(owner)) agents.set(owner, []);
		agents.get(owner)!.push(card);
	}
	for (const lane of lanes) lane.name = laneName(lane);
	return { cards, lanes: lanes.filter(l => l.stages.length), laneOf, agents, parent, returns, dependencies, hot };
}

type Stage = {
	card: GoalPlanCard; lane: Lane; band: number; column: number; row: number; x: number; y: number; half: number;
	lines: number; agents: Agent[]; more: number; above: number; below: number;
};
/** Run along a channel until this column or gutter. A split run has an upper and a lower half. */
type Slot = { column: number } | { gutter: number };
type Hop = { channel: number; at: Slot; lower?: boolean };
type Line = {
	id: string; kind: Wire["kind"]; tone: Tone; net: string; from: string; to: string; source?: Stage; target?: Stage;
	hops: Hop[]; active: boolean; dashed: boolean;
};
type Plan = { stages: Map<string, Stage>; bands: { rows: number; first: number }[]; columns: number; channels: number };

/** Keep connected lanes next to each other; with many lanes the plan's own order is clearer. */
function arrange(index: GoalIndex): Lane[] {
	const { lanes, laneOf } = index;
	if (lanes.length < 3 || lanes.length > 7) return lanes;
	const links = index.dependencies.map(e => [lanes.indexOf(laneOf.get(e.from)!), lanes.indexOf(laneOf.get(e.to)!)] as const).filter(([a, b]) => a !== b);
	if (!links.length) return lanes;
	let best = Infinity, order = lanes.map((_, i) => i);
	const place: number[] = [], spot: number[] = [];
	function visit(cost: number) {
		if (cost >= best) return;
		const at = place.length;
		if (at === lanes.length) { best = cost; order = [...place]; return; }
		for (let i = 0; i < lanes.length; i++) {
			if (spot[i] !== undefined) continue;
			spot[i] = at;
			place.push(i);
			let added = 0;
			for (const [a, b] of links) if ((a === i && spot[b] !== undefined) || (b === i && spot[a] !== undefined)) added += Math.abs(spot[a]! - spot[b]!);
			visit(cost + added);
			place.pop();
			delete spot[i];
		}
	}
	visit(0);
	return order.map(i => lanes[i]!);
}

function place(index: GoalIndex, order: Lane[], columns: number): Plan {
	const stages = new Map<string, Stage>();
	const incoming = new Map<string, string[]>();
	for (const { from, to } of index.dependencies) incoming.set(to, [...incoming.get(to) ?? [], from]);
	for (const [i, lane] of order.entries()) for (const card of lane.stages) {
		stages.set(card.id, {
			card, lane, band: Math.floor(i / columns), column: i % columns, row: -1, x: 0, y: 0,
			half: card.stage === "verify" ? GATE : RING, lines: 1, agents: [], more: 0, above: 0, below: 0,
		});
	}
	const last = new Map<Lane, number>();
	const bands = Array.from({ length: Math.ceil(order.length / columns) }, () => ({ rows: 0, first: 0 }));
	function settle(stage: Stage) {
		if (stage.row >= 0) return;
		let row = 0;
		for (const id of incoming.get(stage.card.id) ?? []) {
			const before = stages.get(id)!;
			settle(before);
			if (before.band === stage.band) row = Math.max(row, before.row + 1);
		}
		stage.row = Math.max(row, (last.get(stage.lane) ?? -1) + 1);
		last.set(stage.lane, stage.row);
		const band = bands[stage.band]!;
		band.rows = Math.max(band.rows, stage.row + 1);
	}
	for (const card of index.cards.values()) if (card.kind === "plan") settle(stages.get(card.id)!);
	let channels = 0;
	for (const band of bands) { band.first = channels; channels += band.rows + 1; }
	return { stages, bands, columns, channels };
}

/** Channels are numbered from top to bottom; the one before a band's first row comes first. */
const under = (plan: Plan, s: Stage) => plan.bands[s.band]!.first + s.row + 1;
const over = (plan: Plan, s: Stage) => plan.bands[s.band]!.first + s.row;

function route(plan: Plan, s: Stage, t: Stage): Hop[] {
	const all = [...plan.stages.values()];
	const free = (column: number, a: number, b: number) => !all.some(o => o.band === s.band && o.column === column && o.row > a && o.row < b);
	const leave = under(plan, s), arrive = over(plan, t);
	if (s.band === t.band && t.row > s.row) {
		if (free(t.column, s.row, t.row)) return s.column === t.column ? [] : [{ channel: leave, at: { column: t.column } }];
		if (s.column !== t.column && free(s.column, s.row, Infinity)) return [{ channel: arrive, at: { column: t.column } }];
	}
	const gutter = t.column > s.column ? t.column : t.column < s.column ? t.column + 1 : t.column;
	return [{ channel: leave, at: { gutter } }, { channel: arrive, at: { column: t.column } }];
}

function connect(index: GoalIndex, plan: Plan): Line[] {
	const { stages, columns } = plan;
	const lines: Line[] = [];
	const awaited = new Set<string>(), opened = new Set<string>();
	for (const { from, to } of index.dependencies) { awaited.add(from); opened.add(to); }
	const all = [...stages.values()];
	const clearBelow = (s: Stage) => !all.some(o => o.column === s.column && (o.band > s.band || (o.band === s.band && o.row > s.row)));
	const firstOf = (s: Stage) => !all.some(o => o.lane === s.lane && o.row < s.row);
	for (const { from, to } of index.dependencies) {
		const source = stages.get(from)!, target = stages.get(to)!;
		// A line that opens a lane already wears that lane's color.
		const tone = firstOf(target) ? target.lane.tone : source.lane.tone;
		lines.push({
			id: `${from}-${to}`, kind: "dependency", tone, net: `${from}:${tone}`, from, to, source, target, hops: route(plan, source, target),
			active: source.card.state === "accepted" && index.hot.has(to), dashed: false,
		});
	}
	for (const t of all) {
		if (opened.has(t.card.id)) continue;
		const direct = t.band === 0 && firstOf(t);
		lines.push({
			id: `goal-${t.card.id}`, kind: "start", tone: direct ? t.lane.tone : "neutral", net: "goal", from: "goal", to: t.card.id, target: t,
			hops: direct ? [] : [{ channel: -1, at: { gutter: 0 } }, { channel: over(plan, t), at: { column: t.column } }],
			active: index.hot.has(t.card.id), dashed: false,
		});
	}
	for (const s of all) {
		if (awaited.has(s.card.id)) continue;
		const direct = clearBelow(s);
		lines.push({
			id: `${s.card.id}-final`, kind: "join", tone: direct ? s.lane.tone : "neutral", net: direct ? `${s.card.id}:join` : "join", from: s.card.id, to: "finalizer", source: s,
			hops: direct ? [] : [{ channel: under(plan, s), at: { gutter: columns } }], active: false, dashed: false,
		});
	}
	// A trunk that serves a single lane keeps the color of that lane.
	for (const net of ["goal", "join"]) {
		const shared = lines.filter(l => l.net === net && l.hops.length), of = new Set(shared.map(l => (l.source ?? l.target)!.lane));
		if (of.size === 1) for (const line of shared) line.tone = [...of][0]!.tone;
	}
	for (const back of index.returns.values()) {
		const target = stages.get(back.to);
		if (!target) continue;
		const source = back.from === "finalizer" ? undefined : stages.get(back.from);
		const common = {
			id: `return-${back.to}`, kind: "return" as const, tone: "amber" as const, net: `return-${back.to}`, from: back.from, to: back.to, target,
			active: back.state === "started", dashed: back.state === "requested",
		};
		if (!source) lines.push({ ...common, hops: [
			{ channel: plan.channels, at: { gutter: target.column < columns / 2 ? 0 : columns } }, { channel: over(plan, target), at: { column: target.column } },
		] });
		else if (source.lane === target.lane && source.row >= target.row) lines.push({ ...common, source, hops: [] });
		else lines.push({ ...common, source, hops: route(plan, source, target) });
	}
	return lines;
}

const busOf = (line: Line, lower?: boolean) => lower ? `${line.net}/lower` : line.net;
const loops = (line: Line) => line.kind === "return" && !!line.source && !line.hops.length;

/** Give every vertical run of a gutter its own track; longer runs stay outside. */
function gutterTracks(lines: Line[], channels: number) {
	const runs = new Map<string, { gutter: number; net: string; lo: number; hi: number; track: number }>();
	for (const line of lines) for (const [i, { channel, at }] of line.hops.entries()) {
		if (!("gutter" in at)) continue;
		const next = line.hops[i + 1]?.channel ?? channels;
		const key = `${at.gutter}|${line.net}`;
		const run = runs.get(key);
		const lo = Math.min(channel, next), hi = Math.max(channel, next);
		if (run) { run.lo = Math.min(run.lo, lo); run.hi = Math.max(run.hi, hi); }
		else runs.set(key, { gutter: at.gutter, net: line.net, lo, hi, track: 0 });
	}
	const count = new Map<number, number>();
	const placed: { gutter: number; lo: number; hi: number; track: number }[] = [];
	for (const run of [...runs.values()].sort((a, b) => (a.hi - a.lo) - (b.hi - b.lo) || a.net.localeCompare(b.net))) {
		while (placed.some(o => o.gutter === run.gutter && o.track === run.track && o.lo <= run.hi && o.hi >= run.lo)) run.track++;
		placed.push(run);
		count.set(run.gutter, Math.max(count.get(run.gutter) ?? 0, run.track + 1));
	}
	return { count, trackOf: (gutter: number, net: string) => runs.get(`${gutter}|${net}`)!.track };
}

type Bus = { net: string; lower: boolean; lo: number; hi: number; ups: number[]; downs: number[]; back: boolean; track: number };
/**
 * Order the runs of one channel: a line leaving a column stays above one that
 * enters the same column. Lines that swap columns can ask for the impossible;
 * the answer is then the net to split.
 */
function channelTracks(buses: Bus[]): number | string {
	const meets = (a: number[], b: number[]) => a.some(x => b.some(y => Math.abs(x - y) < 2));
	const above = (a: Bus, b: Bus) => a !== b && (a.net === b.net ? b.lower : meets(a.ups, b.downs));
	/** Not required, but a return reads better when it is the last to enter. */
	const rather = (a: Bus, b: Bus) => b.back && !a.back && meets(a.downs, b.downs);
	const waiting = new Set(buses), done: Bus[] = [];
	while (waiting.size) {
		const left = [...waiting];
		const ready = left.filter(b => !left.some(a => above(a, b)));
		if (!ready.length) {
			// Walk back until a run repeats: that one is part of the circle.
			const seen = new Set<Bus>();
			let bus = left[0]!;
			while (!seen.has(bus)) { seen.add(bus); bus = left.find(a => above(a, bus))!; }
			return bus.net;
		}
		const best = ready.filter(b => !left.some(a => rather(a, b)));
		const bus = (best.length ? best : ready).sort((a, b) => (a.hi - a.lo) - (b.hi - b.lo) || a.net.localeCompare(b.net))[0]!;
		waiting.delete(bus);
		for (const a of done) if (above(a, bus) || rather(a, bus)) bus.track = Math.max(bus.track, a.track + 1);
		while (done.some(a => a.track === bus.track && a.lo < bus.hi + BEND && a.hi > bus.lo - BEND)) bus.track++;
		done.push(bus);
	}
	return done.reduce((n, b) => Math.max(n, b.track + 1), 0);
}

const fromAbove = (hops: Hop[], i: number) => i === 0 || hops[i - 1]!.channel < hops[i]!.channel;
const toBelow = (hops: Hop[], i: number) => i === hops.length - 1 || hops[i + 1]!.channel > hops[i]!.channel;
/** Let a net change track inside a channel, with a step in the gutter next to the column it goes down to. */
function split(lines: Line[], channel: number, net: string) {
	const own = lines.filter(l => l.net === net);
	const position = (at: Slot) => "column" in at ? at.column : at.gutter - .5;
	let from = Infinity, to: number | undefined;
	for (const { hops, source } of own) for (const [i, hop] of hops.entries()) {
		if (hop.channel !== channel) continue;
		if (fromAbove(hops, i)) from = Math.min(from, i ? position(hops[i - 1]!.at) : source!.column);
		if (toBelow(hops, i) && "column" in hop.at) to ??= hop.at.column;
	}
	const step: Slot = { gutter: to! > from ? to! : to! + 1 };
	for (const line of own) line.hops = line.hops.flatMap((hop, i, hops) => {
		if (hop.channel !== channel) return [hop];
		const enters = !fromAbove(hops, i), leaves = toBelow(hops, i);
		return enters === leaves ? [{ ...hop, lower: leaves }] : [{ channel, at: step, lower: enters }, { ...hop, lower: leaves }];
	});
}

const same = (a: Point, b: Point) => Math.abs(a.x - b.x) < .5 && Math.abs(a.y - b.y) < .5;
function polyline(points: Point[]): Point[] {
	const out: Point[] = [];
	for (const p of points) {
		const a = out.at(-2), b = out.at(-1);
		if (b && same(b, p)) continue;
		if (a && b && ((a.x === b.x && b.x === p.x) || (a.y === b.y && b.y === p.y)) && (p.x - b.x) * (b.x - a.x) + (p.y - b.y) * (b.y - a.y) > 0) out.pop();
		out.push(p);
	}
	return out;
}

/** Where a line stops following one that was already drawn from the same start. */
function shared(drawn: Point[], points: Point[]): number {
	let total = 0;
	for (let i = 1; i < Math.min(drawn.length, points.length); i++) {
		const a = points[i - 1]!, b = points[i]!, c = drawn[i]!;
		if (!same(a, drawn[i - 1]!)) return total;
		const ux = Math.sign(b.x - a.x), uy = Math.sign(b.y - a.y);
		if (ux !== Math.sign(c.x - a.x) || uy !== Math.sign(c.y - a.y)) return total;
		const own = Math.abs(b.x - a.x) + Math.abs(b.y - a.y), other = Math.abs(c.x - a.x) + Math.abs(c.y - a.y);
		total += Math.min(own, other);
		if (Math.abs(own - other) >= .5) return total;
	}
	return total;
}

function cut(points: Point[], length: number): Point[] {
	let left = length;
	for (let i = 1; i < points.length; i++) {
		const a = points[i - 1]!, b = points[i]!, size = Math.abs(b.x - a.x) + Math.abs(b.y - a.y);
		if (left < size - .5) return [{ x: a.x + (b.x - a.x) * left / size, y: a.y + (b.y - a.y) * left / size }, ...points.slice(i)];
		left -= size;
	}
	return points.slice(-1);
}

function arrow(tip: Point, dx: number, dy: number): string {
	const back = { x: tip.x - dx * 11, y: tip.y - dy * 11 };
	return `M${tip.x} ${tip.y}L${back.x - dy * 5} ${back.y + dx * 5}L${back.x + dy * 5} ${back.y - dx * 5}Z`;
}

function draw(points: Point[], hops: Point[]): { d: string; arcs: string[] } {
	const arcs: string[] = [];
	const on = (a: Point, b: Point) => hops.filter(h => h.x === a.x && (h.y - a.y) * (h.y - b.y) < 0);
	let d = `M${points[0]!.x} ${points[0]!.y}`;
	for (let i = 1; i < points.length; i++) {
		const a = points[i - 1]!, b = points[i]!, c = points[i + 1];
		const size = Math.hypot(b.x - a.x, b.y - a.y), ux = (b.x - a.x) / size, uy = (b.y - a.y) / size;
		const over = ux === 0 ? on(a, b).sort((p, q) => (p.y - q.y) * uy) : [];
		for (const h of over) {
			const arc = `A${HOP} ${HOP} 0 0 ${uy > 0 ? 1 : 0} ${h.x} ${h.y + HOP * uy}`;
			d += `L${h.x} ${h.y - HOP * uy}${arc}`;
			arcs.push(`M${h.x} ${h.y - HOP * uy}${arc}`);
		}
		if (!c) { d += `L${b.x} ${b.y}`; break; }
		const next = Math.hypot(c.x - b.x, c.y - b.y);
		const near = [...over, ...b.x === c.x ? on(b, c) : []].map(h => Math.abs(h.y - b.y) - HOP);
		// A run with a single corner can give it all its length, less the arrowhead.
		const r = Math.min(BEND, i === 1 ? size : size / 2, i === points.length - 2 ? Math.max(next / 2, next - 14) : next / 2, ...near);
		d += `L${b.x - ux * r} ${b.y - uy * r}Q${b.x} ${b.y} ${b.x + (c.x - b.x) / next * r} ${b.y + (c.y - b.y) / next * r}`;
	}
	return { d, arcs };
}

/** What the agents of a stage are doing now. Finished stages stay quiet; their agents are in the details. */
function visibleAgents(index: GoalIndex, card: GoalPlanCard): { agents: Agent[]; more: number } {
	const live = (index.agents.get(card.id) ?? []).filter(a => !a.superseded && a.state !== "succeeded" && a.state !== "stopped");
	if (card.state !== "active" && card.state !== "checking" && card.state !== "deciding") return { agents: [], more: 0 };
	const shown = live.length > MAX_AGENTS ? live.slice(0, MAX_AGENTS - 1) : live;
	return {
		agents: shown.map(a => ({ id: a.id, name: a.name ?? "Agente", state: a.state, depth: Math.min(3, (a.generation ?? 1) - 1) })),
		more: live.length - shown.length,
	};
}

export type Measure = (text: string) => number;
const estimate: Measure = text => text.length * 7.7;
/** Only the first break matters: longer titles are clamped to two lines. */
function wrap(title: string, width: number, measure: Measure): number {
	return measure(title) > width ? 2 : 1;
}

export type Pane = { width: number; height?: number; measure?: Measure };

export function layoutGoal(snapshot: GoalSnapshotV1, pane: Pane, index = indexGoal(snapshot)): GoalLayout {
	const total = index.lanes.length;
	const order = arrange(index);
	for (let columns = Math.max(1, Math.min(total, Math.floor((pane.width - 20) / (LANE_MIN + 34)))); ; columns--) {
		// Spread the lanes evenly instead of leaving one alone in the last band.
		const even = Math.max(1, Math.ceil(total / Math.max(1, Math.ceil(total / columns))));
		const drawing = attempt(snapshot, index, order, Math.min(columns, even), pane);
		if (drawing) return drawing;
	}
}

function attempt(snapshot: GoalSnapshotV1, index: GoalIndex, order: Lane[], columns: number, pane: Pane): GoalLayout | undefined {
	const plan = place(index, order, columns);
	return trace(snapshot, index, order, plan, connect(index, plan), pane);
}

function trace(snapshot: GoalSnapshotV1, index: GoalIndex, order: Lane[], plan: Plan, lines: Line[], pane: Pane): GoalLayout | undefined {
	const { width: paneWidth, height: paneHeight = 0, measure = estimate } = pane, { columns } = plan;
	const stages = [...plan.stages.values()];
	const { count, trackOf } = gutterTracks(lines, plan.channels);

	// Loops of one lane nest beside its emblems.
	const depth = new Map<Line, number>(), loopDepth = new Map<number, number>();
	for (const line of lines.filter(loops).sort((a, b) => (a.source!.row - a.target!.row) - (b.source!.row - b.target!.row))) {
		const taken = [...depth].filter(([o]) => o.source!.lane === line.source!.lane && o.target!.row <= line.source!.row && o.source!.row >= line.target!.row);
		depth.set(line, taken.length);
		const { column } = line.source!;
		loopDepth.set(column, Math.max(loopDepth.get(column) ?? 0, taken.length + 1));
	}
	// Every lane keeps room for one loop, so nothing moves when a stage comes back.
	const loopRoom = (column: number) => column < columns ? Math.max(1, loopDepth.get(column) ?? 0) * LOOP : 0;
	const gutters = Array.from({ length: columns + 1 }, (_, g) => {
		const loop = loopRoom(g), runs = (count.get(g) ?? 0) * RAIL;
		return Math.max(g === 0 ? 14 : g === columns ? 16 : 26, 12 + runs + loop);
	});
	const spent = gutters.reduce((a, b) => a + b, 0);
	const room = Math.min(LANE_MAX, Math.floor((paneWidth - spent) / columns));
	if (room < LANE_MIN && columns > 1) return;
	const laneWidth = Math.max(LANE_MIN, room);
	const width = Math.max(paneWidth, spent + laneWidth * columns);
	const inset = Math.floor((width - spent - laneWidth * columns) / 2);
	const left: number[] = [];
	for (let c = 0, x = inset + gutters[0]!; c < columns; c++) { left.push(x); x += laneWidth + gutters[c + 1]!; }
	const columnX = left.map(x => x + GATE);
	function gutterX(g: number, net: string): number {
		const track = trackOf(g, net);
		// The outer rails grow outwards; inner gutters start right after the lane's text.
		if (g === 0) return left[0]! - loopRoom(0) - 10 - track * RAIL;
		return left[g - 1]! + laneWidth + 12 + track * RAIL;
	}
	const slotX = (at: Slot, net: string) => "column" in at ? columnX[at.column]! : gutterX(at.gutter, net);

	const textWidth = laneWidth - GATE - TEXT;
	const rows = plan.bands.map(b => Array.from({ length: b.rows }, () => ({ above: 0, below: 0, hang: 0 })));
	for (const s of stages) {
		s.x = columnX[s.column]!;
		s.lines = wrap(s.card.title ?? "", textWidth, measure);
		Object.assign(s, visibleAgents(index, s.card));
		const text = (s.lines * LINE + SUBLINE) / 2;
		const listed = s.agents.length ? (s.agents.length + Number(s.more > 0)) * AGENT + 4 : 0;
		s.above = Math.max(s.half, text);
		s.below = Math.max(s.half, text + listed);
		const row = rows[s.band]![s.row]!;
		row.above = Math.max(row.above, s.above);
		row.below = Math.max(row.below, s.half, text);
		row.hang = Math.max(row.hang, listed && text + listed);
	}

	const buses = Array.from({ length: plan.channels }, () => new Map<string, Bus>());
	for (const line of lines) {
		let x = line.source?.x ?? 0;
		for (const [i, { channel, at, lower }] of line.hops.entries()) {
			const to = slotX(at, line.net);
			if (channel >= 0 && channel < plan.channels) {
				const channelBuses = buses[channel]!, key = busOf(line, lower);
				let bus = channelBuses.get(key);
				if (!bus) channelBuses.set(key, bus = { net: line.net, lower: !!lower, lo: Infinity, hi: -Infinity, ups: [], downs: [], back: line.kind === "return", track: 0 });
				bus.lo = Math.min(bus.lo, x, to);
				bus.hi = Math.max(bus.hi, x, to);
				if (line.hops[i - 1]?.channel !== channel) (fromAbove(line.hops, i) ? bus.ups : bus.downs).push(x);
				if (line.hops[i + 1]?.channel !== channel) (toBelow(line.hops, i) ? bus.downs : bus.ups).push(to);
			}
			x = to;
		}
	}
	const needed: number[] = [];
	for (const [channel, runs] of buses.entries()) {
		const tracks = channelTracks([...runs.values()]);
		if (typeof tracks === "number") { needed.push(tracks); continue; }
		split(lines, channel, tracks);
		return trace(snapshot, index, order, plan, lines, pane);
	}

	// One column keeps the goal above it and its words beside it.
	const solo = columns === 1;
	const mid = solo ? columnX[0]! : columnX.slice(1).map((x, i) => (x + columnX[i]!) / 2)
		.reduce((best, x) => Math.abs(x - width / 2) < Math.abs(best - width / 2) ? x : best);
	const goal = { x: mid, y: 20 + GOAL };
	const channelY: number[] = [], labelY = new Map<Lane, number>();
	const openers = new Map<Lane, Stage>();
	for (const s of stages) if (!openers.has(s.lane) || s.row < openers.get(s.lane)!.row) openers.set(s.lane, s);
	/** Stack everything from the goal down, with this much extra air in every gap. Agents use that air first. */
	function stack(air: number, agents: boolean): number {
		let y = goal.y + GOAL + (solo ? 4 : 46);
		for (const [b, band] of plan.bands.entries()) for (let r = -1; r < band.rows; r++) {
			const channel = band.first + r + 1;
			const spread = r < 0 && !b ? air / 2 : air;
			const upper = rows[b]![r];
			const tracks = needed[channel]! ? (needed[channel]! - 1) * TRACK + 14 : 0;
			// Without a horizontal track, agents may also occupy the next row's top padding.
			const padding = tracks ? 0 : 14;
			const clear = Math.max(16 + spread / 2, agents && upper ? upper.hang - upper.below + 10 - padding : 0);
			channelY[channel] = y + clear;
			y += Math.max(clear, 16 + spread) + tracks;
			const opening = stages.filter(s => s.band === b && s.row === r + 1 && openers.get(s.lane) === s);
			if (opening.length) {
				for (const s of opening) labelY.set(s.lane, y);
				y += LABEL;
			}
			if (r + 1 === band.rows) break;
			const { above, below } = rows[b]![r + 1]!;
			y += 14 + above;
			for (const s of stages) if (s.band === b && s.row === r + 1) s.y = y;
			y += below;
		}
		return y;
	}
	const closingHeight = 12 + 22 + FINAL * 2 + DELIVER + HUMAN * 2 + 60 + TRACK * 2;
	const air = Math.max(0, Math.min(MAX_AIR, (paneHeight - stack(0, false) - closingHeight) / (plan.channels + 1)));
	const quiet = stack(air, false), y = stack(air, true);
	const trackY = (channel: number, bus: string) => channelY[channel]! + buses[channel]!.get(bus)!.track * TRACK;

	// The goal opens sideways, the farthest lane on the outer line; the lanes close the same way below.
	const starts = lines.filter(l => l.kind === "start");
	const joins = lines.filter(l => l.kind === "join");
	const sideOf = (line: Line, x: number) => Math.abs(x - mid) < 2 ? 0 : x < mid ? -1 : 1;
	const reach = (line: Line) => line.hops.length ? slotX(line.hops[0]!.at, line.net) : (line.target ?? line.source)!.x;
	function levels(group: Line[]): Map<string, { side: number; level: number; of: number }> {
		const nets = new Map<string, { side: number; x: number; ids: Line[] }>();
		for (const line of group) {
			const x = reach(line), key = line.hops.length ? line.net : line.id;
			if (!nets.has(key)) nets.set(key, { side: sideOf(line, x), x, ids: [] });
			nets.get(key)!.ids.push(line);
		}
		const result = new Map<string, { side: number; level: number; of: number }>();
		for (const side of [-1, 1]) {
			const ordered = [...nets.values()].filter(n => n.side === side).sort((a, b) => Math.abs(b.x - mid) - Math.abs(a.x - mid));
			for (const [level, n] of ordered.entries()) for (const line of n.ids) result.set(line.id, { side, level, of: ordered.length });
		}
		return result;
	}
	const opening = levels(starts), closing = levels(joins);
	// Wrap into another band rather than crowding the goal or leaving its circumference.
	const spacing = 13;
	for (const { of } of opening.values()) if ((of - 1) * spacing >= 2 * GOAL) return;
	const joinTop = y + 12;
	const deepest = Math.max(1, ...[...closing.values()].map(l => l.of));
	const final = { x: mid, y: joinTop + (solo && deepest === 1 ? 14 : deepest * TRACK) + 22 + air / 2 + FINAL };
	const single = joins.length === 1;

	type Drawn = { line: Line; points: Point[]; dots: Point[]; arrows: string[]; direct: boolean };
	const drawn: Drawn[] = [];
	for (const line of lines) {
		const { source: s, target: t } = line;
		const points: Point[] = [];
		if (loops(line)) {
			const x = left[s!.column]! - 16 - depth.get(line)! * LOOP;
			const off = s === t ? 16 : 0;
			const side = (e: Stage) => e.half === GATE ? e.half - off : Math.sqrt(e.half ** 2 - off ** 2);
			points.push({ x: s!.x - side(s!), y: s!.y + off }, { x, y: s!.y + off }, { x, y: t!.y - off }, { x: t!.x - side(t!) - 3, y: t!.y - off });
			drawn.push({ line, points, dots: [], arrows: [arrow(points.at(-1)!, 1, 0)], direct: true });
			continue;
		}
		let x: number;
		if (line.kind === "start") {
			const at = opening.get(line.id);
			const shift = at ? (at.level - (at.of - 1) / 2) * spacing : 0;
			const edge = Math.sqrt(GOAL ** 2 - shift ** 2);
			if (at) points.push({ x: goal.x + at.side * edge, y: goal.y + shift }, { x: reach(line), y: goal.y + shift });
			else points.push({ x: goal.x, y: goal.y + GOAL });
			x = reach(line);
		} else if (line.from === "finalizer") {
			const side = slotX(line.hops[0]!.at, line.net) < mid ? -1 : 1;
			x = slotX(line.hops[0]!.at, line.net);
			// Words sit to the right of the gate, so a line leaving that way passes below them.
			if (side < 0) points.push({ x: final.x - FINAL, y: final.y }, { x, y: final.y });
			else points.push({ x: final.x + FINAL / 2, y: final.y + FINAL / 2 }, { x: final.x + FINAL / 2 + 24, y: final.y + FINAL / 2 + 24 }, { x, y: final.y + FINAL / 2 + 24 });
		} else {
			points.push({ x: s!.x, y: s!.y + s!.half });
			x = s!.x;
		}
		for (const { channel, at, lower } of line.hops) {
			if (channel < 0 || channel >= plan.channels) continue;
			const cy = trackY(channel, busOf(line, lower));
			points.push({ x, y: cy });
			x = slotX(at, line.net);
			points.push({ x, y: cy });
		}
		if (line.kind === "join") {
			const at = closing.get(line.id);
			// Nearest lane first, so nobody crosses a neighbour on the way in.
			const level = at ? joinTop + (at.of - 1 - at.level) * TRACK + 8 : 0;
			if (at) points.push({ x, y: level }, { x: final.x, y: level });
			if (single || !at) points.push({ x: final.x, y: final.y - FINAL - 3 });
		} else points.push({ x: t!.x, y: t!.y - t!.half - 3 });
		drawn.push({ line, points: polyline(points), dots: [], arrows: [], direct: !line.hops.length });
	}

	// Several lines into one stage: the first one goes down to it, the others end on that line.
	const groups = (key: (d: Drawn) => string | undefined) => {
		const map = new Map<string, Drawn[]>();
		for (const d of drawn) {
			const k = loops(d.line) ? undefined : key(d);
			if (k === undefined) continue;
			if (!map.has(k)) map.set(k, []);
			map.get(k)!.push(d);
		}
		return map.values();
	};
	const entry = (d: Drawn) => d.points.at(-2)!.y;
	for (const group of groups(d => d.line.target?.card.id)) {
		const [owner, ...others] = group.sort((a, b) => Number(b.direct) - Number(a.direct) || entry(a) - entry(b));
		const tip = owner!.points.at(-1)!;
		owner!.arrows.push(arrow(tip, 0, 1));
		for (const d of others) {
			const end = d.points.at(-2)!, before = d.points.at(-3)!, dx = Math.sign(end.x - before.x);
			d.points.pop();
			d.dots.push(end);
			d.arrows.push(arrow({ x: end.x - dx * 5, y: end.y }, dx, 0));
		}
	}
	const closed = drawn.filter(d => d.line.kind === "join");
	const wires: Wire[] = [];
	if (single) closed[0]!.arrows.push(arrow(closed[0]!.points.at(-1)!, 0, 1));
	else {
		const tops: number[] = [];
		let straight = false;
		for (const d of closed) {
			const end = d.points.at(-1)!, before = d.points.at(-2)!, dx = Math.sign(end.x - before.x);
			if (!dx) { straight = true; d.arrows.push(arrow(end, 0, 1)); continue; }
			tops.push(end.y);
			d.dots.push(end);
			d.arrows.push(arrow({ x: end.x - dx * 5, y: end.y }, dx, 0));
		}
		if (tops.length && !straight) {
			const points = [{ x: final.x, y: Math.min(...tops) }, { x: final.x, y: final.y - FINAL - 3 }];
			const tones = new Set(closed.map(d => d.line.tone));
			wires.push({ id: "stem", kind: "join", tone: tones.size === 1 ? [...tones][0]! : "neutral", from: "stages", to: "finalizer", d: draw(points, []).d, hops: [], arrows: [arrow(points[1]!, 0, 1)], dots: [], points, active: false, dashed: false });
		}
	}
	// Trunks shared by many lanes on their way to the final review.
	const joined = closed.filter(d => d.line.net === "join" && d.line.hops.length)
		.sort((a, b) => a.line.hops[0]!.channel - b.line.hops[0]!.channel || a.points[0]!.x - b.points[0]!.x);
	for (const [i, d] of joined.entries()) {
		if (!i) continue;
		// The farthest line of a channel carries it to the rail; the first channel carries the rail down.
		const down = joined[i - 1]!.line.hops[0]!.channel === d.line.hops[0]!.channel;
		d.points = d.points.slice(0, down ? 2 : 3);
		const end = d.points.at(-1)!;
		d.dots = [end];
		d.arrows = [down ? arrow({ x: end.x, y: end.y - 5 }, 0, 1) : arrow({ x: end.x - 5, y: end.y }, 1, 0)];
	}
	// Several lines out of one place: draw the trunk once and branch from it.
	const reachOf = (d: Drawn) => d.points.reduce((n, p, i) => i ? n + Math.abs(p.x - d.points[i - 1]!.x) + Math.abs(p.y - d.points[i - 1]!.y) : 0, 0);
	for (const group of groups(d => d.line.source ? d.line.source.card.id : d.line.net === "goal" && d.line.hops.length ? "goal" : undefined)) {
		const trunk: Point[][] = [];
		for (const d of group.sort((a, b) => Number(b.direct) - Number(a.direct) || reachOf(b) - reachOf(a))) {
			const full = d.points;
			const follow = Math.max(0, ...trunk.map(t => shared(t, full)));
			trunk.push(full);
			if (follow < 1) continue;
			const own = cut(full, follow), at = cut(full, Math.max(0, follow - BEND));
			// Leave a horizontal run on a curve, and a column at a right angle.
			const curved = at.length > own.length && at[0]!.y === own[0]!.y && at[0]!.x !== own[0]!.x;
			d.points = polyline(curved ? at : own);
			d.dots.push(d.points[0]!);
		}
	}

	const flat: { y: number; lo: number; hi: number; d: Drawn }[] = [];
	for (const d of drawn) for (let i = 1; i < d.points.length; i++) {
		const a = d.points[i - 1]!, b = d.points[i]!;
		if (a.y === b.y) flat.push({ y: a.y, lo: Math.min(a.x, b.x), hi: Math.max(a.x, b.x), d });
	}
	for (const d of drawn) {
		const hops: Point[] = [];
		for (let i = 1; i < d.points.length; i++) {
			const a = d.points[i - 1]!, b = d.points[i]!;
			if (a.x !== b.x) continue;
			const lo = Math.min(a.y, b.y) + HOP + 2, hi = Math.max(a.y, b.y) - HOP - 2;
			for (const h of flat) if (h.d !== d && h.y > lo && h.y < hi && a.x > h.lo + 2 && a.x < h.hi - 2 && !hops.some(o => o.x === a.x && Math.abs(o.y - h.y) < HOP * 2)) hops.push({ x: a.x, y: h.y });
		}
		const { line } = d;
		// Long rails repeat their direction half way.
		for (let i = 1; i < d.points.length; i++) {
			const a = d.points[i - 1]!, b = d.points[i]!;
			const long = a.x === b.x && Math.abs(b.y - a.y) > 170 && (line.kind === "return" || line.hops.some(h => "gutter" in h.at));
			const at = (a.y + b.y) / 2;
			if (long && !hops.some(h => Math.abs(h.y - at) < 18)) d.arrows.push(arrow({ x: a.x, y: at + Math.sign(b.y - a.y) * 5 }, 0, Math.sign(b.y - a.y)));
		}
		const { d: path, arcs } = draw(d.points, hops);
		const back = line.kind === "return" ? index.returns.get(line.to) : undefined;
		let label: Wire["label"];
		if (back) {
			const text = `R${back.round}`;
			if (loops(line)) label = { x: d.points[1]!.x, y: (d.points[1]!.y + d.points[2]!.y) / 2, text, pill: true };
			else {
				const runs = d.points.slice(1).map((p, i) => ({ a: d.points[i]!, b: p })).filter(({ a, b }) => a.y === b.y);
				const { a, b } = line.from === "finalizer" ? runs[0]! : runs.reduce((m, r) => Math.abs(r.b.x - r.a.x) > Math.abs(m.b.x - m.a.x) ? r : m);
				const final = line.from === "finalizer";
				// Past the words of the final review, over the longer part of the line.
				label = { x: a.x + (b.x - a.x) * (final ? .62 : .5), y: a.y - 8, text: `${final && Math.abs(b.x - a.x) > 240 ? "Correção " : ""}${line.target!.lane.name} · ${text}` };
			}
		}
		wires.push({
			id: line.id, kind: line.kind, tone: line.tone, from: line.from, to: line.to, d: path, hops: arcs, arrows: d.arrows, dots: d.dots,
			points: d.points, active: line.active, dashed: line.dashed, ...(label && { label }),
		});
	}

	if (!stages.length) {
		// The lead is still writing the plan: only the way ahead is known.
		const points = [{ x: mid, y: goal.y + GOAL + 5 }, { x: mid, y: final.y - FINAL - 3 }];
		wires.push({ id: "plan", kind: "start", tone: "neutral", from: "goal", to: "finalizer", d: draw(points, []).d, hops: [], arrows: [arrow(points[1]!, 0, 1)], dots: [], points, active: false, dashed: true });
	}
	const human = { x: mid, y: final.y + FINAL + DELIVER + HUMAN };
	const deliver = [{ x: mid, y: final.y + FINAL + 5 }, { x: mid, y: human.y - HUMAN - 3 }];
	wires.push({
		id: "deliver", kind: "deliver", tone: "muted", from: "finalizer", to: "human", d: draw(deliver, []).d, hops: [], arrows: [arrow(deliver[1]!, 0, 1)], dots: [],
		points: deliver, active: snapshot.finalize === "ready", dashed: snapshot.finalize !== "ready",
		label: { x: mid < 110 ? mid + 102 : mid - 14, y: (deliver[0]!.y + deliver[1]!.y) / 2, text: snapshot.finalize === "ready" ? "Aprovado" : "Se aprovado" },
	});

	const box = (id: string, kind: Placed["kind"], at: Point, half: number, extra: Partial<Placed>): Placed => ({
		id, kind, x: at.x - half, y: at.y - half, width: half * 2, height: half * 2, cx: half, cy: half, lines: 1, agents: [], more: 0, ...extra,
	});
	const words = Math.min(mid, width - mid) - 8;
	const wide = Math.min(words, 150);
	const nodes: Placed[] = [
		solo ? box("goal", "goal", goal, GOAL, { width: width - mid + GOAL - 8 }) : box("goal", "goal", goal, GOAL, { x: goal.x - wide, width: wide * 2, cx: wide, height: GOAL * 2 + 48 }),
	];
	for (const lane of order) {
		const s = openers.get(lane)!;
		nodes.push({ id: lane.front.id, kind: "lane", x: s.x + TEXT, y: labelY.get(lane)!, width: textWidth, height: LABEL - 10, cx: 0, cy: 0, tone: lane.tone, lines: 1, agents: [], more: 0 });
		for (const card of lane.stages) {
			const stage = plan.stages.get(card.id)!;
			nodes.push({
				id: card.id, kind: stage.half === GATE ? "gate" : "stage", x: stage.x - stage.half, y: stage.y - stage.above, width: laneWidth - GATE + stage.half,
				height: stage.above + stage.below, cx: stage.half, cy: stage.above, tone: lane.tone, lines: stage.lines, agents: stage.agents, more: stage.more,
			});
		}
	}
	nodes.push(box("finalizer", "final", final, FINAL, { width: Math.min(width - mid + FINAL - 8, FINAL + TEXT + 190) }));
	nodes.push(solo ? box("human", "human", human, HUMAN, { width: width - mid + HUMAN - 8 }) : box("human", "human", human, HUMAN, { x: human.x - wide, width: wide * 2, cx: wide, height: HUMAN * 2 + 46 }));
	const height = human.y + HUMAN + 60;
	return { width, height, quiet: height - y + quiet, bands: plan.bands.length, nodes, wires, index };
}
