import { expect, test } from "bun:test";
import * as path from "path";
import { analysedRows, reportProblem, unmetCriteria } from "./report";
import type { ReviewRow, StructuredResult } from "./types";

const result = (extra: Partial<StructuredResult> = {}): StructuredResult => ({
	outcome: "done", summary: "", handoff: "", files: [], checks: [{ check: "Empty names are refused", passed: true, evidence: "new case passes" }], ...extra,
});
const accept = ["Empty names are refused"];
const present = (...files: string[]) => (absolute: string) => files.some(f => absolute === path.join("/work", f));

test("a criterion counts only when the worker confirms it and says how", () => {
	expect(unmetCriteria(accept, result())).toEqual([]);
	expect(unmetCriteria(accept, result({ checks: [] }))).toEqual(accept);
	expect(unmetCriteria(accept, result({ checks: [{ check: accept[0]!, passed: true, evidence: " " }] }))).toEqual(accept);
	expect(unmetCriteria(accept, result({ checks: [{ check: accept[0]!, passed: false, evidence: "fails" }] }))).toEqual(accept);
});

test("the report's own problem is found, in order of what matters", () => {
	const problem = (stage: "implement" | "verify", extra?: Partial<StructuredResult>, exists = present("a")) =>
		reportProblem({ stage, accept }, result(extra), "/work", exists);
	expect(problem("implement")).toBeUndefined();
	expect(problem("verify", { outcome: "failed", checks: [] })).toBe("verification-failed");
	expect(problem("implement", { outcome: "failed" })).toBe("worker-blocked");
	expect(problem("verify", { outcome: "blocked" })).toBe("worker-blocked");
	expect(problem("implement", { checks: [] })).toBe("criteria-unmet");
	expect(problem("implement", { files: [{ path: "a", change: "modified" }, { path: "gone", change: "deleted" }] })).toBeUndefined();
	expect(problem("implement", { files: [{ path: "missing", change: "added" }] })).toBe("files-missing");
	expect(problem("implement", { files: [{ path: "a", change: "deleted" }] })).toBe("files-missing");
	expect(problem("implement", { files: [{ path: "../elsewhere/a", change: "modified" }] }, () => true)).toBe("files-missing");
});

test("only areas with an actual analysis are judged; the last row of an area wins", () => {
	const row = (area: ReviewRow["area"], conclusion: ReviewRow["conclusion"], reasoning = "because"): ReviewRow => ({ area, conclusion, reasoning });
	expect(analysedRows(["behavior", "tests", "errors", "callers"], [
		row("behavior", "clean", "first"), row("behavior", "finding", "second"), row("tests", "not-examined"), row("errors", "clean", " "), row("security", "clean"),
	])).toEqual([row("behavior", "finding", "second")]);
	expect(analysedRows(["behavior"], undefined)).toEqual([]);
});
