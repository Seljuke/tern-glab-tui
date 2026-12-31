/**
 * Final review by the lead. The program gathers what still needs a look; the
 * lead resolves each point or keeps it as a limitation stated in the report.
 * Nothing here can deadlock a Swarm: every point has a way forward.
 */
import type { MergeReport } from "./integration";

export type FinalizeState = "pending" | "ready" | "blocked";
export type FinalizeMode = "multi" | "single-issue" | "mr";

/** `key` identifies the same situation across calls; the lead sees a short id. */
export type OpenPoint = { key: string; text: string };
export type StageStatus = { id: string; status: "pending" | "running" | "deciding" | "accepted" };

export type FinalizeInput = {
	mode: FinalizeMode;
	stages: readonly StageStatus[];
	/** Checkouts or commits that cannot be read right now, in plain words. */
	unreadable: readonly string[];
	points: readonly OpenPoint[];
	/** Points the lead already kept, with the reason. */
	kept: ReadonlyMap<string, string>;
};
export type FinalizeResult = {
	state: FinalizeState;
	label?: "Pronto para integração humana" | "Revisão concluída";
	reasons: string[];
	open: OpenPoint[];
	kept: { text: string; reason: string }[];
	rejected: boolean;
};

const waiting: Record<Exclude<StageStatus["status"], "accepted">, string> = {
	pending: "not finished; dispatch it with task",
	running: "still running",
	deciding: "waiting for your swarm_decide",
};

export function finalizeSwarm(input: FinalizeInput): FinalizeResult {
	const result = (state: FinalizeState, reasons: string[], open: OpenPoint[] = []): FinalizeResult => ({
		state, reasons, open, rejected: false,
		kept: input.points.flatMap(p => input.kept.has(p.key) ? [{ text: p.text, reason: input.kept.get(p.key)! }] : []),
		...(state === "ready" && { label: input.mode === "mr" ? "Revisão concluída" as const : "Pronto para integração humana" as const }),
	});
	if (!input.stages.length) return result("pending", ["Call swarm_plan before swarm_finalize"]);
	const unfinished = input.stages.flatMap(s => s.status === "accepted" ? [] : [`${s.id}: ${waiting[s.status]}`]);
	if (unfinished.length) return result("pending", unfinished);
	if (input.unreadable.length) return result("pending", [...input.unreadable]);
	const open = input.points.filter(p => !input.kept.has(p.key));
	return open.length ? result("pending", [], open) : result("ready", []);
}

function names(paths: readonly string[], max = 12): string {
	const shown = paths.slice(0, max).map(p => JSON.stringify(p)).join(", ");
	return paths.length > max ? `${shown} and ${paths.length - max} more` : shown;
}

/** A merge request review leaves no changed file unread without saying so. */
export function reviewPoints(changed: readonly string[], examined: ReadonlySet<string>): OpenPoint[] {
	const unread = changed.filter(p => !examined.has(p)).sort();
	return unread.length ? [{ key: `unread|${unread.join("\0")}`, text: `No reviewer read ${names(unread)}. Have them read, or say why they do not matter.` }] : [];
}

export type StaleCheck = { id: string; branch: string; tree: string; paths: readonly string[] };

export function branchPoints(input: {
	merge?: MergeReport;
	stale: readonly StaleCheck[];
	followUps: readonly { stage: string; id: string }[];
}): OpenPoint[] {
	const points: OpenPoint[] = [];
	for (const { id, branch, tree, paths } of input.stale) points.push({
		key: `changed|${id}|${tree}`,
		text: `${branch} changed after ${id} checked it${paths.length ? `: ${names(paths)}` : ""}. Run ${id} again with swarm_decide redo, or keep it and say why.`,
	});
	if (input.merge?.kind === "conflicts") for (const { path, branches } of input.merge.conflicts) points.push({
		key: `merge|${path}|${[...branches].sort().join("|")}`,
		text: `${branches.join(" and ")} conflict in ${JSON.stringify(path)} when merged. Send one back to adapt to the other, or keep it and state the merge order and the resolution.`,
	});
	if (input.merge?.kind === "unavailable") points.push({
		key: "merge|unavailable",
		text: "The trial merge between branches could not run (it needs Git 2.38 or newer). Compare the files changed on more than one branch yourself.",
	});
	for (const { stage, id } of input.followUps) points.push({
		key: `follow-up|${stage}|${id}`, text: `${stage} left the follow-up "${id}" open. Resolve it or keep it in the report.`,
	});
	return points;
}
