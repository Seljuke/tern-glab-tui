/**
 * Who decides in a Swarm: a worker delivers, the judge advises, the lead decides.
 *
 * This reducer only records which attempt owns each stage and which results wait
 * for the lead. It never compares commits, hashes or file bytes: every branch is
 * an isolated checkout, so two agents never share a commit.
 */
import type { JudgeReason } from "./judge";
import { MAX_TRIES, type NodeStage, type ReviewArea } from "./types";

/** A stage already redone this often is settled by the lead, not sent back again. */
export const MAX_ROUNDS = 4;

export type GoalNode = {
	id: string;
	/** Opaque checkout this stage works on, not a worker name or a branch alias. */
	front: string;
	stage?: NodeStage;
	needs: readonly string[];
	/** How many things the stage must answer; only for display. */
	criteria: number;
};
export type GoalOperation = GoalNode & {
	status: "pending" | "running" | "deciding" | "accepted";
	attemptId?: string;
	/** Starts at 1. Only the lead opens another round. */
	round: number;
	/** Physical starts in this round, and in earlier ones. */
	tries: number;
	priorStarts: number;
	/** The lead kept this result against advice; reported at the end. */
	overruled?: true;
};
export type QuestionReason = JudgeReason
	| "judge-unavailable"
	| "criteria-unmet" | "worker-blocked" | "verification-failed" | "no-change" | "files-missing"
	| "no-result";
/** One result waiting for the lead. Only the lead sees it; no worker is told. */
export type Question = {
	id: string;
	attemptId: string;
	source: "judge" | "report" | "execution";
	reason: QuestionReason;
	areas?: readonly { area: ReviewArea; reason: JudgeReason }[];
};
export type GoalState = {
	phase: "running" | "cancelled" | "ended";
	revision: number;
	operations: ReadonlyMap<string, GoalOperation>;
	questions: readonly Question[];
};
type Attempt = { id: string; attemptId: string };
export type GoalEvent =
	| { kind: "plan"; nodes: readonly GoalNode[] }
	| ({ kind: "started" } & Attempt)
	| ({ kind: "approved" } & Attempt)
	| ({ kind: "stopped" } & Attempt)
	| { kind: "question"; question: Question }
	| { kind: "decide"; id: string; decision: "accept" | "redo" }
	| { kind: "cancel" }
	| { kind: "end" };
/** `reset` names stages whose current result no longer counts. */
export type GoalTransition = { state: GoalState; reset: readonly string[] };

export function initialGoal(): GoalState {
	return { phase: "running", revision: 0, operations: new Map(), questions: [] };
}

/** Called with a physical parent association, never with a name supplied by a task. */
export function canDispatchDescendant(state: GoalState, attemptId: string): boolean {
	if (state.phase !== "running" || !attemptId) return false;
	for (const op of state.operations.values()) if (op.attemptId === attemptId) return op.status === "running";
	return false;
}

function untouched(op: GoalOperation): boolean {
	return op.status === "pending" && !op.tries && !op.priorStarts;
}

function install(state: GoalState, nodes: readonly GoalNode[]): GoalState | undefined {
	const incoming = new Map(nodes.map(n => [n.id, n]));
	for (const op of state.operations.values()) {
		if (untouched(op)) continue;
		const next = incoming.get(op.id);
		if (!next || next.front !== op.front || next.stage !== op.stage || next.needs.length !== op.needs.length
			|| next.needs.some((d, i) => d !== op.needs[i])) return;
	}
	const operations = new Map<string, GoalOperation>();
	for (const n of nodes) {
		const prior = state.operations.get(n.id);
		operations.set(n.id, prior && !untouched(prior) ? prior
			: { ...n, status: "pending", round: prior?.round ?? 1, tries: 0, priorStarts: 0 });
	}
	return { ...state, operations, revision: state.revision + 1 };
}

/** Redoing a stage also withdraws everything that was built on its result. */
function reopen(state: GoalState, id: string): GoalTransition {
	const affected = new Set([id]);
	for (const source of affected) {
		for (const op of state.operations.values()) if (op.needs.includes(source)) affected.add(op.id);
	}
	const operations = new Map(state.operations);
	const reset: string[] = [];
	for (const key of affected) {
		const op = operations.get(key)!;
		if (key !== id && untouched(op)) continue;
		reset.push(key);
		operations.set(key, { ...op, status: "pending", round: op.round + 1, tries: 0, priorStarts: op.priorStarts + op.tries, overruled: undefined });
	}
	return { state: { ...state, operations, questions: state.questions.filter(q => !affected.has(q.id)) }, reset };
}

export function advanceGoal(state: GoalState, event: GoalEvent): GoalTransition {
	const unchanged: GoalTransition = { state, reset: [] };
	if (state.phase === "ended") return unchanged;
	if (event.kind === "end") return { state: { ...state, phase: "ended" }, reset: [] };
	if (state.phase === "cancelled") return unchanged;
	if (event.kind === "cancel") return { state: { ...state, phase: "cancelled" }, reset: [] };
	if (event.kind === "plan") {
		const next = install(state, event.nodes);
		return next ? { state: next, reset: [] } : unchanged;
	}
	const id = event.kind === "question" ? event.question.id : event.id;
	const op = state.operations.get(id);
	if (!op) return unchanged;
	const put = (next: GoalOperation, questions = state.questions): GoalTransition =>
		({ state: { ...state, operations: new Map(state.operations).set(id, next), questions }, reset: [] });
	if (event.kind === "decide") {
		if (event.decision === "redo") {
			return op.round < MAX_ROUNDS && (op.status === "deciding" || op.status === "accepted") ? reopen(state, id) : unchanged;
		}
		return op.status === "deciding"
			? put({ ...op, status: "accepted", overruled: true }, state.questions.filter(q => q.id !== id)) : unchanged;
	}
	if (event.kind === "started") {
		if (op.status !== "pending" || op.tries >= MAX_TRIES || !event.attemptId || event.attemptId === op.attemptId
			|| op.needs.some(need => state.operations.get(need)?.status !== "accepted")) return unchanged;
		return put({ ...op, status: "running", tries: op.tries + 1, attemptId: event.attemptId });
	}
	const attemptId = event.kind === "question" ? event.question.attemptId : event.attemptId;
	if (op.status !== "running" || op.attemptId !== attemptId) return unchanged;
	if (event.kind === "approved") return put({ ...op, status: "accepted" });
	// A worker that died is simply started again; the lead steps in when that keeps failing.
	if (event.kind === "stopped" && op.tries < MAX_TRIES) return put({ ...op, status: "pending" });
	const question: Question = event.kind === "question" ? event.question
		: { id, attemptId, source: "execution", reason: "no-result" };
	return put({ ...op, status: "deciding" }, [...state.questions, question]);
}
