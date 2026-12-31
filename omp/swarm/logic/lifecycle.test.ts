import { describe, expect, test } from "bun:test";
import { applyLifecycleEvent, type LifecycleState } from "./lifecycle";

const resolve = (id: string) => (id.startsWith("Build") ? "Build" : id === "Build" ? "Build" : undefined);

function baseState(over: Partial<LifecycleState["nodes"][0]> = {}): LifecycleState {
	return {
		ended: false,
		nodes: [
			{
				id: "Build",
				state: "pending",
				tries: 0,
				...over,
			},
		],
	};
}

describe("applyLifecycleEvent", () => {
	test("after ended ignores every event", () => {
		const s: LifecycleState = { ended: true, nodes: [{ id: "Build", state: "running", tries: 1, agentId: "Build-1" }] };
		const r = applyLifecycleEvent(s, { kind: "started", agentId: "Build-2", atMs: 100 }, resolve);
		expect(r.applied).toBe(false);
		if (!r.applied) expect(r.reason).toBe("ended");
	});

	test("started on done node is ignored", () => {
		const s = baseState({ state: "done", tries: 1, agentId: "Build-1" });
		const r = applyLifecycleEvent(s, { kind: "started", agentId: "Build-2", atMs: 50 }, resolve);
		expect(r.applied).toBe(false);
		if (!r.applied) expect(r.reason).toBe("already_done");
	});

	test("duplicate started for same agent changes nothing", () => {
		const s = baseState({ state: "running", tries: 1, agentId: "Build-1", startedAt: 10 });
		const r = applyLifecycleEvent(s, { kind: "started", agentId: "Build-1", atMs: 99 }, resolve);
		expect(r.applied).toBe(false);
		if (!r.applied) expect(r.reason).toBe("duplicate_started");
	});

	test("new started restarts startedAt and increments tries", () => {
		const s = baseState({
			state: "failed",
			tries: 1,
			agentId: "Build-1",
			seenAgentIds: ["Build-1"],
			startedAt: 10,
		});
		const r = applyLifecycleEvent(s, { kind: "started", agentId: "Build-2", atMs: 2000 }, resolve);
		expect(r.applied).toBe(true);
		if (r.applied) {
			expect(r.node.tries).toBe(2);
			expect(r.node.startedAt).toBe(2000);
			expect(r.node.agentId).toBe("Build-2");
			expect(r.node.state).toBe("running");
			expect(r.node.seenAgentIds).toEqual(["Build-1", "Build-2"]);
		}
	});

	test("late started of earlier agent id after try-2 failed does not revive", () => {
		const s = baseState({
			state: "failed",
			tries: 2,
			agentId: "Build-2",
			seenAgentIds: ["Build-1", "Build-2"],
			startedAt: 50,
		});
		const r = applyLifecycleEvent(s, { kind: "started", agentId: "Build-1", atMs: 99 }, resolve);
		expect(r.applied).toBe(false);
		if (!r.applied) expect(r.reason).toBe("duplicate_started");
	});

	test("progress from non-current agent is ignored", () => {
		const s = baseState({ state: "running", tries: 2, agentId: "Build-2" });
		const r = applyLifecycleEvent(
			s,
			{ kind: "progress", agentId: "Build-1", tokens: 99 },
			resolve,
		);
		expect(r.applied).toBe(false);
		if (!r.applied) expect(r.reason).toBe("not_current_agent");
	});

	test("finish from non-current agent is ignored", () => {
		const s = baseState({ state: "running", tries: 2, agentId: "Build-2" });
		const r = applyLifecycleEvent(
			s,
			{ kind: "finish", agentId: "Build-1", status: "completed", atMs: 9 },
			resolve,
		);
		expect(r.applied).toBe(false);
		if (!r.applied) expect(r.reason).toBe("not_current_agent");
	});

	test("progress from current agent updates tokens", () => {
		const s = baseState({ state: "running", tries: 1, agentId: "Build-1" });
		const r = applyLifecycleEvent(
			s,
			{ kind: "progress", agentId: "Build-1", tokens: 42, tool: "edit" },
			resolve,
		);
		expect(r.applied).toBe(true);
		if (r.applied) {
			expect(r.node.tokens).toBe(42);
			expect(r.node.tool).toBe("edit");
		}
	});
});
