import { reviewAreas } from "./types.ts"; // Extension kept: Node also loads this module unbundled.

/** Draw-only wire format shared by the projector, server and browser. No runtime authority. */
export const GOAL_SNAPSHOT_MAX_BYTES = 192 * 1024;
export const GOAL_SNAPSHOT_MAX_ISSUES = 24;
export const GOAL_SNAPSHOT_MAX_PLAN_CARDS = 24;
export const GOAL_SNAPSHOT_MAX_MULTI_PLAN_CARDS = 72;
export const GOAL_SNAPSHOT_MAX_SPAWN_CARDS = 128;

type Scan = { fields: number };
type Codec<T> = (value: unknown, scan: Scan) => value is T;
type Decoded<C> = C extends Codec<infer T> ? T : never;
type Fields = Record<string, Codec<unknown>>;
type Row<F> = { readonly [K in keyof F]: Decoded<F[K]> };

function isObject(value: unknown): value is Record<string, unknown> {
	return value !== null && typeof value === "object" && !Array.isArray(value);
}

function row<R extends Fields, O extends Fields = Record<never, never>>(
	required: R, optional?: O,
): Codec<Row<R> & Partial<Row<O>>> {
	const requiredCount = Object.keys(required).length;
	return (value, scan): value is Row<R> & Partial<Row<O>> => {
		if (!isObject(value)) return false;
		const keys = Object.keys(value);
		let missing = requiredCount;
		for (const key of keys) {
			if (Object.hasOwn(required, key)) {
				if (!required[key]!(value[key], scan)) return false;
				missing--;
			} else if (!optional || !Object.hasOwn(optional, key) || !optional[key]!(value[key], scan)) {
				return false;
			}
		}
		scan.fields += keys.length;
		return missing === 0;
	};
}

function variant<S extends Fields>(tag: string, variants: S): Codec<Decoded<S[keyof S]>> {
	return (value, scan): value is Decoded<S[keyof S]> => {
		if (!isObject(value)) return false;
		const kind = value[tag];
		return typeof kind === "string" && Object.hasOwn(variants, kind) && variants[kind]!(value, scan);
	};
}

function oneOf<const T extends string | number | boolean>(...values: T[]): Codec<T> {
	const allowed = new Set<unknown>(values);
	return (value): value is T => allowed.has(value);
}

function list<T>(item: Codec<T>, max: number): Codec<readonly T[]> {
	return (value, scan): value is readonly T[] => {
		if (!Array.isArray(value) || value.length > max) return false;
		for (const entry of value) if (!item(entry, scan)) return false;
		return true;
	};
}

function integer(min: number, max = Number.MAX_SAFE_INTEGER): Codec<number> {
	return (value): value is number => typeof value === "number" && Number.isSafeInteger(value) && value >= min && value <= max;
}

/** Short plain labels written by the lead or by a worker. Drawn as text, never as markup. */
function text(max: number): Codec<string> {
	return (value): value is string => typeof value === "string" && value.length > 0 && value.length <= max
		&& !/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/u.test(value);
}

/** Allocate these ordinals independently of private IDs; never truncate or hash private labels into the wire. */
function alias<const P extends "f" | "p" | "s">(prefix: P): Codec<`${P}${number}`> {
	const pattern = new RegExp(`^${prefix}[1-9][0-9]{0,8}$`);
	return (value): value is `${P}${number}` => typeof value === "string" && pattern.test(value);
}

const count = integer(0);
const positive = integer(1);
const issueCount = integer(0, GOAL_SNAPSHOT_MAX_ISSUES);
const boolean: Codec<boolean> = (value): value is boolean => typeof value === "boolean";
const frontId = alias("f");
const planId = alias("p");
const spawnId = alias("s");
const cardId: Codec<GoalCardId> = (value, scan): value is GoalCardId => planId(value, scan) || spawnId(value, scan);
const overflowAnchor: Codec<GoalFrontId | GoalCardId | "unassigned"> = (value, scan): value is GoalFrontId | GoalCardId | "unassigned" =>
	value === "unassigned" || frontId(value, scan) || cardId(value, scan);

export type GoalFrontId = Decoded<typeof frontId>;
export type GoalPlanId = Decoded<typeof planId>;
export type GoalSpawnId = Decoded<typeof spawnId>;
export type GoalCardId = GoalPlanId | GoalSpawnId;

const depth: Codec<number | "unbounded"> = (value, scan): value is number | "unbounded" =>
	value === "unbounded" || count(value, scan);
const capacity = row({}, { depth, concurrency: count });
/** Omit unreported limits. Depth 0 disables descendants; concurrency 0 is unlimited per session. */
export type EffectiveCapacity = Decoded<typeof capacity>;

const role = oneOf("investigate", "implement", "verify", "review");
const stage: Codec<GoalRole | "step"> = (value, scan): value is GoalRole | "step" => value === "step" || role(value, scan);
const judged = ["gap", "unsupported", "incomplete", "off-standard", "defect", "judge-unavailable"] as const;
const reason = oneOf(
	...judged, "criteria-unmet", "worker-blocked", "verification-failed", "no-change", "files-missing", "no-result",
	"lead-review", "open-points",
);
/** The lead always has the next move: decide on a result, dispatch it again, or settle the final review. */
const action = oneOf("decide", "dispatch", "watch", "settle");
const area = oneOf(...reviewAreas);
const areas = list(area, reviewAreas.length);
const notice = row({ reason, next: action }, { card: planId, judge: oneOf("rejected"), areas });
const front = row({ id: frontId, kind: oneOf("implementation", "verify-only", "check-only", "review"), issues: issueCount },
	{ iids: list(positive, GOAL_SNAPSHOT_MAX_ISSUES), label: text(24) });
const planCard = row({
	kind: oneOf("plan"), id: planId, front: frontId, stage,
	state: oneOf("pending", "active", "checking", "deciding", "accepted", "failed", "cancelled"),
	round: positive, starts: count,
}, {
	title: text(160), retry: oneOf("requested", "started"), criteria: row({ total: positive, verified: count }), covers: areas,
	/** Kept by the lead against advice. */
	kept: oneOf(true),
});
const spawnCard = row({
	kind: oneOf("spawn"), id: spawnId,
	state: oneOf("queued", "active", "succeeded", "failed", "stopped", "stop-unconfirmed"),
}, {
	name: text(48), front: frontId, role, generation: positive, superseded: oneOf(true),
	attempt: row({ round: positive, ordinal: positive }),
});

export type GoalRole = Decoded<typeof role>;
export type GoalReason = Decoded<typeof reason>;
export type GoalAction = Decoded<typeof action>;
export type GoalArea = Decoded<typeof area>;
export type GoalNotice = Decoded<typeof notice>;
export type GoalFront = Decoded<typeof front>;
export type GoalPlanCard = Decoded<typeof planCard>;
export type GoalSpawnCard = Decoded<typeof spawnCard>;
export type GoalCard = GoalPlanCard | GoalSpawnCard;

const dependency = row({ kind: oneOf("dependency"), from: planId, to: planId });
const child = row({ kind: oneOf("child"), from: cardId, to: spawnId });
const finalizer = oneOf("finalizer");
const origin: Codec<GoalPlanId | "finalizer"> = (value, scan): value is GoalPlanId | "finalizer" => finalizer(value, scan) || planId(value, scan);
/** A result that came back: waiting for the lead, sent back by the lead, or being redone.
 * It leaves the stage where the problem was found, or the final review. */
const back = row({
	kind: oneOf("return"), from: origin, to: planId, round: positive, notice,
	state: oneOf("requested", "accepted", "started"),
});
const edge = variant("kind", { dependency, child, return: back });

export type GoalDependencyEdge = Decoded<typeof dependency>;
export type GoalChildEdge = Decoded<typeof child>;
export type GoalReturnEdge = Decoded<typeof back>;
export type GoalEdge = Decoded<typeof edge>;

// A settled return has no next action and is deliberately not an edge.
const resolvedReturn = row({ card: planId, round: positive, ordinal: positive, reason }, { judge: oneOf("rejected"), areas, kept: oneOf(true) });
export type GoalResolvedReturn = Decoded<typeof resolvedReturn>;

const spawnCountFields = { total: count, active: count, queued: count, stopUnconfirmed: count, unlinked: count };
const spawnCounts = row(spawnCountFields);
const overflow = row({ at: overflowAnchor, counts: spawnCounts });
const maxFronts = GOAL_SNAPSHOT_MAX_MULTI_PLAN_CARDS;
const maxCards = GOAL_SNAPSHOT_MAX_MULTI_PLAN_CARDS + GOAL_SNAPSHOT_MAX_SPAWN_CARDS;
const maxDependencies = GOAL_SNAPSHOT_MAX_MULTI_PLAN_CARDS * (GOAL_SNAPSHOT_MAX_MULTI_PLAN_CARDS - 1) / 2;
const spawnSummary = row({
	...spawnCountFields, coverage: oneOf("complete", "partial"), overflow: list(overflow, maxCards + maxFronts + 1),
});
const goal = oneOf("deliver-issues", "deliver-issue", "review-mr", "standalone");
const phase = oneOf("planning", "running", "cancelled", "ended");
const finalize = oneOf("pending", "ready", "blocked");
const issues = row({ admitted: issueCount, verifyOnly: issueCount }, { held: issueCount, existing: issueCount });
const summary = row({ goal, spawns: spawnSummary, issues }, { notice, iid: positive });
const snapshot = row({
	v: oneOf(1), seq: count, updatedAt: count, revision: count, phase, terminal: boolean, finalize,
	summary, fronts: list(front, maxFronts), cards: list(variant("kind", { plan: planCard, spawn: spawnCard }), maxCards),
	edges: list(edge, maxDependencies + GOAL_SNAPSHOT_MAX_SPAWN_CARDS + GOAL_SNAPSHOT_MAX_MULTI_PLAN_CARDS),
}, { capacity, resolvedReturns: list(resolvedReturn, GOAL_SNAPSHOT_MAX_MULTI_PLAN_CARDS) });

export type GoalSpawnCounts = Decoded<typeof spawnCounts>;
export type GoalSpawnOverflow = Decoded<typeof overflow>;
export type GoalSpawnSummary = Decoded<typeof spawnSummary>;
export type GoalKind = Decoded<typeof goal>;
export type GoalPhase = Decoded<typeof phase>;
export type GoalFinalize = Decoded<typeof finalize>;
export type GoalIssueCounts = Decoded<typeof issues>;
export type GoalSummary = Decoded<typeof summary>;
export type GoalSnapshotV1 = Decoded<typeof snapshot>;

function validNotice(value: Omit<GoalNotice, "next"> | undefined, cards: ReadonlyMap<GoalCardId, GoalCard>): boolean {
	if (!value) return true;
	// The judge only speaks about a stage, and only with its own reasons.
	if (value.judge && (!value.card || !(judged as readonly string[]).includes(value.reason))) return false;
	return value.card === undefined || cards.get(value.card)?.kind === "plan";
}

function validTopology(value: GoalSnapshotV1): boolean {
	const { issues, goal, spawns } = value.summary;
	const standalone = goal === "standalone";
	const multi = goal === "deliver-issues";
	const issueLimit = multi ? GOAL_SNAPSHOT_MAX_ISSUES : goal === "deliver-issue" ? 1 : 0;
	const planLimit = multi ? GOAL_SNAPSHOT_MAX_MULTI_PLAN_CARDS : GOAL_SNAPSHOT_MAX_PLAN_CARDS;
	if (standalone && value.summary.iid !== undefined) return false;
	if (issues.verifyOnly > issues.admitted || issues.admitted + (issues.held ?? 0) + (issues.existing ?? 0) > issueLimit) return false;
	if (value.phase === "ended" && !value.terminal) return false;
	if (value.terminal && value.phase !== "ended" && value.phase !== "cancelled") return false;
	if (value.finalize === "ready" && value.phase !== "running" && value.phase !== "ended") return false;

	const fronts = new Set<GoalFrontId>();
	let groupedIssues = 0;
	let groupedVerifyOnly = 0;
	for (const f of value.fronts) {
		if (fronts.has(f.id) || (standalone && ((f.kind !== "check-only" && f.kind !== "implementation") || f.iids !== undefined))) return false;
		fronts.add(f.id);
		groupedIssues += f.issues;
		if (f.kind === "verify-only") groupedVerifyOnly += f.issues;
	}
	if (groupedIssues > issues.admitted || groupedVerifyOnly > issues.verifyOnly) return false;
	const cards = new Map<GoalCardId, GoalCard>();
	let planCount = 0;
	const observed = { total: 0, active: 0, queued: 0, stopUnconfirmed: 0, unlinked: 0 };
	for (const card of value.cards) {
		if (cards.has(card.id) || (card.front !== undefined && !fronts.has(card.front))) return false;
		cards.set(card.id, card);
		if (card.kind === "plan") {
			if (++planCount > planLimit || (card.starts === 0 && (card.state === "active" || card.retry === "started"))) return false;
			if (card.criteria && card.criteria.verified > card.criteria.total) return false;
		} else {
			if (++observed.total > GOAL_SNAPSHOT_MAX_SPAWN_CARDS) return false;
			if (card.state === "active") observed.active++;
			else if (card.state === "queued") observed.queued++;
			else if (card.state === "stop-unconfirmed") observed.stopUnconfirmed++;
		}
	}
	if (standalone) {
		const allVerify = new Map<GoalFrontId, boolean>();
		for (const card of value.cards) if (card.kind === "plan") {
			const checkOnly = card.stage === "verify";
			const prior = allVerify.get(card.front);
			allVerify.set(card.front, prior === undefined ? checkOnly : prior && checkOnly);
		}
		for (const f of value.fronts) {
			const checkOnly = allVerify.get(f.id);
			if (checkOnly !== undefined && (f.kind === "check-only") !== checkOnly) return false;
		}
	}
	if (!validNotice(value.summary.notice, cards)) return false;
	const resolved = new Set<GoalPlanId>();
	for (const record of value.resolvedReturns ?? []) {
		const target = cards.get(record.card);
		if (target?.kind !== "plan" || resolved.has(record.card) || !validNotice(record, cards)
			|| (record.kept ? record.round > target.round : record.round >= target.round)) return false;
		resolved.add(record.card);
	}

	const incoming = new Map<GoalCardId, Set<GoalCardId>>();
	const returns = new Set<GoalPlanId>();
	for (const link of value.edges) {
		if (link.kind === "return") {
			const target = cards.get(link.to);
			if (target?.kind !== "plan" || returns.has(link.to) || !validNotice(link.notice, cards)
				|| (link.from !== "finalizer" && cards.get(link.from)?.kind !== "plan")) return false;
			if (link.state === "requested") {
				if (link.round !== target.round + 1 || target.state !== "deciding") return false;
			} else if (link.round > target.round || (link.state === "started") !== (target.starts > 0)) return false;
			returns.add(link.to);
			continue; // A return crosses rounds; it is not a prerequisite.
		}
		const from = cards.get(link.from);
		const to = cards.get(link.to);
		if (!from || !to) return false;
		const prior = incoming.get(to.id);
		if (link.kind === "dependency") {
			if (from.kind !== "plan" || to.kind !== "plan" || prior?.has(from.id)) return false;
		} else {
			if (to.kind !== "spawn" || prior || from.front !== to.front) return false;
			const generation = from.kind === "plan" ? 1 : from.generation === undefined ? undefined : from.generation + 1;
			if (to.generation !== generation || (to.attempt && (from.kind !== "plan" || to.attempt.round > from.round))) return false;
		}
		if (prior) prior.add(from.id);
		else incoming.set(to.id, new Set([from.id]));
	}

	const visits = new Map<GoalCardId, "visiting" | "done">();
	// Recursion is bounded by the plan and spawn detail caps, not runtime task depth.
	function visit(id: GoalCardId): boolean {
		const visited = visits.get(id);
		if (visited) return visited === "done";
		visits.set(id, "visiting");
		const parents = incoming.get(id);
		if (parents) for (const parent of parents) if (!visit(parent)) return false;
		visits.set(id, "done");
		return true;
	}

	for (const card of value.cards) {
		if (!visit(card.id)) return false;
		if (card.kind === "spawn" && !incoming.has(card.id)) {
			if (card.generation !== undefined || card.attempt !== undefined) return false;
			observed.unlinked++;
		}
	}

	const anchors = new Set<GoalSpawnOverflow["at"]>();
	const counters = ["total", "active", "queued", "stopUnconfirmed", "unlinked"] as const;
	for (const { at, counts } of spawns.overflow) {
		if (anchors.has(at) || counts.total === 0 || counts.unlinked > counts.total
			|| counts.active > counts.total || counts.queued > counts.total - counts.active
			|| counts.stopUnconfirmed > counts.total - counts.active - counts.queued) return false;
		if (at !== "unassigned") {
			if (at[0] === "f") {
				if (!fronts.has(at as GoalFrontId)) return false;
			} else if (!cards.has(at as GoalCardId) || counts.unlinked !== 0) return false;
		}
		anchors.add(at);
		for (const key of counters) observed[key] += counts[key];
	}

	return (observed.unlinked === 0 || spawns.coverage === "partial")
		&& counters.every(key => observed[key] === spawns[key]);
}

function hasExactFieldCount(json: string, remaining: number): boolean {
	// JSON.parse keeps only the last duplicate key. Every shadowed field adds
	// at least one extra colon outside string literals, even with escaped keys.
	let quoted = false;
	for (let i = 0; i < json.length; i++) {
		const code = json.charCodeAt(i);
		if (quoted) {
			if (code === 92) i++; // Skip the escaped character.
			else if (code === 34) quoted = false;
		} else if (code === 34) quoted = true;
		else if (code === 58 && --remaining < 0) return false;
	}
	return remaining === 0;
}

const utf8 = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true });

/** Decode one frame; rejects a bad frame in full without normalizing or filling gaps. */
export function parseGoalSnapshot(raw: Uint8Array): GoalSnapshotV1 | undefined {
	if (!raw.byteLength || raw.byteLength > GOAL_SNAPSHOT_MAX_BYTES) return;
	let json: string;
	let value: unknown;
	try {
		json = utf8.decode(raw);
		value = JSON.parse(json);
	} catch {
		return undefined;
	}
	const scan = { fields: 0 };
	if (snapshot(value, scan) && hasExactFieldCount(json, scan.fields) && validTopology(value)) return value;
	return undefined;
}
