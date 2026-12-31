import { describe, expect, test } from "bun:test";
import { groupBranches, leadWorktreePath, lowestIid } from "./worktree_plan";

describe("groupBranches", () => {
	test("min iid dir and sort", () => {
		const g = groupBranches([
			{ branch: "b", issues: [200, 158] },
			{ branch: "a", issues: [156] },
			{ branch: "b", issues: [158] },
		]);
		expect(g[0].branch).toBe("a");
		expect(g[0].dirName).toBe("issue-156");
		expect(g[1].dirName).toBe("issue-158");
		expect(g[1].issues).toEqual([158, 200]);
	});
});

describe("lead path", () => {
	test("lowest", () => {
		expect(lowestIid([{ issues: [10, 3] }, { issues: [7] }])).toBe(3);
		expect(leadWorktreePath("/repo", 3)).toBe("/repo.worktrees/issue-3");
	});
});
