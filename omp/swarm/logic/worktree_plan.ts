/**
 * Pure helpers for multi-issue worktree placement.
 */

export type BranchPlan = {
	branch: string;
	issues: number[];
	/** issue-<min iid> */
	dirName: string;
};

export function groupBranches(
	nodes: { branch: string; issues: number[] }[],
): BranchPlan[] {
	const byBranch = new Map<string, number[]>();
	for (const n of nodes) {
		const cur = byBranch.get(n.branch) ?? [];
		for (const iid of n.issues) {
			if (!cur.includes(iid)) cur.push(iid);
		}
		byBranch.set(n.branch, cur);
	}
	const out: BranchPlan[] = [];
	for (const [branch, issues] of byBranch) {
		const sorted = [...issues].sort((a, b) => a - b);
		const min = sorted.length ? sorted[0] : 0;
		out.push({
			branch,
			issues: sorted,
			dirName: `issue-${min}`,
		});
	}
	out.sort((a, b) => {
		const ma = a.issues[0] ?? Number.MAX_SAFE_INTEGER;
		const mb = b.issues[0] ?? Number.MAX_SAFE_INTEGER;
		return ma - mb;
	});
	return out;
}

export function lowestIid(nodes: { issues: number[] }[]): number | null {
	let min: number | null = null;
	for (const n of nodes) {
		for (const i of n.issues) {
			if (min === null || i < min) min = i;
		}
	}
	return min;
}

export function leadWorktreePath(mainRepo: string, lowestIid: number): string {
	return `${mainRepo}.worktrees/issue-${lowestIid}`;
}

export function leadCwdMessage(expected: string, actual: string): string {
	return (
		`swarm multi-issue: the lead session must run in the lead worktree ${expected} ` +
		`(realpath), but cwd is ${actual}. Open that directory and start again.`
	);
}
