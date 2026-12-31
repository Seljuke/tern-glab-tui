import { expect, test } from "bun:test";
import { advanceGoal, initialGoal, type GoalEvent, type GoalNode } from "./goal_supervisor";
import { parseGoalSnapshot, type GoalSpawnCard } from "./goal_snapshot";
import { applySpawnSignal, createSpawnTree, projectGoal, rememberPlan, rememberReopened, type GoalProjectionInput, type SpawnRef, type SpawnSignal } from "./goal_projection";

function fixture(count = 2) {
	const nodes: GoalNode[] = Array.from({ length: count }, (_, i) => ({
		id: `private-${i}`, front: `/tmp/secret/${i % 24}`, stage: "implement",
		needs: i < 24 ? [] : [`private-${i - 24}`], criteria: 1,
	}));
	const goal = advanceGoal(initialGoal(), { kind: "plan", nodes }).state;
	const tree = createSpawnTree();
	rememberPlan(tree, goal);
	const input: GoalProjectionInput = {
		tree, goal, finalize: "pending", updatedAt: 1000, kind: "deliver-issues",
		issues: { admitted: Math.min(count, 24), verifyOnly: 0 },
		nodes: nodes.map(({ id }, i) => ({ id, state: "pending", issues: [i % 24 + 1], title: `Stage ${i + 1}` })),
	};
	const advance = (event: GoalEvent) => {
		input.goal = advanceGoal(input.goal, event).state;
		rememberPlan(tree, input.goal);
	};
	const signal = (message: SpawnSignal) => applySpawnSignal(tree, message, input.updatedAt);
	function snapshot(seq = 1) {
		const value = projectGoal(input, seq);
		const json = JSON.stringify(value);
		expect(json).not.toMatch(/private|secret|session|childId|callId|attemptId/i);
		const bytes = new TextEncoder().encode(json);
		expect(bytes.byteLength).toBeLessThanOrEqual(196608);
		expect(parseGoalSnapshot(bytes)).toEqual(value);
		return value;
	}
	return { input, signal, snapshot, advance };
}
const ref = (parentSession: string, item = 0, attemptId = "a"): SpawnRef =>
	({ parentSession, childId: "Private.path.Worker", item, callId: "same-private-call", attemptId });
const root = (i: number) => ({ nodeId: `private-${i}`, round: 1, ordinal: 1 });

test("a result waits for the lead, then shows the redo, then only its history", () => {
	const { input, snapshot, advance } = fixture();
	const attempt = (kind: "started" | "approved", attemptId: string) => advance({ kind, id: "private-0", attemptId });
	const returned = () => snapshot().edges.find(e => e.kind === "return");
	attempt("started", "first");
	advance({ kind: "question", question: { id: "private-0", attemptId: "first", source: "judge", reason: "off-standard" } });
	expect(snapshot().cards.find(c => c.id === "p1")).toMatchObject({ state: "deciding", round: 1, title: "Stage 1" });
	expect(returned()).toMatchObject({ from: "p1", to: "p1", round: 2, state: "requested", notice: { next: "decide", judge: "rejected" } });
	expect(snapshot().summary.notice).toEqual({ card: "p1", reason: "off-standard", next: "decide", judge: "rejected" });
	advance({ kind: "decide", id: "private-0", decision: "redo" });
	expect(returned()).toMatchObject({ state: "accepted", notice: { next: "dispatch" } });
	attempt("started", "second");
	expect(returned()).toMatchObject({ state: "started" });
	expect(snapshot().summary.notice).toBeUndefined();
	attempt("approved", "second");
	expect(returned()).toBeUndefined();
	expect(snapshot().resolvedReturns).toEqual([{ card: "p1", round: 1, ordinal: 1, reason: "off-standard", judge: "rejected" }]);
	// Reopening an accepted stage at the end draws the return from the final review.
	const accepted = input.goal.operations.get("private-0")!;
	advance({ kind: "decide", id: "private-0", decision: "redo" });
	rememberReopened(input.tree, accepted);
	expect(returned()).toMatchObject({ from: "finalizer", round: 3, state: "accepted", notice: { reason: "lead-review" } });
});

test("a result the lead keeps stays marked, with the opinion it overruled", () => {
	const { snapshot, advance } = fixture();
	advance({ kind: "started", id: "private-1", attemptId: "only" });
	advance({ kind: "question", question: { id: "private-1", attemptId: "only", source: "report", reason: "criteria-unmet" } });
	advance({ kind: "decide", id: "private-1", decision: "accept" });
	const frame = snapshot();
	expect(frame.cards.find(c => c.id === "p2")).toMatchObject({ state: "accepted", kept: true });
	expect(frame.resolvedReturns).toEqual([{ card: "p2", round: 1, ordinal: 1, reason: "criteria-unmet", kept: true }]);
	expect(frame.edges.some(e => e.kind === "return")).toBe(false);
});

test("correlates_nested_signals_out_of_order_without_reviving_attempts", () => {
	const { input, signal, snapshot } = fixture();
	const a = ref("main"), b = ref("main", 1, "b");
	signal({ kind: "started", ref: ref("session-A1"), childSession: "session-A2" });
	signal({ kind: "started", ref: ref("session-A"), childSession: "session-A1" });
	signal({ kind: "started", ref: b, childSession: "session-B", root: root(1) });
	signal({ kind: "started", ref: a, childSession: "session-A", root: root(0) });
	signal({ kind: "started", ref: ref("session-A2"), childSession: "session-A3" });
	signal({ kind: "started", ref: ref("session-A2"), childSession: "session-A3" });
	signal({ kind: "failed", ref: ref("session-B", 0, "b") });
	signal({ kind: "started", ref: ref("session-B", 0, "b"), childSession: "session-late" });
	const live = snapshot();
	expect(live.summary.spawns).toMatchObject({ active: 5, total: 6, unlinked: 0, coverage: "complete" });
	expect(live.cards.find(c => c.id === "s5")).toMatchObject({ front: "f1", generation: 4 });
	expect(live.cards.find(c => c.id === "s6")).toMatchObject({ front: "f2", generation: 2, state: "failed" });
	expect(live.edges).toContainEqual({ kind: "child", from: "s2", to: "s1" });
	signal({ kind: "started", ref: ref("missing", 1, "foreign"), childSession: "orphan" });
	input.updatedAt += 10_000;
	expect(snapshot().summary.spawns).toMatchObject({ coverage: "partial", unlinked: 1 });
	signal({ kind: "supersede", ids: ["private-0"] });
	signal({ kind: "started", ref: a, childSession: "session-A", root: root(0) });
	const retired = snapshot();
	expect(retired.cards.find(c => c.id === "s5")).toMatchObject({ superseded: true, state: "stop-unconfirmed" });
	expect(retired.cards.find(c => c.id === "s3")).toMatchObject({ state: "active", front: "f2" });
	signal({ kind: "stopped", ref: ref("session-A2") });
	signal({ kind: "cancel" });
	signal({ kind: "started", ref: b, childSession: "session-B", root: root(1) });
	const stopped = snapshot();
	expect(stopped.summary.spawns).toMatchObject({ active: 0, stopUnconfirmed: 5 });
	expect(stopped.cards.find(c => c.id === "s5")).toMatchObject({ state: "stopped", superseded: true });
});

test("64 active descendants on two fronts survive 72 logical cards, unrelated history and disjoint overflow", () => {
	const { input, signal, snapshot } = fixture(72);
	input.capacity = { depth: 3, concurrency: 64 };
	for (let branch = 0; branch < 2; branch++) {
		const attemptId = `attempt-${branch}`;
		const session = `session-${branch}`;
		signal({ kind: "started", ref: ref("main", branch, attemptId), childSession: session, root: root(branch) });
		for (let i = 0; i < 80; i++) {
			const r = ref(session, i, attemptId);
			signal({ kind: "started", ref: r, childSession: `session-${branch}-${i}` });
			if (i < 48) signal({ kind: "succeeded", ref: r });
		}
	}
	const frame = snapshot();
	expect(frame.summary.spawns).toMatchObject({ total: 162, active: 66, unlinked: 0, coverage: "complete" });
	expect(frame.fronts).toHaveLength(24);
	const spawns = frame.cards.filter((c): c is GoalSpawnCard => c.kind === "spawn");
	expect(spawns).toHaveLength(128);
	for (const front of ["f1", "f2"]) {
		const shown = spawns.filter(s => s.front === front);
		const omitted = frame.summary.spawns.overflow.filter(({ at }) => frame.cards.some(c => c.id === at && c.front === front));
		expect(shown.length + omitted.reduce((n, o) => n + o.counts.total, 0)).toBe(81);
		expect(shown.filter(c => c.state === "active").length + omitted.reduce((n, o) => n + o.counts.active, 0)).toBe(33);
	}
	signal({ kind: "stopped", ref: ref("session-0", 60, "attempt-0") });
	input.capacity = { depth: 0, concurrency: 1 };
	const after = snapshot(2);
	expect(after.cards.map(c => c.id)).toEqual(frame.cards.map(c => c.id));
	expect(after.summary.spawns.active).toBe(65);
});

test("standalone chats project arbitrary tasks, agents and dependencies with zero issue data", () => {
	const nodes: GoalNode[] = [
		{ id: "private-a", front: "/tmp/secret/a", stage: "implement", needs: [], criteria: 2 },
		{ id: "private-b", front: "/tmp/secret/a", stage: "investigate", needs: ["private-a"], criteria: 1 },
		{ id: "private-c", front: "/tmp/secret/b", stage: "verify", needs: ["private-b"], criteria: 1 },
	];
	const planned = advanceGoal(initialGoal(), { kind: "plan", nodes }).state;
	const goal = advanceGoal(planned, { kind: "started", id: "private-a", attemptId: "a1" }).state;
	const tree = createSpawnTree();
	rememberPlan(tree, goal);
	const input: GoalProjectionInput = {
		tree, goal, kind: "standalone", finalize: "pending", updatedAt: 1000,
		issues: { admitted: 4, verifyOnly: 2, held: 1, existing: 1 }, verifyOnly: [1, 2], iid: 77,
		nodes: [
			{ id: "private-a", state: "active", issues: [1, 2], title: "  Implementar fluxo  ", front: "  Tarefas  " },
			{ id: "private-b", state: "pending", issues: [3], title: "Investigar causa", front: "Tarefas" },
			{ id: "private-c", state: "pending", issues: [4], title: "Verificar correção", front: "  Testes  " },
		],
	};
	applySpawnSignal(tree, {
		kind: "started",
		ref: { parentSession: "main", childId: "Private.path.Worker", item: 0, callId: "private-call", attemptId: "attempt-1" },
		root: { nodeId: "private-a", round: 1, ordinal: 1 }, childSession: "session-A",
	}, input.updatedAt);
	const value = projectGoal(input, 1);
	const json = JSON.stringify(value);
	expect(json).not.toMatch(/private|secret|session|childId|callId|attemptId/i);
	expect(parseGoalSnapshot(new TextEncoder().encode(json))).toEqual(value);
	expect(value.summary.goal).toBe("standalone");
	expect(value.summary.issues).toEqual({ admitted: 0, verifyOnly: 0 });
	expect(value.summary.iid).toBeUndefined();
	expect(value.fronts).toEqual([
		{ id: "f1", kind: "implementation", issues: 0, label: "Tarefas" },
		{ id: "f2", kind: "check-only", issues: 0, label: "Testes" },
	]);
	expect(value.cards).toContainEqual({
		kind: "plan", id: "p1", front: "f1", stage: "implement", state: "active", round: 1, starts: 1,
		title: "Implementar fluxo", criteria: { total: 2, verified: 0 },
	});
	expect(value.cards).toContainEqual({
		kind: "plan", id: "p2", front: "f1", stage: "investigate", state: "pending", round: 1, starts: 0,
		title: "Investigar causa", criteria: { total: 1, verified: 0 },
	});
	expect(value.cards).toContainEqual({
		kind: "plan", id: "p3", front: "f2", stage: "verify", state: "pending", round: 1, starts: 0,
		title: "Verificar correção", criteria: { total: 1, verified: 0 },
	});
	expect(value.cards).toContainEqual({
		kind: "spawn", id: "s1", state: "active", front: "f1", generation: 1, name: "Worker",
		role: "implement", attempt: { round: 1, ordinal: 1 },
	});
	expect(value.edges).toContainEqual({ kind: "dependency", from: "p1", to: "p2" });
	expect(value.edges).toContainEqual({ kind: "dependency", from: "p2", to: "p3" });
	expect(value.edges).toContainEqual({ kind: "child", from: "p1", to: "s1" });
});

test("late unconfirmed workers cannot borrow a same-file parent from a different attempt", () => {
	const { signal, input, snapshot } = fixture();
	signal({ kind: "started", ref: ref("main"), childSession: "session-A", root: root(0) });
	signal({ kind: "started", ref: ref("session-A", 0, "different"), childSession: "session-child" });
	signal({ kind: "queued", ref: ref("session-A", 1) });
	input.updatedAt += 60_000;
	const state = snapshot();
	expect(state.summary.spawns).toMatchObject({ coverage: "partial", unlinked: 1, queued: 0, stopUnconfirmed: 1 });
	expect(state.edges.some(e => e.to === "s2")).toBe(false);
});
