import * as path from "path";
import { isPathInsideWorktree } from "./path_guard";
import type { NodeStage, ReviewArea, ReviewRow, StructuredResult } from "./types";

export type ReportProblem = "criteria-unmet" | "worker-blocked" | "verification-failed" | "files-missing";

export function unmetCriteria(accept: readonly string[], result: Pick<StructuredResult, "checks">): string[] {
	return accept.filter(c => !result.checks.some(r => r.check === c && r.passed && r.evidence.trim()));
}

/** What the worker's own report leaves open. Facts only: quality is the judge's subject, the decision is the lead's. */
export function reportProblem(
	node: { stage?: NodeStage; accept: readonly string[] },
	result: StructuredResult,
	dir: string,
	fileExists: (absolute: string) => boolean,
): ReportProblem | undefined {
	if (result.outcome === "failed" && node.stage === "verify") return "verification-failed";
	if (result.outcome !== "done") return "worker-blocked";
	if (unmetCriteria(node.accept, result).length) return "criteria-unmet";
	for (const { path: file, change } of result.files) {
		const absolute = path.resolve(dir, file);
		if (!isPathInsideWorktree(absolute, dir) || fileExists(absolute) === (change === "deleted")) return "files-missing";
	}
}

/** The rows worth judging; an area without one was simply not analysed. */
export function analysedRows(open: readonly ReviewArea[], rows: readonly ReviewRow[] | undefined): ReviewRow[] {
	return open.flatMap(area => {
		const row = rows?.findLast(r => r.area === area && r.conclusion !== "not-examined" && r.reasoning.trim());
		return row ? [row] : [];
	});
}
