import { describe, expect, test } from "bun:test";
import { branchPoints, finalizeSwarm, reviewPoints, type FinalizeInput } from "./finalize";

const input = (extra: Partial<FinalizeInput> = {}): FinalizeInput => ({
	mode: "multi", stages: [{ id: "Verify", status: "accepted" }], unreadable: [], points: [], kept: new Map(), ...extra,
});

describe("finalizeSwarm", () => {
	test("ready only when every stage is accepted, and it says what each unfinished one waits for", () => {
		expect(finalizeSwarm(input({ stages: [] }))).toMatchObject({ state: "pending", reasons: ["Call swarm_plan before swarm_finalize"] });
		expect(finalizeSwarm(input({ stages: [
			{ id: "Look", status: "accepted" }, { id: "Build", status: "deciding" }, { id: "Check", status: "running" }, { id: "Last", status: "pending" },
		] })).reasons).toEqual(["Build: waiting for your swarm_decide", "Check: still running", "Last: not finished; dispatch it with task"]);
		expect(finalizeSwarm(input())).toMatchObject({ state: "ready", label: "Pronto para integração humana" });
		expect(finalizeSwarm(input({ mode: "mr" }))).toMatchObject({ state: "ready", label: "Revisão concluída" });
	});

	test("an unreadable checkout is named, and points wait for the lead", () => {
		expect(finalizeSwarm(input({ unreadable: ["topic/8: its worktree is missing"] }))).toMatchObject({ state: "pending", reasons: ["topic/8: its worktree is missing"] });
		const points = [{ key: "a", text: "first" }, { key: "b", text: "second" }];
		expect(finalizeSwarm(input({ points, kept: new Map([["a", "known"]]) }))).toEqual({
			state: "pending", reasons: [], open: [points[1]!], kept: [{ text: "first", reason: "known" }], rejected: false,
		});
		// A kept point that no longer exists is not reported.
		expect(finalizeSwarm(input({ kept: new Map([["gone", "old"]]) }))).toMatchObject({ state: "ready", kept: [] });
	});
});

test("a review lists the changed files nobody read, once", () => {
	expect(reviewPoints(["a", "b"], new Set(["a", "b", "c"]))).toEqual([]);
	const points = reviewPoints(["z", "a", "read"], new Set(["read"]));
	expect(points).toHaveLength(1);
	expect(points[0]!.text).toContain('"a", "z"');
	expect(reviewPoints(["a", "z", "read"], new Set(["read"]))[0]!.key).toBe(points[0]!.key);
	const many = reviewPoints(Array.from({ length: 30 }, (_, i) => `file-${i}`), new Set());
	expect(many[0]!.text).toContain("and 18 more");
});

test("branch points come from content, conflicts and follow-ups, and keep their identity until the situation changes", () => {
	const conflicts = [{ path: "routes", branches: ["topic/8", "issue/7"] }];
	const measured = (tree: string) => branchPoints({
		merge: { kind: "conflicts", shared: ["routes"], conflicts },
		stale: [{ id: "Verify8", branch: "topic/8", tree, paths: ["routes"] }],
		followUps: [{ stage: "Implement7", id: "Import script" }],
	});
	const points = measured("t1");
	expect(points.map(p => p.text)).toEqual([
		'topic/8 changed after Verify8 checked it: "routes". Run Verify8 again with swarm_decide redo, or keep it and say why.',
		'topic/8 and issue/7 conflict in "routes" when merged. Send one back to adapt to the other, or keep it and state the merge order and the resolution.',
		'Implement7 left the follow-up "Import script" open. Resolve it or keep it in the report.',
	]);
	expect(measured("t1").map(p => p.key)).toEqual(points.map(p => p.key));
	expect(measured("t2")[0]!.key).not.toBe(points[0]!.key);
	expect(measured("t2")[1]!.key).toBe(points[1]!.key);
	expect(branchPoints({ merge: { kind: "clean", shared: ["routes"] }, stale: [], followUps: [] })).toEqual([]);
	expect(branchPoints({ merge: { kind: "unavailable" }, stale: [], followUps: [] })[0]!.text).toMatch(/could not run/);
});
