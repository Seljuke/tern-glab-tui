import {
	GOAL_SNAPSHOT_MAX_SPAWN_CARDS,
	type EffectiveCapacity, type GoalCard, type GoalCardId, type GoalEdge, type GoalFinalize,
	type GoalFront, type GoalFrontId, type GoalIssueCounts, type GoalKind, type GoalNotice,
	type GoalPlanCard, type GoalPlanId, type GoalResolvedReturn, type GoalReturnEdge, type GoalSnapshotV1,
	type GoalSpawnCard, type GoalSpawnId, type GoalSpawnOverflow,
} from "./goal_snapshot";
import type { GoalOperation, GoalState } from "./goal_supervisor";
import { sanitizeText } from "./sanitize";
import { MAX_TRIES, type ReviewArea, type SwarmNodeState } from "./types";

export type SpawnRef = { parentSession: string; callId: string; item: number; childId: string; attemptId: string };
type Root = { nodeId: string; round: number; ordinal?: number };
type PhysicalSignal = {
	kind: "queued" | "started" | "succeeded" | "failed" | "stopped" | "stop-unconfirmed";
	ref: SpawnRef;
	root?: Root;
	childSession?: string;
	/** Only the adapter may attest a label that the real allocator replaced. */
	allocatedFrom?: string;
};
export type SpawnSignal = PhysicalSignal | { kind: "supersede"; ids: readonly string[] } | { kind: "cancel" } | { kind: "partial" };
type Observation = {
	id: GoalSpawnId;
	ref: SpawnRef;
	root?: Root;
	childSession?: string;
	state: GoalSpawnCard["state"];
	at: number;
};
type Return = { attemptId: string; round: number; ordinal: number; from: GoalPlanId | "finalizer"; notice: Omit<GoalNotice, "next"> };

/** One launch owns the indexes. No event log or wire value is read back for dispatch. */
export type SpawnTree = {
	rows: Map<string, Observation>;
	retired: Set<string>;
	plans: Map<string, GoalPlanId>;
	fronts: Map<string, GoalFrontId>;
	/** The open return of each stage, by stage id. */
	returns: Map<string, Return>;
	/** Last settled return of each stage; never becomes current guidance again. */
	resolvedReturns: Map<string, GoalResolvedReturn>;
	cancelled: boolean;
	partial: boolean;
};

export function createSpawnTree(): SpawnTree {
	return {
		rows: new Map(), retired: new Set(), plans: new Map(), fronts: new Map(), returns: new Map(),
		resolvedReturns: new Map(), cancelled: false, partial: false,
	};
}

/** Remember admission order, and follow each result that came back until the lead settles it. */
export function rememberPlan(tree: SpawnTree, goal: GoalState) {
	for (const op of goal.operations.values()) {
		if (!tree.fronts.has(op.front)) tree.fronts.set(op.front, `f${tree.fronts.size + 1}`);
		if (!tree.plans.has(op.id)) tree.plans.set(op.id, `p${tree.plans.size + 1}`);
	}
	for (const { id, attemptId, source, reason, areas } of goal.questions) {
		if (tree.returns.get(id)?.attemptId === attemptId) continue;
		const op = goal.operations.get(id)!;
		tree.returns.set(id, { attemptId, round: op.round + 1, ordinal: op.tries, from: tree.plans.get(id)!, notice: {
			reason, card: tree.plans.get(id), ...(source === "judge" && { judge: "rejected" }), ...(areas?.length && { areas: areas.map(a => a.area) }),
		} });
	}
	for (const [id, last] of tree.returns) {
		const op = goal.operations.get(id);
		if (op && op.status !== "accepted") continue;
		tree.returns.delete(id);
		if (!op) continue;
		const kept = op.overruled && op.attemptId === last.attemptId;
		const { reason, judge, areas } = last.notice;
		tree.resolvedReturns.set(id, {
			card: tree.plans.get(id)!, round: last.round - 1, ordinal: last.ordinal, reason,
			...(judge && { judge }), ...(areas && { areas }), ...(kept && { kept: true }),
		});
	}
}

/** The lead reopened an accepted stage, because of a problem found in a later one or in the final review. */
export function rememberReopened(tree: SpawnTree, before: GoalOperation, found?: string) {
	tree.returns.set(before.id, {
		attemptId: before.attemptId ?? "", round: before.round + 1, ordinal: Math.max(1, before.tries), from: (found && tree.plans.get(found)) || "finalizer",
		notice: (found && tree.returns.get(found)?.notice) || { reason: "lead-review", card: tree.plans.get(before.id) },
	});
	// The problem now belongs to the stage that will solve it.
	if (found) tree.returns.delete(found);
}

/** Apply a verified signal to the launch-owned index. Starts and stops are monotonic per slot. */
export function applySpawnSignal(tree: SpawnTree, signal: SpawnSignal, nowMs: number): SpawnTree {
	if (signal.kind === "partial") tree.partial = true;
	else if (signal.kind === "cancel") tree.cancelled = true;
	else if (signal.kind === "supersede") {
		for (const row of tree.rows.values()) {
			if (row.root && signal.ids.includes(row.root.nodeId)) tree.retired.add(row.ref.attemptId);
		}
	} else {
		const { ref, kind } = signal;
		const key = JSON.stringify([ref.parentSession, ref.callId, ref.item, ref.attemptId]);
		const prior = tree.rows.get(key);
		if (prior && prior.ref.childId !== ref.childId && !(prior.state === "queued" && signal.allocatedFrom === prior.ref.childId)) return tree;
		if (prior && prior.state !== "active" && prior.state !== "queued" && prior.state !== "stop-unconfirmed") return tree;
		if (kind === "queued" && prior) return tree;
		if (kind === "started" && prior && prior.state !== "queued") return tree;
		if ((kind === "started" || kind === "queued") && (tree.cancelled || tree.retired.has(ref.attemptId))) return tree;
		tree.rows.set(key, {
			id: prior?.id ?? `s${tree.rows.size + 1}`, ref, root: signal.root ?? prior?.root,
			childSession: kind === "started" ? signal.childSession : prior?.childSession,
			state: kind === "started" ? "active" : kind, at: nowMs,
		});
	}
	return tree;
}

export type GoalProjectionInput = {
	tree: SpawnTree;
	goal: GoalState;
	kind: GoalKind;
	issues: GoalIssueCounts;
	verifyOnly?: readonly number[];
	/** The one issue or merge request of this launch. */
	iid?: number;
	nodes: readonly {
		id: string; state: SwarmNodeState; title?: string; front?: string; issues?: readonly number[];
		covers?: readonly ReviewArea[]; approved?: ReadonlyMap<ReviewArea, unknown>;
	}[];
	finalize: GoalFinalize;
	finalNotice?: GoalNotice;
	capacity?: EffectiveCapacity;
	updatedAt: number;
	terminal?: boolean;
};

function planState(op: GoalOperation, runtime: SwarmNodeState | undefined, terminal: boolean): GoalPlanCard["state"] {
	if (op.status === "accepted") return "accepted";
	if (runtime === "aborted" || terminal) return "cancelled";
	if (op.status === "deciding") return "deciding";
	if (op.status === "pending") return op.tries ? "failed" : "pending";
	return runtime === "checking" ? "checking" : "active";
}

/** A nested agent is shown by its own name, without the path of its parents. */
function spawnName(childId: string): string {
	return sanitizeText(childId.slice(childId.lastIndexOf(".") + 1), 24);
}

function emptyCounts() {
	return { total: 0, active: 0, queued: 0, stopUnconfirmed: 0, unlinked: 0 };
}
type Counts = { total: number; active: number; queued: number; stopUnconfirmed: number; unlinked: number };
function count(counts: Counts, state: GoalSpawnCard["state"], unlinked: boolean) {
	counts.total++;
	if (state === "active") counts.active++;
	else if (state === "queued") counts.queued++;
	else if (state === "stop-unconfirmed") counts.stopUnconfirmed++;
	if (unlinked) counts.unlinked++;
}

/** Resolve in breadth-first order so even deep subtrees retain an actual parent or an honest overflow bucket. */
function appendPhysical(input: GoalProjectionInput, plans: Map<string, GoalPlanCard>, cards: GoalCard[], edges: GoalEdge[]) {
	const { tree, updatedAt } = input;
	const children = new Map<Observation, Observation[]>();
	const sessions = new Map<string, Map<string, Observation>>();
	const attempts = new Map<string, GoalPlanCard>();
	for (const row of tree.rows.values()) {
		if (row.childSession) {
			let branch = sessions.get(row.ref.attemptId);
			if (!branch) sessions.set(row.ref.attemptId, branch = new Map());
			branch.set(row.childSession, row);
		}
		const plan = row.root && plans.get(row.root.nodeId);
		if (plan) attempts.set(row.ref.attemptId, plan);
	}
	type Anchor = GoalSpawnOverflow["at"];
	type Work = { row: Observation; parent?: GoalCardId; generation?: number; anchor?: Anchor };
	const queue: Work[] = [];
	let partial = tree.partial;
	for (const row of tree.rows.values()) {
		const parent = !row.root && sessions.get(row.ref.attemptId)?.get(row.ref.parentSession);
		if (parent) {
			const group = children.get(parent);
			if (group) group.push(row);
			else children.set(parent, [row]);
		} else {
			const plan = row.root && plans.get(row.root.nodeId);
			// A parent can arrive later on another local session bus. Never guess it from a label.
			if (!plan && updatedAt - row.at < 1_500 && !tree.cancelled && !input.terminal) {
				partial = true;
				continue;
			}
			queue.push({ row, parent: plan?.id, generation: plan ? 1 : undefined });
		}
	}
	const counts = emptyCounts();
	const overflow = new Map<Anchor, Counts>();
	for (const { row, parent, generation, anchor } of queue) {
		const plan = attempts.get(row.ref.attemptId);
		const superseded = tree.retired.has(row.ref.attemptId);
		const uncertain = (row.state === "queued" && updatedAt - row.at >= 45_000)
			|| ((superseded || tree.cancelled || input.terminal) && (row.state === "active" || row.state === "queued"));
		const state = uncertain ? "stop-unconfirmed" : row.state;
		count(counts, state, !parent);
		let bucket = anchor;
		if (counts.total <= GOAL_SNAPSHOT_MAX_SPAWN_CARDS) {
			const name = spawnName(row.ref.childId);
			cards.push({
				id: row.id, kind: "spawn", state, front: plan?.front, generation, ...(name && { name }),
				...(row.root && plan && plan.stage !== "step" && { role: plan.stage }),
				...(row.root?.ordinal && plan && { attempt: { round: row.root.round, ordinal: row.root.ordinal } }),
				...(superseded && { superseded: true }),
			});
			if (parent) edges.push({ kind: "child", from: parent, to: row.id });
		} else {
			bucket ??= parent ?? plan?.front ?? "unassigned";
			let group = overflow.get(bucket);
			if (!group) overflow.set(bucket, group = emptyCounts());
			count(group, state, !parent);
		}
		const nested = children.get(row);
		if (nested) for (const child of nested) queue.push({ row: child, parent: row.id, generation: generation && generation + 1, anchor: bucket });
	}
	return {
		...counts, coverage: partial || counts.unlinked > 0 || counts.total !== tree.rows.size ? "partial" as const : "complete" as const,
		overflow: Array.from(overflow, ([at, counts]) => ({ at, counts })),
	};
}

/** Labels are short plain text from the lead; identity on the wire is always an ordinal. */
export function projectGoal(input: GoalProjectionInput, seq: number): GoalSnapshotV1 {
	const { tree, goal, kind, issues, capacity, finalize, updatedAt, iid } = input;
	const standalone = kind === "standalone";
	const issueCounts: GoalIssueCounts = standalone ? { admitted: 0, verifyOnly: 0 } : issues;
	const terminal = input.terminal === true || goal.phase === "ended";
	const phase = goal.phase === "running" && !goal.revision ? "planning" : goal.phase;
	const live = !terminal && phase !== "cancelled";
	const cards: GoalCard[] = [];
	const edges: GoalEdge[] = [];
	const fronts: GoalFront[] = [];
	const plans = new Map<string, GoalPlanCard>();
	const nodes = new Map(input.nodes.map(n => [n.id, n]));
	const groups = new Map<string, Set<number>>(), labels = new Map<string, string>();
	const checkOnlyFronts = new Map<string, boolean>();
	for (const [key, id] of tree.plans) {
		const op = goal.operations.get(key);
		if (!op) continue;
		const runtime = nodes.get(key);
		let group = groups.get(op.front);
		if (!group) groups.set(op.front, group = new Set());
		if (!standalone) for (const issue of runtime?.issues ?? []) group.add(issue);
		const label = sanitizeText(runtime?.front, 24);
		if (label && !labels.has(op.front)) labels.set(op.front, label);
		const state = planState(op, runtime?.state, !live);
		const title = sanitizeText(runtime?.title, 80);
		const stage = op.stage ?? (kind === "review-mr" ? "review" : "step");
		if (standalone) {
			const checkOnly = stage === "verify";
			const prior = checkOnlyFronts.get(op.front);
			checkOnlyFronts.set(op.front, prior === undefined ? checkOnly : prior && checkOnly);
		}
		const card: GoalPlanCard = {
			kind: "plan", id, front: tree.fronts.get(op.front)!, stage,
			state, round: op.round, starts: op.tries, ...(title && { title }),
			...(op.tries > 1 && op.status === "running" ? { retry: "started" } : op.tries && op.tries < MAX_TRIES && op.status === "pending" ? { retry: "requested" } : {}),
			...(op.criteria && { criteria: { total: op.criteria, verified: state === "accepted" ? op.criteria : Math.min(op.criteria, runtime?.approved?.size ?? 0) } }),
			...(runtime?.covers?.length && { covers: runtime.covers }), ...(op.overruled && { kept: true }),
		};
		plans.set(key, card);
		cards.push(card);
		for (const dep of op.needs) edges.push({ kind: "dependency", from: tree.plans.get(dep)!, to: id });
	}
	for (const [key, id] of tree.fronts) {
		const group = groups.get(key);
		if (!group) continue;
		const size = standalone ? 0 : kind === "deliver-issue" ? 1 : group.size;
		const verify = !standalone && size && input.verifyOnly?.some(issue => group.has(issue));
		const iids = standalone ? [] : [...group].sort((a, b) => a - b);
		fronts.push({
			id, issues: size,
			kind: standalone ? checkOnlyFronts.get(key) === true ? "check-only" : "implementation"
				: kind === "review-mr" ? "review" : verify ? "verify-only" : size ? "implementation" : "check-only",
			...(iids.length && { iids }), ...(labels.has(key) && { label: labels.get(key)! }),
		});
	}
	let notice: GoalNotice | undefined;
	const resolvedReturns: GoalResolvedReturn[] = [];
	for (const [key, record] of tree.resolvedReturns) if (plans.has(key)) resolvedReturns.push(record);
	if (live) for (const [key, last] of tree.returns) {
		const target = plans.get(key);
		if (!target) continue;
		const state = target.round < last.round ? "requested" : target.starts ? "started" : "accepted";
		const next = state === "requested" ? "decide" : state === "accepted" ? "dispatch" : "watch";
		const edge: GoalReturnEdge = {
			kind: "return", from: last.from, to: target.id, round: last.round, state, notice: { ...last.notice, next },
		};
		edges.push(edge);
		// What waits for the lead comes first; a stage already being redone is just progress.
		if (state === "requested" ? notice?.next !== "decide" : state === "accepted" && !notice) notice = edge.notice;
	}
	const spawns = appendPhysical(input, plans, cards, edges);
	return {
		v: 1, seq, updatedAt, revision: goal.revision, phase, terminal, finalize,
		summary: { goal: kind, issues: issueCounts, spawns, notice: notice ?? (live ? input.finalNotice : undefined), ...(iid && !standalone && { iid }) }, fronts, cards, edges,
		...(resolvedReturns.length > 0 && { resolvedReturns }), ...(capacity && { capacity }),
	};
}
