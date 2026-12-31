/**
 * Multi-issue swarm_plan rules (only when --swarm-issues is set).
 */
import { isValidBranchName } from "./branch_name";
import { keepStarted, mergePlan, validatePlan, type StageRecord } from "./plan";
import {
	MAX_NODES_MULTI,
	type NodeStage,
	type PlanNode,
	type PlanNodeIn,
	type SwarmNodeState,
} from "./types";

export type MultiPlanNode = PlanNode & {
	branch: string;
	issues: number[];
	stage: NodeStage;
};

export type MultiPlanNodeIn = PlanNodeIn & {
	branch?: unknown;
	issues?: unknown;
	stage?: unknown;
};

export type ValidateMultiOpts = {
	/** Current runtime states (failed/aborted/done) for workflow exceptions. */
	nodeStates?: Record<string, SwarmNodeState>;
	/** Triaged route: 1..24 eligible allowed (host triage filtered marks). */
	triaged?: boolean;
	/** Verify-only iids (provisional, merged into dev): never on implement. */
	verifyOnlyIids?: number[];
};

export type MultiPlanOk = { ok: true; nodes: MultiPlanNode[] };
export type MultiPlanErr = { ok: false; error: string };

const STAGES: readonly NodeStage[] = ["investigate", "implement", "verify"];

function parseIssues(raw: unknown, nodeId: string): { ok: true; issues: number[] } | MultiPlanErr {
	if (raw === undefined || raw === null) {
		return { ok: true, issues: [] };
	}
	if (!Array.isArray(raw)) {
		return { ok: false, error: `node "${nodeId}" has an invalid issues list` };
	}
	const out: number[] = [];
	const seen = new Set<number>();
	for (const x of raw) {
		const n = typeof x === "number" ? x : Number(x);
		if (!Number.isInteger(n) || n <= 0) {
			return {
				ok: false,
				error: `issue #${String(x)} was not marked for this swarm`,
			};
		}
		if (seen.has(n)) continue;
		seen.add(n);
		out.push(n);
	}
	out.sort((a, b) => a - b);
	return { ok: true, issues: out };
}

function parseStage(raw: unknown, nodeId: string): { ok: true; stage: NodeStage } | MultiPlanErr {
	const s = typeof raw === "string" ? raw.trim() : "";
	if ((STAGES as readonly string[]).includes(s)) {
		return { ok: true, stage: s as NodeStage };
	}
	return {
		ok: false,
		error: `node "${nodeId}" has no valid stage; use investigate, implement or verify`,
	};
}

function nodeState(
	id: string,
	states: Record<string, SwarmNodeState> | undefined,
): SwarmNodeState {
	return states?.[id] ?? "pending";
}

function isTerminalFail(st: SwarmNodeState): boolean {
	return st === "failed" || st === "aborted";
}

/**
 * True if `from` can reach an investigate node that is not failed/aborted
 * (a failed investigation never becomes ready for implement).
 */
function reachesLiveInvestigate(
	fromId: string,
	byId: Map<string, MultiPlanNode>,
	states: Record<string, SwarmNodeState> | undefined,
): boolean {
	const seen = new Set<string>();
	const stack = [fromId];
	while (stack.length) {
		const id = stack.pop()!;
		if (seen.has(id)) continue;
		seen.add(id);
		const n = byId.get(id);
		if (!n) continue;
		if (n.branch !== byId.get(fromId)!.branch) continue;
		if (n.stage === "investigate" && !isTerminalFail(nodeState(id, states))) {
			return true;
		}
		for (const dep of n.needs) stack.push(dep);
	}
	return false;
}

function validateBranchStages(
	multi: MultiPlanNode[],
	states: Record<string, SwarmNodeState> | undefined,
): MultiPlanErr | null {
	const byBranch = new Map<string, MultiPlanNode[]>();
	for (const n of multi) {
		const list = byBranch.get(n.branch) ?? [];
		list.push(n);
		byBranch.set(n.branch, list);
	}

	const missingParts: string[] = [];
	const byId = new Map(multi.map((n) => [n.id, n]));

	// Who is needed by someone on the same branch?
	const hasDependent = new Set<string>();
	for (const n of multi) {
		for (const dep of n.needs) {
			const d = byId.get(dep);
			if (d && d.branch === n.branch) hasDependent.add(dep);
		}
	}

	for (const [branch, nodes] of byBranch) {
		const live = nodes.filter((n) => !isTerminalFail(nodeState(n.id, states)));
		const liveStages = new Set(live.map((n) => n.stage));
		const onlyVerify =
			live.length > 0 && [...liveStages].every((s) => s === "verify");
		if (onlyVerify) {
			// Closed/solved issues: verify-only branch is allowed.
			continue;
		}

		const invDone = nodes.some(
			(n) => n.stage === "investigate" && nodeState(n.id, states) === "done",
		);

		const miss: string[] = [];
		if (!liveStages.has("investigate")) miss.push("investigate");
		// After a successful investigation, implement may be dropped (nothing to change).
		if (!invDone && !liveStages.has("implement")) miss.push("implement");
		if (!liveStages.has("verify")) miss.push("verify");
		if (miss.length) {
			missingParts.push(`"${branch}": ${miss.join(", ")}`);
			continue;
		}

		for (const n of live) {
			if (n.stage === "implement") {
				if (!reachesLiveInvestigate(n.id, byId, states)) {
					return {
						ok: false,
						error: `node "${n.id}" (implement) must depend on an investigate node of branch "${branch}"`,
					};
				}
			}
		}
		for (const n of live) {
			// Leaf of the branch (nothing depends on it) must be verify.
			// Failed/aborted nodes are ignored (they stay for history but are not the last step).
			if (!hasDependent.has(n.id) && n.stage !== "verify") {
				return {
					ok: false,
					error: `node "${n.id}" is the last step of branch "${branch}" but is not a verify node`,
				};
			}
		}
	}

	if (missingParts.length) {
		return {
			ok: false,
			error:
				`every branch needs investigate, implement and verify nodes, each with its own agent. Missing: ${missingParts.join("; ")}. Only a branch whose issues are already solved may have a verify node alone.`,
		};
	}
	return null;
}

export function validateMultiPlan(
	nodesIn: readonly MultiPlanNodeIn[],
	requestedIids: number[],
	opts?: ValidateMultiOpts,
): MultiPlanOk | MultiPlanErr {
	const base = validatePlan(nodesIn, { maxNodes: MAX_NODES_MULTI });
	if (!base.ok) {
		return base;
	}

	const requested = [
		...new Set(
			requestedIids.filter((n) => Number.isInteger(n) && n > 0).map((n) => Math.floor(n)),
		),
	].sort((a, b) => a - b);

	const minRequested = opts?.triaged ? 1 : 2;
	if (requested.length < minRequested) {
		return {
			ok: false,
			error: opts?.triaged
				? "triaged multi-issue plan requires at least 1 requested issue"
				: "multi-issue plan requires at least 2 requested issues",
		};
	}
	const verifyOnly = new Set(
		(opts?.verifyOnlyIids ?? []).filter((n) => Number.isInteger(n) && n > 0),
	);

	const multi: MultiPlanNode[] = [];
	const issueToBranch = new Map<number, string>();

	for (let i = 0; i < base.nodes.length; i++) {
		const pn = base.nodes[i]!;
		const raw = nodesIn[i] as MultiPlanNodeIn;
		const branchRaw = raw?.branch;
		const branch = typeof branchRaw === "string" ? branchRaw.trim() : "";
		if (!isValidBranchName(branch)) {
			return { ok: false, error: `node "${pn.id}" has no valid branch` };
		}
		const iss = parseIssues(raw?.issues, pn.id);
		if (!iss.ok) return iss;
		const st = parseStage(raw?.stage, pn.id);
		if (!st.ok) return st;
		for (const iid of iss.issues) {
			if (verifyOnly.has(iid) && st.stage !== "verify") {
				return {
					ok: false,
					error: `issue #${iid} is verify-only and cannot be on a ${st.stage} node; verify-only issues need a verify-only branch`,
				};
			}
			const prev = issueToBranch.get(iid);
			if (prev !== undefined && prev !== branch) {
				return {
					ok: false,
					error: `issue #${iid} is on branches "${prev}" and "${branch}"; keep each issue on one branch`,
				};
			}
			issueToBranch.set(iid, branch);
			// Verify-only iids are admitted via verifyOnlyIids (own verify
			// node only, checked above); they need not be in the eligible set.
			if (!requested.includes(iid) && !verifyOnly.has(iid)) {
				return {
					ok: false,
					error: `issue #${iid} was not marked for this swarm`,
				};
			}
		}

		multi.push({
			...pn,
			branch,
			issues: iss.issues,
			stage: st.stage,
		});
	}

	for (const iid of requested) {
		if (!issueToBranch.has(iid)) {
			return {
				ok: false,
				error: `issue #${iid} is not in any node; every marked issue needs one`,
			};
		}
	}

	// A branch may not mix implementable issues with verify-only iids
	// (even when the verify-only iid was omitted from an implement node):
	// verify-only work is read-only on a fresh dev worktree.
	if (verifyOnly.size) {
		const branchesByIssue = new Map<number, string>();
		for (const n of multi) {
			for (const iid of n.issues) branchesByIssue.set(iid, n.branch);
		}
		const byBranch = new Map<string, Set<number>>();
		for (const n of multi) {
			const set = byBranch.get(n.branch) ?? new Set<number>();
			for (const iid of n.issues) set.add(iid);
			byBranch.set(n.branch, set);
		}
		for (const [branch, iids] of byBranch) {
			const hasVerifyOnly = [...iids].some((iid) => verifyOnly.has(iid));
			const hasImplementable = [...iids].some((iid) => !verifyOnly.has(iid));
			if (hasVerifyOnly && hasImplementable) {
				return {
					ok: false,
					error: `branch "${branch}" mixes verify-only and implementable issues; verify-only issues need their own read-only branch`,
				};
			}
		}
	}

	// Only a review ordering edge can cross worktrees. It grants no file access
	// and cannot substitute a different branch's investigation or implementation.
	const byId = new Map(multi.map((n) => [n.id, n]));
	for (const n of multi) {
		for (const dep of n.needs) {
			const d = byId.get(dep);
			if (!d) continue;
			if (d.branch !== n.branch && (n.stage !== "verify" || d.stage !== "verify")) {
				return {
					ok: false,
					error: `node "${n.id}" (branch ${n.branch}) needs "${dep}" (branch ${d.branch}); work that depends on other code belongs on the same branch`,
				};
			}
		}
	}

	const stageErr = validateBranchStages(multi, opts?.nodeStates);
	if (stageErr) return stageErr;

	return { ok: true, nodes: multi };
}

const STAGE_LINES: Record<NodeStage, string> = {
	investigate:
		"Your step: investigate. Find the cause or the place to change, reproduce a defect, and hand over the files, the cause and a proposed change. Do not change the code.",
	implement:
		"Your step: implement. Start from the handoff of the investigation and make the complete change with its tests.",
	verify:
		"Your step: verify. Other agents made this change. Run the project's checks and compare the result with each issue. Do not fix anything; if something is wrong, return failed and say what. A failure that already exists on <base> is reported, not counted.",
};

/** What this stage does, and what it leaves to others. */
export function stageLine(stage: NodeStage, baseRef?: string): string {
	return STAGE_LINES[stage].replaceAll("<base>", baseRef || "base");
}

/** Build worktree banner injected into every task item. */
export function swarmWorktreeBanner(
	branch: string,
	dir: string,
	issues: number[],
	stage?: NodeStage,
	baseRef?: string,
): string {
	const issuesLine =
		issues.length === 0
			? "Issues: none, this node only checks."
			: `Issues: ${issues.map((i) => `#${i}`).join(", ")}.`;
	return (
		`\n--- swarm worktree ---\n` +
		`You work on branch ${branch} in ${dir}. ${issuesLine}\n` +
		(stage ? `${stageLine(stage, baseRef)}\n` : "") +
		`Use absolute paths under that directory. Relative paths in read, grep, glob and write resolve there. Do not touch other worktrees.\n` +
		`--- end swarm worktree ---\n`
	);
}

/** Validate a multi-issue plan together with the stages that already started.
 * Worktree creation and branch renames stay in the handler. */
export function applyMultiSwarmPlan<T extends StageRecord>(
	current: readonly T[],
	proposed: readonly MultiPlanNodeIn[],
	requestedIids: number[],
	opts?: { triaged?: boolean; verifyOnlyIids?: number[] },
): { ok: true; nodes: T[]; planNodes: MultiPlanNode[] } | MultiPlanErr {
	const planned = validateMultiPlan(keepStarted(current, proposed), requestedIids, {
		nodeStates: Object.fromEntries(current.map((n) => [n.id, n.state])),
		triaged: opts?.triaged === true,
		verifyOnlyIids: opts?.verifyOnlyIids ?? [],
	});
	return planned.ok ? { ok: true, nodes: mergePlan(current, planned.nodes), planNodes: planned.nodes } : planned;
}
