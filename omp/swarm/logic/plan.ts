import { sanitizeText } from "./sanitize";
import {
	CHECK_CAP,
	FRONT_CAP,
	ID_RE,
	MAX_ACCEPT,
	MAX_NEEDS,
	MAX_NODES,
	MIN_ACCEPT,
	STANDARD_CAP,
	TITLE_CAP,
	isReviewArea,
	reviewAreas,
	type NodeStage,
	type PlanNode,
	type PlanNodeIn,
	type ReviewArea,
	type SwarmNodeState,
} from "./types";

function detectCycle(nodes: { id: string; needs: string[] }[]): string | null {
	const byId = new Map(nodes.map((n) => [n.id, n]));
	const visiting = new Set<string>();
	const visited = new Set<string>();
	const stack: string[] = [];

	function dfs(id: string): string | null {
		if (visiting.has(id)) {
			const i = stack.indexOf(id);
			return [...stack.slice(i), id].join(" → ");
		}
		if (visited.has(id)) return null;
		visiting.add(id);
		stack.push(id);
		const n = byId.get(id);
		if (n) {
			for (const dep of n.needs) {
				const c = dfs(dep);
				if (c) return c;
			}
		}
		stack.pop();
		visiting.delete(id);
		visited.add(id);
		return null;
	}

	for (const n of nodes) {
		const c = dfs(n.id);
		if (c) return c;
	}
	return null;
}

/** A planned stage with its runtime state; extra runtime fields survive a replan. */
export type StageRecord = PlanNode & { state: SwarmNodeState; tries: number };

/**
 * A stage that already started keeps its place, repeated in the new plan or not.
 * While it waits to be redone only its brief can change, never its structure.
 */
export function keepStarted<T extends PlanNodeIn>(current: readonly StageRecord[], proposed: readonly T[]): T[] {
	const started = new Map(current.filter((n) => n.state !== "pending" || n.tries > 0).map((n) => [n.id, n]));
	const admitted = ({ id, title, needs, accept, covers, standard, branch, issues, stage, front }: StageRecord) =>
		({ id, title, needs, accept, covers, standard, branch, issues, stage, front }) as unknown as T;
	const kept = proposed.map((n) => {
		const prior = started.get(String(n?.id ?? ""));
		if (!prior) return n;
		started.delete(prior.id);
		if (prior.state !== "pending") return admitted(prior);
		return {
			...admitted(prior), title: n.title || prior.title, accept: n.accept ?? prior.accept,
			covers: n.covers ?? prior.covers, standard: n.standard ?? prior.standard,
		};
	});
	return [...Array.from(started.values(), admitted), ...kept];
}

export function mergePlan<T extends StageRecord>(current: readonly T[], planned: readonly PlanNode[]): T[] {
	const prior = new Map(current.map((n) => [n.id, n]));
	return planned.map((n) => ({ ...(prior.get(n.id) ?? { state: "pending", tries: 0 }), ...n }) as T);
}

export function validatePlan(
	nodes: readonly PlanNodeIn[],
	opts?: { maxNodes?: number; mode?: "single-issue" | "mr" },
): { ok: true; nodes: PlanNode[] } | { ok: false; error: string } {
	if (!Array.isArray(nodes) || nodes.length === 0) {
		return { ok: false, error: "nodes must be a non-empty array" };
	}
	const maxNodes = opts?.maxNodes ?? MAX_NODES;
	if (nodes.length > maxNodes) {
		return {
			ok: false,
			error: `at most ${maxNodes} nodes allowed (got ${nodes.length})`,
		};
	}

	const review = opts?.mode === "mr";
	const unassigned = new Set<ReviewArea>(review ? reviewAreas : []);
	const seen = new Set<string>();
	const seenLower = new Set<string>();
	const normalized: PlanNode[] = [];

	for (let i = 0; i < nodes.length; i++) {
		const n = nodes[i];
		if (!n || typeof n !== "object") {
			return { ok: false, error: `nodes[${i}] must be an object` };
		}
		const id = String(n.id ?? "");
		if (!ID_RE.test(id)) {
			return {
				ok: false,
				error: `nodes[${i}].id "${id}" must be CamelCase (start with A-Z), alphanumeric, ≤32 chars`,
			};
		}
		const lower = id.toLowerCase();
		if (seen.has(id) || seenLower.has(lower)) {
			return {
				ok: false,
				error: `duplicate node id "${id}" (ids must be unique ignoring case)`,
			};
		}
		seen.add(id);
		seenLower.add(lower);

		const title = sanitizeText(n.title, TITLE_CAP);
		if (!title) {
			return { ok: false, error: `nodes[${i}] ("${id}") needs a non-empty title` };
		}

		const needs = [...new Set<string>(Array.isArray(n.needs) ? n.needs.map(String) : [])];
		if (needs.length > MAX_NEEDS) {
			return {
				ok: false,
				error: `nodes[${i}] ("${id}") needs at most ${MAX_NEEDS} deps`,
			};
		}

		let accept: string[] = [];
		let covers: ReviewArea[] | undefined;
		if (review) {
			const wanted = [...new Set<unknown>(Array.isArray(n.covers) ? n.covers : [])];
			const unknown = wanted.find((area) => !isReviewArea(area));
			if (!wanted.length || unknown !== undefined) {
				return {
					ok: false,
					error: `"${id}" ${unknown === undefined ? "needs covers" : `has an unknown area "${sanitizeText(unknown, 40)}"`}; choose from ${reviewAreas.join(", ")}`,
				};
			}
			covers = wanted as ReviewArea[];
			for (const area of covers) unassigned.delete(area);
		} else {
			accept = [...new Set((Array.isArray(n.accept) ? n.accept as unknown[] : []).map((c) => sanitizeText(c, CHECK_CAP)).filter(Boolean))];
			if (accept.length < MIN_ACCEPT || accept.length > MAX_ACCEPT) {
				return {
					ok: false,
					error: `nodes[${i}] ("${id}") accept must have ${MIN_ACCEPT}–${MAX_ACCEPT} yes/no criteria that define done (got ${accept.length})`,
				};
			}
		}
		const stage = n.stage as NodeStage | undefined;
		if (stage !== undefined && stage !== "investigate" && stage !== "implement" && stage !== "verify") {
			return { ok: false, error: `node "${id}" has no valid stage; use investigate, implement or verify` };
		}
		const standard = sanitizeText(n.standard, STANDARD_CAP);
		const front = sanitizeText(n.front, FRONT_CAP);
		normalized.push({
			id, title, needs, accept, ...(covers && { covers }), ...(standard && { standard }), ...(stage && !review && { stage }), ...(front && { front }),
		});
	}

	for (const n of normalized) {
		for (const dep of n.needs) {
			if (!seen.has(dep)) {
				return { ok: false, error: `node "${n.id}" needs unknown id "${dep}"` };
			}
			if (dep === n.id) {
				return { ok: false, error: `node "${n.id}" cannot need itself` };
			}
		}
	}

	const cycle = detectCycle(normalized);
	if (cycle) return { ok: false, error: `cycle detected: ${cycle}` };
	if (unassigned.size) {
		return {
			ok: false,
			error: `nobody reviews ${[...unassigned].join(", ")}; add each area to covers of the closest reviewer ("not-applicable" with a reason is a valid answer)`,
		};
	}

	return { ok: true, nodes: normalized };
}
