/** swarm_plan through the registered tool: real extension, real schema when supplied, real Git worktrees. */
import { expect, test } from "bun:test";
import { bootSwarm, criteria, git, groupWorkflow, makeGroupRepo, makeReviewRepo, reviewer, running, withRoot, type Swarm } from "./test_harness";
import { reviewAreas } from "./types";

const valid = (swarm: Swarm, nodes: unknown) => {
	const parse = swarm.tools.get("swarm_plan")!.parameters.safeParse;
	// Without the SDK's schema package there is no validator to exercise.
	return parse ? parse({ nodes }).success : undefined;
};
const group = (run: (swarm: Swarm, worktrees: () => string) => Promise<void>) => withRoot("plan", async root => {
	const { repo, issue } = makeGroupRepo(root);
	const swarm = bootSwarm(root, issue, { "swarm-issues": "7,8", "swarm-base": "upstream/dev" });
	await running(swarm, () => run(swarm, () => git(repo, "worktree", "list", "--porcelain")));
});

test("a refused plan creates no worktree and releases nobody; the corrected one does", () => group(async (swarm, worktrees) => {
	const before = worktrees();
	const nodes = [...groupWorkflow(7, "issue/7"), ...groupWorkflow(8)];
	const flat = nodes.filter(n => n.stage === "implement").map(n => ({ ...n, needs: [] }));
	for (const [plan, problem] of [
		[flat, /every branch needs investigate, implement and verify.*Missing:/],
		[nodes.map(n => ({ ...n, accept: [] })), /1–10 yes\/no criteria/],
		[nodes.slice(0, 3), /issue #8/],
	] as const) {
		const { content, details } = await swarm.plan(plan);
		expect(details.error).toMatch(problem);
		expect(content[0]!.text).toMatch(/^swarm_plan rejected: .*Fix it and call swarm_plan again\.$/s);
		expect(await swarm.reserve("Investigate7")).toMatchObject({ block: true, reason: expect.stringContaining("no plan yet") });
		expect(worktrees()).toBe(before);
	}
	const { content, details } = await swarm.plan(nodes);
	expect(content[0]!.text).toStartWith("swarm_plan accepted (6 stages). Call task now with name=<id> for: Investigate7, Investigate8.");
	expect(details.ready).toEqual(["Investigate7", "Investigate8"]);
	expect(await swarm.reserve("Investigate7")).toBeUndefined();
}));

test("plans sent at the same time are applied one after the other, never mixed", () => group(async swarm => {
	const other = [...groupWorkflow(7, "issue/7"), ...groupWorkflow(8)].map(n => ({ ...n, id: `${n.id}B`, needs: n.needs.map(id => `${id}B`) }));
	const [first, second] = await Promise.all([swarm.plan([...groupWorkflow(7, "issue/7"), ...groupWorkflow(8)]), swarm.plan(other)]);
	expect(first.details.ready).toEqual(["Investigate7", "Investigate8"]);
	expect(second.details.ready).toEqual(["Investigate7B", "Investigate8B"]);
	expect(await swarm.reserve("Investigate7")).toMatchObject({ block: true });
	expect(await swarm.reserve("Investigate7B")).toBeUndefined();
}));

test("the tool's own schema describes both kinds of plan", () => withRoot("schema", async root => {
	const { repo, base, head } = makeReviewRepo(root);
	const swarm = bootSwarm(root, repo, { "swarm-launch": `mr:101:${base}:${head}` });
	await running(swarm, async () => {
		if (valid(swarm, []) === undefined) return;
		expect(valid(swarm, [reviewer("Audit", reviewAreas)])).toBe(true);
		expect(valid(swarm, [...groupWorkflow(7), { id: "Check", title: "Check", ...criteria, standard: "Use the shared validator" }])).toBe(true);
		expect(valid(swarm, [reviewer("Audit", ["style"] as never)])).toBe(false);
		expect(valid(swarm, [{ id: "Check", title: "Check", stage: "deploy", ...criteria }])).toBe(false);
	});
}));
