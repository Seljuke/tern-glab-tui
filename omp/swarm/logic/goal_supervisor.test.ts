import { expect, test } from "bun:test";
import {
	advanceGoal, canDispatchDescendant, initialGoal, MAX_ROUNDS,
	type GoalEvent, type GoalNode, type GoalState, type QuestionReason,
} from "./goal_supervisor";

const node = (id: string, front: string, needs: string[] = []): GoalNode => ({ id, front, needs, criteria: 1 });
const plan = [node("Look", "one"), node("Build", "one", ["Look"]), node("Check", "one", ["Build"]), node("Other", "two")];

function goal(nodes = plan) {
	let state: GoalState = initialGoal();
	let attempts = 0;
	const act = (event: GoalEvent) => {
		const next = advanceGoal(state, event);
		state = next.state;
		return next.reset;
	};
	act({ kind: "plan", nodes });
	const at = (id: string) => state.operations.get(id)!;
	return {
		act, at,
		get state() { return state; },
		start(id: string) {
			const attemptId = `${id}#${++attempts}`;
			act({ kind: "started", id, attemptId });
			return attemptId;
		},
		approve(id: string) { act({ kind: "approved", id, attemptId: this.start(id) }); },
		ask(id: string, reason: QuestionReason = "incomplete") {
			const attemptId = this.start(id);
			act({ kind: "question", question: { id, attemptId, source: "judge", reason } });
			return attemptId;
		},
		redo: (id: string) => act({ kind: "decide", id, decision: "redo" }),
		accept: (id: string) => act({ kind: "decide", id, decision: "accept" }),
		statuses: () => Object.fromEntries([...state.operations.values()].map(op => [op.id, op.status])),
	};
}

test("a stage starts only when what it needs was accepted, and only once at a time", () => {
	const g = goal();
	g.start("Build");
	expect(g.at("Build").status).toBe("pending");
	const first = g.start("Look");
	g.start("Look");
	expect(g.at("Look")).toMatchObject({ status: "running", attemptId: first, tries: 1, round: 1 });
	g.act({ kind: "approved", id: "Look", attemptId: "someone else" });
	expect(g.at("Look").status).toBe("running");
	g.act({ kind: "approved", id: "Look", attemptId: first });
	g.start("Build");
	expect(g.statuses()).toEqual({ Look: "accepted", Build: "running", Check: "pending", Other: "pending" });
});

test("an opinion waits for the lead and stops nothing else", () => {
	const g = goal();
	g.approve("Look");
	const attemptId = g.ask("Build", "off-standard");
	expect(g.state).toMatchObject({ phase: "running", questions: [{ id: "Build", attemptId, reason: "off-standard" }] });
	g.start("Check");
	expect(g.at("Check").status).toBe("pending");
	g.approve("Other");
	expect(g.at("Other").status).toBe("accepted");
	// A late opinion about the same attempt changes nothing.
	g.act({ kind: "approved", id: "Build", attemptId });
	expect(g.at("Build").status).toBe("deciding");
	g.accept("Build");
	expect(g.at("Build")).toMatchObject({ status: "accepted", overruled: true, round: 1 });
	expect(g.state.questions).toEqual([]);
	g.start("Check");
	expect(g.at("Check").status).toBe("running");
});

test("doing a stage again also withdraws what was built on it, and only that", () => {
	const g = goal();
	g.approve("Look");
	g.approve("Build");
	const checking = g.start("Check");
	g.approve("Other");
	expect(g.redo("Build")).toEqual(["Build", "Check"]);
	expect(g.at("Build")).toMatchObject({ status: "pending", round: 2, tries: 0, priorStarts: 1 });
	expect(g.at("Check")).toMatchObject({ status: "pending", round: 2 });
	expect(g.at("Look").status).toBe("accepted");
	expect(g.at("Other").status).toBe("accepted");
	expect(canDispatchDescendant(g.state, checking)).toBe(false);
	g.act({ kind: "approved", id: "Check", attemptId: checking });
	expect(g.at("Check").status).toBe("pending");
	g.approve("Build");
	expect(g.at("Build")).toMatchObject({ status: "accepted", round: 2, tries: 1 });
	expect(g.at("Build").overruled).toBeUndefined();
});

test("a stage that never started is not counted as another round", () => {
	const g = goal();
	g.ask("Look", "gap");
	expect(g.redo("Look")).toEqual(["Look"]);
	expect(g.at("Build")).toMatchObject({ status: "pending", round: 1 });
	expect(g.redo("Other")).toEqual([]);
	expect(g.accept("Other")).toEqual([]);
	expect(g.at("Other").status).toBe("pending");
});

test("rounds end: the last one can only be accepted", () => {
	const g = goal();
	for (let round = 1; round < MAX_ROUNDS; round++) {
		g.ask("Other", "gap");
		expect(g.redo("Other")).toEqual(["Other"]);
	}
	g.ask("Other", "gap");
	expect(g.at("Other").round).toBe(MAX_ROUNDS);
	expect(g.redo("Other")).toEqual([]);
	g.accept("Other");
	expect(g.at("Other").status).toBe("accepted");
});

test("a worker that dies is started again; the third death becomes a question", () => {
	const g = goal();
	for (let n = 1; n <= 3; n++) {
		expect(g.state.questions).toEqual([]);
		g.act({ kind: "stopped", id: "Other", attemptId: g.start("Other") });
	}
	expect(g.at("Other")).toMatchObject({ status: "deciding", tries: 3 });
	expect(g.state.questions).toMatchObject([{ id: "Other", source: "execution", reason: "no-result" }]);
	g.redo("Other");
	expect(g.at("Other")).toMatchObject({ status: "pending", tries: 0, priorStarts: 3 });
});

test("a new plan replaces only what did not start", () => {
	const g = goal();
	g.approve("Look");
	const before = g.state;
	for (const change of [plan.slice(1), plan.map(n => n.id === "Look" ? { ...n, front: "two" } : n), plan.map(n => n.id === "Look" ? { ...n, needs: ["Other"] } : n)]) {
		g.act({ kind: "plan", nodes: change });
		expect(g.state).toBe(before);
	}
	g.act({ kind: "plan", nodes: [plan[0]!, node("Rewrite", "one", ["Look"])] });
	expect(g.statuses()).toEqual({ Look: "accepted", Rewrite: "pending" });
	expect(g.state.revision).toBe(before.revision + 1);
});

test("nothing moves after the Swarm is cancelled or ended", () => {
	for (const kind of ["cancel", "end"] as const) {
		const g = goal();
		const attemptId = g.start("Look");
		expect(canDispatchDescendant(g.state, attemptId)).toBe(true);
		g.act({ kind });
		expect(canDispatchDescendant(g.state, attemptId)).toBe(false);
		g.act({ kind: "approved", id: "Look", attemptId });
		g.start("Other");
		expect(g.statuses()).toEqual({ Look: "running", Build: "pending", Check: "pending", Other: "pending" });
	}
	const g = goal();
	g.act({ kind: "cancel" });
	g.act({ kind: "end" });
	expect(g.state.phase).toBe("ended");
});
