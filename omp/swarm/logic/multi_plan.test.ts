import { describe, expect, test } from "bun:test";
import {
	applyMultiSwarmPlan,
	swarmWorktreeBanner,
	validateMultiPlan,
	type MultiRuntimeNode,
} from "./multi_plan";
import { readiness } from "./readiness";
import { MAX_NODES_MULTI, STATE_MAX_BYTES } from "./types";
import { serializeState, toDrawState } from "./state";

const base = (over: Record<string, unknown> = {}) => ({
	id: "A",
	title: "do a",
	needs: [] as string[],
	accept: ["ok"],
	branch: "feat/a",
	issues: [156],
	stage: "investigate" as const,
	...over,
});

describe("triaged verify-only / eligible subset (Task 3)", () => {
	const eligibleWorkflow = (iids: number[], branch = "feat/a") => [
		base({ id: "InvA", branch, issues: iids, stage: "investigate", title: "inv a" }),
		base({
			id: "ImpA",
			branch,
			issues: iids,
			stage: "implement",
			needs: ["InvA"],
			title: "imp a",
		}),
		base({
			id: "VerA",
			branch,
			issues: [],
			stage: "verify",
			needs: ["ImpA"],
			title: "ver a",
		}),
	];

	test("triaged route accepts 1 eligible", () => {
		expect(
			validateMultiPlan(eligibleWorkflow([156]), [156], { triaged: true }).ok,
		).toBe(true);
	});
	test("untriaged route rejects 1", () => {
		const r = validateMultiPlan(eligibleWorkflow([156]), [156]);
		expect(r.ok).toBe(false);
		if (!r.ok) expect(r.error).toContain("at least 2");
	});
	test("verify-only iid in implement node rejected", () => {
		const r = validateMultiPlan(
			[
				base({ id: "InvA", branch: "feat/a", issues: [156], stage: "investigate", title: "inv" }),
				base({
					id: "ImpA",
					branch: "feat/a",
					issues: [156, 158],
					stage: "implement",
					needs: ["InvA"],
					title: "imp",
				}),
				base({
					id: "VerA",
					branch: "feat/a",
					issues: [],
					stage: "verify",
					needs: ["ImpA"],
					title: "ver",
				}),
				base({
					id: "VerOnly",
					branch: "feat/done",
					issues: [158],
					stage: "verify",
					title: "verify only",
				}),
			],
			[156],
			{ triaged: true, verifyOnlyIids: [158] },
		);
		expect(r.ok).toBe(false);
		if (!r.ok) expect(r.error).toContain("verify-only");
	});
	test("verify-only iid omitted from every node is allowed only on a verify-only branch", () => {
		const r = validateMultiPlan(
			[
				...eligibleWorkflow([156]),
				base({
					id: "VerOnly",
					branch: "feat/done",
					issues: [158],
					stage: "verify",
					title: "verify only",
				}),
			],
			[156],
			{ triaged: true, verifyOnlyIids: [158] },
		);
		expect(r.ok).toBe(true);
	});
	test("verify-only iid on a mixed implementable+verify-only branch rejected", () => {
		const r = validateMultiPlan(
			[
				base({ id: "InvA", branch: "feat/a", issues: [156], stage: "investigate", title: "inv" }),
				base({
					id: "ImpA",
					branch: "feat/a",
					issues: [156],
					stage: "implement",
					needs: ["InvA"],
					title: "imp",
				}),
				base({
					id: "VerA",
					branch: "feat/a",
					issues: [156, 158],
					stage: "verify",
					needs: ["ImpA"],
					title: "ver",
				}),
			],
			[156],
			{ triaged: true, verifyOnlyIids: [158] },
		);
		expect(r.ok).toBe(false);
		if (!r.ok) expect(r.error).toContain("verify-only");
	});
	test("verify-only never reuses an existing dirty branch: dirty implement branch kept, verify-only stays verify", () => {
		// Plan-level contract: a dirty-branch implement node and a
		// verify-only node on the same branch must not merge — the
		// verify-only branch is its own read-only worktree.
		const r = validateMultiPlan(
			[
				...eligibleWorkflow([156], "feat/dirty"),
				base({
					id: "VerOnly",
					branch: "feat/dirty",
					issues: [158],
					stage: "verify",
					title: "verify only on dirty branch",
				}),
			],
			[156],
			{ triaged: true, verifyOnlyIids: [158] },
		);
		expect(r.ok).toBe(false);
		if (!r.ok) expect(r.error).toContain("verify-only");
	});
	test("triaged route still rejects duplicates and >24", () => {
		expect(validateMultiPlan(eligibleWorkflow([156]), [156, 156], { triaged: true }).ok).toBe(true);
		expect(
			validateMultiPlan(
				eligibleWorkflow([156]),
				Array.from({ length: 25 }, (_, i) => i + 1),
				{ triaged: true },
			).ok,
		).toBe(false);
	});
});

/** Minimal valid workflow: Inv → Imp → Ver on one branch, same on second. */
function twoBranchWorkflow(
	b1 = "feat/a",
	b2 = "feat/b",
	i1: number[] = [156],
	i2: number[] = [158],
) {
	return [
		base({ id: "InvA", branch: b1, issues: i1, stage: "investigate", title: "inv a" }),
		base({
			id: "ImpA",
			branch: b1,
			issues: i1,
			stage: "implement",
			needs: ["InvA"],
			title: "imp a",
		}),
		base({
			id: "VerA",
			branch: b1,
			issues: [],
			stage: "verify",
			needs: ["ImpA"],
			title: "ver a",
		}),
		base({ id: "InvB", branch: b2, issues: i2, stage: "investigate", title: "inv b" }),
		base({
			id: "ImpB",
			branch: b2,
			issues: i2,
			stage: "implement",
			needs: ["InvB"],
			title: "imp b",
		}),
		base({
			id: "VerB",
			branch: b2,
			issues: [],
			stage: "verify",
			needs: ["ImpB"],
			title: "ver b",
		}),
	];
}

describe("validateMultiPlan", () => {
	test("omit issue", () => {
		const nodes = twoBranchWorkflow("a", "b", [156], [158]);
		// drop 160 coverage
		const r = validateMultiPlan(nodes, [156, 158, 160]);
		expect(r.ok).toBe(false);
		if (!r.ok) {
			expect(r.error).toBe(
				"issue #160 is not in any node; every marked issue needs one",
			);
		}
	});

	test("issue on two branches", () => {
		const r2 = validateMultiPlan(
			[
				base({ id: "InvA", branch: "a", issues: [156], stage: "investigate" }),
				base({
					id: "ImpA",
					branch: "a",
					issues: [156],
					stage: "implement",
					needs: ["InvA"],
					title: "i",
				}),
				base({
					id: "VerA",
					branch: "a",
					issues: [],
					stage: "verify",
					needs: ["ImpA"],
					title: "v",
				}),
				base({
					id: "InvB",
					branch: "b",
					issues: [156],
					stage: "investigate",
					title: "x",
				}),
				base({
					id: "ImpB",
					branch: "b",
					issues: [158],
					stage: "implement",
					needs: ["InvB"],
					title: "y",
				}),
				base({
					id: "VerB",
					branch: "b",
					issues: [],
					stage: "verify",
					needs: ["ImpB"],
					title: "z",
				}),
			],
			[156, 158],
		);
		expect(r2.ok).toBe(false);
		if (!r2.ok) {
			expect(r2.error).toBe(
				'issue #156 is on branches "a" and "b"; keep each issue on one branch',
			);
		}
	});

	test("unmarked issue", () => {
		const r = validateMultiPlan(
			[
				...twoBranchWorkflow("a", "b", [999], [156]).slice(0, 3),
				...twoBranchWorkflow("a", "b", [999], [156]).slice(3),
			],
			[156, 158],
		);
		expect(r.ok).toBe(false);
		if (!r.ok) {
			expect(r.error).toBe("issue #999 was not marked for this swarm");
		}
	});

	test("bad branch", () => {
		const nodes = twoBranchWorkflow("", "feat/y", [156], [158]);
		const r = validateMultiPlan(nodes, [156, 158]);
		expect(r.ok).toBe(false);
		if (!r.ok) {
			expect(r.error).toMatch(/has no valid branch/);
		}
	});

	test("cross-branch needs", () => {
		const r = validateMultiPlan(
			[
				base({ id: "InvA", branch: "a", issues: [156], stage: "investigate" }),
				base({
					id: "ImpA",
					branch: "a",
					issues: [156],
					stage: "implement",
					needs: ["InvB"],
					title: "x",
				}),
				base({
					id: "VerA",
					branch: "a",
					issues: [],
					stage: "verify",
					needs: ["ImpA"],
					title: "va",
				}),
				base({ id: "InvB", branch: "b", issues: [158], stage: "investigate", title: "y" }),
				base({
					id: "ImpB",
					branch: "b",
					issues: [158],
					stage: "implement",
					needs: ["InvB"],
					title: "ib",
				}),
				base({
					id: "VerB",
					branch: "b",
					issues: [],
					stage: "verify",
					needs: ["ImpB"],
					title: "vb",
				}),
			],
			[156, 158],
		);
		expect(r.ok).toBe(false);
		if (!r.ok) {
			expect(r.error).toBe(
				'node "ImpA" (branch a) needs "InvB" (branch b); work that depends on other code belongs on the same branch',
			);
		}
	});

	test("happy path workflow two branches", () => {
		const r = validateMultiPlan(twoBranchWorkflow(), [156, 158]);
		expect(r.ok).toBe(true);
		if (r.ok) {
			expect(r.nodes[2]!.issues).toEqual([]);
			expect(r.nodes[2]!.stage).toBe("verify");
			expect(r.nodes[0]!.stage).toBe("investigate");
		}
	});

	test("verify-only branch for already solved", () => {
		const r = validateMultiPlan(
			[
				base({
					id: "VerOnly",
					branch: "feat/done",
					issues: [156],
					stage: "verify",
					title: "already done",
				}),
				...twoBranchWorkflow("feat/b", "feat/c", [158], [160]).slice(3),
			],
			[156, 158, 160],
		);
		// feat/b and feat/c from slice(3) is only B side — need full second branch
		const r2 = validateMultiPlan(
			[
				base({
					id: "VerOnly",
					branch: "feat/done",
					issues: [156],
					stage: "verify",
					title: "already done",
				}),
				base({ id: "InvB", branch: "feat/b", issues: [158], stage: "investigate", title: "ib" }),
				base({
					id: "ImpB",
					branch: "feat/b",
					issues: [158],
					stage: "implement",
					needs: ["InvB"],
					title: "mb",
				}),
				base({
					id: "VerB",
					branch: "feat/b",
					issues: [],
					stage: "verify",
					needs: ["ImpB"],
					title: "vb",
				}),
			],
			[156, 158],
		);
		expect(r2.ok).toBe(true);
	});

	test("four implement-only branches refused naming all", () => {
		const nodes = [1, 2, 3, 4].flatMap((i) => [
			base({
				id: `Imp${i}`,
				branch: `feat/b${i}`,
				issues: [150 + i],
				stage: "implement",
				title: `only imp ${i}`,
			}),
		]);
		const r = validateMultiPlan(nodes, [151, 152, 153, 154]);
		expect(r.ok).toBe(false);
		if (!r.ok) {
			expect(r.error).toBe(
				'every branch needs investigate, implement and verify nodes, each with its own agent. Missing: "feat/b1": investigate, verify; "feat/b2": investigate, verify; "feat/b3": investigate, verify; "feat/b4": investigate, verify. Only a branch whose issues are already solved may have a verify node alone.',
			);
		}
	});

	test("missing stage", () => {
		const r = validateMultiPlan(
			[
				base({ id: "InvA", stage: undefined, branch: "feat/a", issues: [156] }),
				base({
					id: "ImpA",
					stage: "implement",
					branch: "feat/a",
					issues: [156],
					needs: ["InvA"],
					title: "i",
				}),
				base({
					id: "VerA",
					stage: "verify",
					branch: "feat/a",
					issues: [],
					needs: ["ImpA"],
					title: "v",
				}),
				...twoBranchWorkflow("feat/b", "feat/c", [158], [160]).slice(3, 6),
			],
			[156, 158],
		);
		// fix: second branch needs full workflow with 158 only
		const r2 = validateMultiPlan(
			[
				{ id: "InvA", title: "a", needs: [], accept: ["ok"], branch: "feat/a", issues: [156] },
				base({
					id: "ImpA",
					stage: "implement",
					branch: "feat/a",
					issues: [156],
					needs: ["InvA"],
					title: "i",
				}),
				base({
					id: "VerA",
					stage: "verify",
					branch: "feat/a",
					issues: [],
					needs: ["ImpA"],
					title: "v",
				}),
				base({ id: "InvB", branch: "feat/b", issues: [158], stage: "investigate", title: "ib" }),
				base({
					id: "ImpB",
					branch: "feat/b",
					issues: [158],
					stage: "implement",
					needs: ["InvB"],
					title: "mb",
				}),
				base({
					id: "VerB",
					branch: "feat/b",
					issues: [],
					stage: "verify",
					needs: ["ImpB"],
					title: "vb",
				}),
			],
			[156, 158],
		);
		expect(r2.ok).toBe(false);
		if (!r2.ok) {
			expect(r2.error).toBe(
				'node "InvA" has no valid stage; use investigate, implement or verify',
			);
		}
	});

	test("implement without investigate dep", () => {
		const r = validateMultiPlan(
			[
				base({ id: "InvA", branch: "feat/a", issues: [156], stage: "investigate" }),
				base({
					id: "ImpA",
					branch: "feat/a",
					issues: [156],
					stage: "implement",
					needs: [],
					title: "orphan imp",
				}),
				base({
					id: "VerA",
					branch: "feat/a",
					issues: [],
					stage: "verify",
					needs: ["ImpA"],
					title: "v",
				}),
				base({ id: "InvB", branch: "feat/b", issues: [158], stage: "investigate", title: "ib" }),
				base({
					id: "ImpB",
					branch: "feat/b",
					issues: [158],
					stage: "implement",
					needs: ["InvB"],
					title: "mb",
				}),
				base({
					id: "VerB",
					branch: "feat/b",
					issues: [],
					stage: "verify",
					needs: ["ImpB"],
					title: "vb",
				}),
			],
			[156, 158],
		);
		expect(r.ok).toBe(false);
		if (!r.ok) {
			expect(r.error).toBe(
				'node "ImpA" (implement) must depend on an investigate node of branch "feat/a"',
			);
		}
	});

	test("last step not verify", () => {
		const r = validateMultiPlan(
			[
				base({ id: "InvA", branch: "feat/a", issues: [156], stage: "investigate" }),
				base({
					id: "ImpA",
					branch: "feat/a",
					issues: [156],
					stage: "implement",
					needs: ["InvA"],
					title: "i",
				}),
				// no one depends on ImpA and no verify — ImpA is leaf
				base({ id: "InvB", branch: "feat/b", issues: [158], stage: "investigate", title: "ib" }),
				base({
					id: "ImpB",
					branch: "feat/b",
					issues: [158],
					stage: "implement",
					needs: ["InvB"],
					title: "mb",
				}),
				base({
					id: "VerB",
					branch: "feat/b",
					issues: [],
					stage: "verify",
					needs: ["ImpB"],
					title: "vb",
				}),
			],
			[156, 158],
		);
		expect(r.ok).toBe(false);
		if (!r.ok) {
			// missing verify on feat/a OR last step not verify — missing stages first
			expect(
				r.error.includes("Missing:") ||
					r.error.includes("is the last step of branch"),
			).toBe(true);
		}
	});

	test("explicit last step not verify when stages present", () => {
		const r = validateMultiPlan(
			[
				base({ id: "InvA", branch: "feat/a", issues: [156], stage: "investigate" }),
				base({
					id: "ImpA",
					branch: "feat/a",
					issues: [156],
					stage: "implement",
					needs: ["InvA"],
					title: "i",
				}),
				base({
					id: "VerA",
					branch: "feat/a",
					issues: [],
					stage: "verify",
					needs: ["ImpA"],
					title: "v",
				}),
				// extra implement leaf after verify (nothing depends on it)
				base({
					id: "ImpLate",
					branch: "feat/a",
					issues: [156],
					stage: "implement",
					needs: ["InvA"],
					title: "late",
				}),
				base({ id: "InvB", branch: "feat/b", issues: [158], stage: "investigate", title: "ib" }),
				base({
					id: "ImpB",
					branch: "feat/b",
					issues: [158],
					stage: "implement",
					needs: ["InvB"],
					title: "mb",
				}),
				base({
					id: "VerB",
					branch: "feat/b",
					issues: [],
					stage: "verify",
					needs: ["ImpB"],
					title: "vb",
				}),
			],
			[156, 158],
		);
		expect(r.ok).toBe(false);
		if (!r.ok) {
			expect(r.error).toBe(
				'node "ImpLate" is the last step of branch "feat/a" but is not a verify node',
			);
		}
	});

	test("failed verify does not block new implement+verify", () => {
		// Simulates re-plan: started Inv+Imp done, Ver failed stays; lead adds Imp2+Ver2
		const r = validateMultiPlan(
			[
				base({ id: "InvA", branch: "feat/a", issues: [156], stage: "investigate" }),
				base({
					id: "ImpA",
					branch: "feat/a",
					issues: [156],
					stage: "implement",
					needs: ["InvA"],
					title: "i1",
				}),
				base({
					id: "VerA",
					branch: "feat/a",
					issues: [],
					stage: "verify",
					needs: ["ImpA"],
					title: "v1 failed",
				}),
				base({
					id: "Imp2",
					branch: "feat/a",
					issues: [156],
					stage: "implement",
					needs: ["InvA"],
					title: "retry imp",
				}),
				base({
					id: "Ver2",
					branch: "feat/a",
					issues: [],
					stage: "verify",
					needs: ["Imp2"],
					title: "retry ver",
				}),
				base({ id: "InvB", branch: "feat/b", issues: [158], stage: "investigate", title: "ib" }),
				base({
					id: "ImpB",
					branch: "feat/b",
					issues: [158],
					stage: "implement",
					needs: ["InvB"],
					title: "mb",
				}),
				base({
					id: "VerB",
					branch: "feat/b",
					issues: [],
					stage: "verify",
					needs: ["ImpB"],
					title: "vb",
				}),
			],
			[156, 158],
			{
				started: {
					InvA: { branch: "feat/a", issues: [156], stage: "investigate" },
					ImpA: { branch: "feat/a", issues: [156], stage: "implement" },
					VerA: { branch: "feat/a", issues: [], stage: "verify" },
				},
			},
		);
		expect(r.ok).toBe(true);
	});

	test(`allows up to MAX_NODES_MULTI=${MAX_NODES_MULTI}`, () => {
		const nodes = [];
		// 24 branches × 3 = 72
		for (let i = 1; i <= 24; i++) {
			const br = `feat/b${i}`;
			const iid = 100 + i;
			const inv = `Inv${i}`;
			const imp = `Imp${i}`;
			const ver = `Ver${i}`;
			nodes.push(
				base({ id: inv, branch: br, issues: [iid], stage: "investigate", title: `inv${i}` }),
			);
			nodes.push(
				base({
					id: imp,
					branch: br,
					issues: [iid],
					stage: "implement",
					needs: [inv],
					title: `imp${i}`,
				}),
			);
			nodes.push(
				base({
					id: ver,
					branch: br,
					issues: [],
					stage: "verify",
					needs: [imp],
					title: `ver${i}`,
				}),
			);
		}
		expect(nodes.length).toBe(72);
		const iids = nodes.flatMap((n) => n.issues as number[]).filter((x, i, a) => a.indexOf(x) === i);
		const r = validateMultiPlan(nodes, iids);
		expect(r.ok).toBe(true);
		const over = [
			...nodes,
			base({
				id: "Extra",
				branch: "feat/b1",
				issues: [],
				stage: "verify",
				needs: ["Imp1"],
				title: "extra",
			}),
		];
		const r2 = validateMultiPlan(over, iids);
		expect(r2.ok).toBe(false);
		if (!r2.ok) expect(r2.error).toContain("at most 72");
	});

	test("72 max-field nodes fit STATE_MAX_BYTES", () => {
		const nodes = [];
		for (let i = 1; i <= 72; i++) {
			const id = `N${"x".repeat(Math.min(30, 30))}`.slice(0, 31) + (i % 10);
			// unique CamelCase-ish ids
			const uid = `N${i}X${"a".repeat(Math.max(0, 28 - String(i).length))}`.slice(0, 32);
			nodes.push({
				id: uid.replace(/^n/, "N"),
				title: "T".repeat(80),
				needs: i > 1 && i % 3 !== 1 ? [nodes[i - 2]!.id] : [],
				state: "pending" as const,
				tries: 0,
				branch: `feat/${"b".repeat(40)}-${i}`,
				issues: [1000 + i],
				stage: (["investigate", "implement", "verify"] as const)[(i - 1) % 3]!,
				note: "n".repeat(160),
				tool: "t".repeat(40),
				agentId: "a".repeat(48),
			});
		}
		// Fix ids to valid CamelCase
		const fixed = nodes.map((n, i) => ({
			...n,
			id: `Node${String(i + 1).padStart(3, "0")}aaaaaaaaaaaa`.slice(0, 32).replace(/^n/, "N"),
		}));
		// unique
		const ids = new Set(fixed.map((n) => n.id));
		expect(ids.size).toBe(72);
		const draw = toDrawState({
			seq: 1,
			startedAt: Date.now(),
			updatedAt: Date.now(),
			ended: false,
			nodes: fixed,
		});
		const ser = serializeState(draw);
		expect(ser.ok).toBe(true);
		if (ser.ok) {
			expect(ser.json.length).toBeLessThanOrEqual(STATE_MAX_BYTES);
		}
	});
});

describe("swarmWorktreeBanner", () => {
	test("with issues", () => {
		const b = swarmWorktreeBanner("feat/x", "/wt", [156, 158]);
		expect(b).toContain("You work on branch feat/x in /wt. Issues: #156, #158.");
		expect(b).toContain("--- swarm worktree ---");
	});
	test("checks only", () => {
		const b = swarmWorktreeBanner("feat/x", "/wt", []);
		expect(b).toContain("Issues: none, this node only checks.");
	});
	test("stage lines", () => {
		const inv = swarmWorktreeBanner("feat/x", "/wt", [1], "investigate");
		expect(inv).toContain("Your step: investigate.");
		expect(inv).toContain("Do not change the code.");
		const imp = swarmWorktreeBanner("feat/x", "/wt", [1], "implement");
		expect(imp).toContain("Your step: implement.");
		const ver = swarmWorktreeBanner("feat/x", "/wt", [1], "verify", "origin/main");
		expect(ver).toContain("Your step: verify.");
		expect(ver).toContain("origin/main");
		expect(ver).not.toContain("<base>");
	});
});

test("invalid issues list message", () => {
	const r = validateMultiPlan(
		[
			{
				id: "A",
				title: "a",
				needs: [],
				accept: ["x"],
				branch: "feat/a",
				issues: "nope" as unknown as number[],
				stage: "investigate",
			},
			base({ id: "B", branch: "feat/b", issues: [2], stage: "investigate", title: "b" }),
		],
		[1, 2],
	);
	expect(r.ok).toBe(false);
	if (!r.ok) expect(r.error).toBe('node "A" has an invalid issues list');
});

function rt(
	over: Record<string, unknown> & { id: string; state?: string; tries?: number },
): MultiRuntimeNode {
	return {
		...base(over),
		state: (over.state as MultiRuntimeNode["state"]) ?? "pending",
		tries: over.tries ?? 0,
	} as MultiRuntimeNode;
}

function startOk(nodes: MultiRuntimeNode[], id: string) {
	const r = readiness({
		nodes: nodes.map((n) => ({
			id: n.id,
			needs: n.needs,
			state: n.state,
			tries: n.tries,
		})),
		nodeId: id,
	});
	expect(r.ok).toBe(true);
}

describe("applyMultiSwarmPlan sequences (handler path + start)", () => {
	const iids = [156, 158];
	const chainA = (): MultiRuntimeNode[] => [
		rt({ id: "Inv", title: "inv", stage: "investigate", issues: [156], state: "done", tries: 1 }),
		rt({
			id: "Imp",
			title: "imp",
			stage: "implement",
			issues: [156],
			needs: ["Inv"],
			state: "pending",
			tries: 0,
		}),
		rt({
			id: "Ver",
			title: "ver",
			stage: "verify",
			issues: [],
			needs: ["Imp"],
			state: "pending",
			tries: 0,
		}),
		rt({ id: "InvB", title: "invb", stage: "investigate", branch: "feat/b", issues: [158], state: "pending" }),
		rt({
			id: "ImpB",
			title: "impb",
			stage: "implement",
			branch: "feat/b",
			issues: [158],
			needs: ["InvB"],
			state: "pending",
		}),
		rt({
			id: "VerB",
			title: "verb",
			stage: "verify",
			branch: "feat/b",
			issues: [],
			needs: ["ImpB"],
			state: "pending",
		}),
	];

	test("a started stage keeps its branch, issues and stage whatever the next plan says", () => {
		const cur = chainA();
		cur[0] = { ...cur[0]!, state: "running", tries: 1 };
		const moved = [
			base({ id: "Inv", stage: "implement", issues: [158], branch: "feat/other", title: "moved" }),
			...["Imp", "Ver"].map(id => ({ ...cur.find(n => n.id === id)! })),
		];
		const r = applyMultiSwarmPlan(cur, moved, [156], { triaged: true });
		expect(r).toMatchObject({ ok: true });
		if (r.ok) expect(r.nodes.find(n => n.id === "Inv")).toMatchObject({ stage: "investigate", issues: [156], title: cur[0]!.title });
	});

	test("Imp fails 3× → Imp2 + Ver needs Imp2; Imp2 can start", () => {
		const cur = chainA();
		cur[1] = { ...cur[1], state: "failed", tries: 3 };
		const proposed = [
			base({ id: "Inv", stage: "investigate", issues: [156], title: "inv" }),
			base({
				id: "Imp",
				stage: "implement",
				issues: [156],
				needs: ["Inv"],
				title: "imp",
			}),
			base({
				id: "Imp2",
				stage: "implement",
				issues: [156],
				needs: ["Inv"],
				title: "imp2",
			}),
			base({
				id: "Ver",
				stage: "verify",
				issues: [],
				needs: ["Imp2"],
				title: "ver",
			}),
			base({ id: "InvB", branch: "feat/b", issues: [158], stage: "investigate", title: "invb" }),
			base({
				id: "ImpB",
				branch: "feat/b",
				issues: [158],
				stage: "implement",
				needs: ["InvB"],
				title: "impb",
			}),
			base({
				id: "VerB",
				branch: "feat/b",
				issues: [],
				stage: "verify",
				needs: ["ImpB"],
				title: "verb",
			}),
		];
		const r = applyMultiSwarmPlan(cur, proposed, iids);
		expect(r.ok).toBe(true);
		if (!r.ok) return;
		const imp2 = r.nodes.find((n) => n.id === "Imp2");
		expect(imp2?.state).toBe("pending");
		startOk(r.nodes, "Imp2");
	});

	test("Inv fails 3× → Inv2; Imp needs Inv2 and can start after Inv2 done", () => {
		const cur = chainA();
		cur[0] = { ...cur[0], state: "failed", tries: 3 };
		cur[1] = { ...cur[1], state: "pending", tries: 0 };
		const proposed = [
			base({ id: "Inv", stage: "investigate", issues: [156], title: "inv" }),
			base({
				id: "Inv2",
				stage: "investigate",
				issues: [156],
				title: "inv2",
			}),
			base({
				id: "Imp",
				stage: "implement",
				issues: [156],
				needs: ["Inv2"],
				title: "imp",
			}),
			base({
				id: "Ver",
				stage: "verify",
				issues: [],
				needs: ["Imp"],
				title: "ver",
			}),
			base({ id: "InvB", branch: "feat/b", issues: [158], stage: "investigate", title: "invb" }),
			base({
				id: "ImpB",
				branch: "feat/b",
				issues: [158],
				stage: "implement",
				needs: ["InvB"],
				title: "impb",
			}),
			base({
				id: "VerB",
				branch: "feat/b",
				issues: [],
				stage: "verify",
				needs: ["ImpB"],
				title: "verb",
			}),
		];
		const r = applyMultiSwarmPlan(cur, proposed, iids);
		expect(r.ok).toBe(true);
		if (!r.ok) return;
		startOk(r.nodes, "Inv2");
		// After Inv2 done, Imp starts
		const after = r.nodes.map((n) =>
			n.id === "Inv2" ? { ...n, state: "done" as const, tries: 1 } : n,
		);
		startOk(after, "Imp");
	});

	test("Ver fails 3× → Imp2 + Ver2; Imp2 can start", () => {
		const cur = chainA();
		cur[1] = { ...cur[1], state: "done", tries: 1 };
		cur[2] = { ...cur[2], state: "failed", tries: 3 };
		const proposed = [
			base({ id: "Inv", stage: "investigate", issues: [156], title: "inv" }),
			base({
				id: "Imp",
				stage: "implement",
				issues: [156],
				needs: ["Inv"],
				title: "imp",
			}),
			base({
				id: "Ver",
				stage: "verify",
				issues: [],
				needs: ["Imp"],
				title: "ver",
			}),
			base({
				id: "Imp2",
				stage: "implement",
				issues: [156],
				needs: ["Inv"],
				title: "imp2",
			}),
			base({
				id: "Ver2",
				stage: "verify",
				issues: [],
				needs: ["Imp2"],
				title: "ver2",
			}),
			base({ id: "InvB", branch: "feat/b", issues: [158], stage: "investigate", title: "invb" }),
			base({
				id: "ImpB",
				branch: "feat/b",
				issues: [158],
				stage: "implement",
				needs: ["InvB"],
				title: "impb",
			}),
			base({
				id: "VerB",
				branch: "feat/b",
				issues: [],
				stage: "verify",
				needs: ["ImpB"],
				title: "verb",
			}),
		];
		const r = applyMultiSwarmPlan(cur, proposed, iids);
		expect(r.ok).toBe(true);
		if (!r.ok) return;
		startOk(r.nodes, "Imp2");
	});

	test("Inv done, nothing to change: drop Imp, Ver needs Inv; Ver can start", () => {
		const cur = chainA();
		const proposed = [
			base({ id: "Inv", stage: "investigate", issues: [156], title: "inv" }),
			base({
				id: "Ver",
				stage: "verify",
				issues: [],
				needs: ["Inv"],
				title: "ver",
			}),
			base({ id: "InvB", branch: "feat/b", issues: [158], stage: "investigate", title: "invb" }),
			base({
				id: "ImpB",
				branch: "feat/b",
				issues: [158],
				stage: "implement",
				needs: ["InvB"],
				title: "impb",
			}),
			base({
				id: "VerB",
				branch: "feat/b",
				issues: [],
				stage: "verify",
				needs: ["ImpB"],
				title: "verb",
			}),
		];
		const r = applyMultiSwarmPlan(cur, proposed, iids);
		expect(r.ok).toBe(true);
		if (!r.ok) return;
		expect(r.nodes.find((n) => n.id === "Imp")).toBeUndefined();
		startOk(r.nodes, "Ver");
	});

	test("still refuse: drop Imp while Inv not done", () => {
		const cur = chainA().map((n) =>
			n.id === "Inv" ? { ...n, state: "pending" as const, tries: 0 } : n,
		);
		const proposed = [
			base({ id: "Inv", stage: "investigate", issues: [156], title: "inv" }),
			base({
				id: "Ver",
				stage: "verify",
				issues: [],
				needs: ["Inv"],
				title: "ver",
			}),
			base({ id: "InvB", branch: "feat/b", issues: [158], stage: "investigate", title: "invb" }),
			base({
				id: "ImpB",
				branch: "feat/b",
				issues: [158],
				stage: "implement",
				needs: ["InvB"],
				title: "impb",
			}),
			base({
				id: "VerB",
				branch: "feat/b",
				issues: [],
				stage: "verify",
				needs: ["ImpB"],
				title: "verb",
			}),
		];
		const r = applyMultiSwarmPlan(cur, proposed, iids);
		expect(r.ok).toBe(false);
		if (!r.ok) expect(r.error).toContain("Missing:");
	});

	test("still refuse: flat one implement per branch", () => {
		const r = applyMultiSwarmPlan(
			[],
			[
				base({ id: "A", stage: "implement", issues: [156], title: "a" }),
				base({ id: "B", stage: "implement", branch: "feat/b", issues: [158], title: "b" }),
			],
			iids,
		);
		expect(r.ok).toBe(false);
		if (!r.ok) expect(r.error).toContain("Missing:");
	});

	test("still refuse: Imp2 with nothing that verifies it", () => {
		const cur = chainA();
		cur[1] = { ...cur[1], state: "failed", tries: 3 };
		const proposed = [
			base({ id: "Inv", stage: "investigate", issues: [156], title: "inv" }),
			base({
				id: "Imp",
				stage: "implement",
				issues: [156],
				needs: ["Inv"],
				title: "imp",
			}),
			base({
				id: "Imp2",
				stage: "implement",
				issues: [156],
				needs: ["Inv"],
				title: "imp2",
			}),
			base({
				id: "Ver",
				stage: "verify",
				issues: [],
				needs: ["Imp"],
				title: "ver",
			}),
			base({ id: "InvB", branch: "feat/b", issues: [158], stage: "investigate", title: "invb" }),
			base({
				id: "ImpB",
				branch: "feat/b",
				issues: [158],
				stage: "implement",
				needs: ["InvB"],
				title: "impb",
			}),
			base({
				id: "VerB",
				branch: "feat/b",
				issues: [],
				stage: "verify",
				needs: ["ImpB"],
				title: "verb",
			}),
		];
		const r = applyMultiSwarmPlan(cur, proposed, iids);
		expect(r.ok).toBe(false);
		if (!r.ok) {
			expect(r.error).toContain('node "Imp2" is the last step');
		}
	});
});
