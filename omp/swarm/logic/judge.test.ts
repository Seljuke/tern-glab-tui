import { describe, expect, test } from "bun:test";
import { forJudge, readOpinion, reviewRequest, stageRequest, type JudgeRequest } from "./judge";
import { opinion } from "./test_harness";
import type { ReviewRow } from "./types";

const rows: ReviewRow[] = [
	{ area: "behavior", conclusion: "finding", reasoning: "An empty page keeps the loop alive, so the job hangs." },
	{ area: "tests", conclusion: "clean", reasoning: "The new cases cover an empty page and a refused login." },
];
const scope = { objective: "Reject empty names", standard: "Use the shared validator", accept: ["Empty names are refused"] };
const read = (request: JudgeRequest, choose?: Parameters<typeof opinion>[1]) => readOpinion(request, opinion(request, choose).answers);

describe("what the judge is asked", () => {
	test("a review is judged area by area, on the reviewer's words alone", () => {
		const request = reviewRequest("Audit", rows);
		expect(request.state).toEqual({ node: "Audit", analysis: {
			behavior: { conclusion: "finding", reasoning: rows[0]!.reasoning }, tests: { conclusion: "clean", reasoning: rows[1]!.reasoning },
		} });
		expect(Object.keys(request.questions)).toEqual(["behavior", "tests"]);
		for (const { instructions, criteria } of Object.values(request.questions)) {
			expect(Object.keys(criteria)).toEqual(["sound", "gap", "unsupported"]);
			expect(instructions).toContain("Judge the reviewer, never the code");
			expect(instructions).toContain("Not having run tests, a pipeline or the application is normal");
			expect(instructions).toContain("never ask for them");
		}
	});

	test("only who writes code answers for the project rule and for finishing the work", () => {
		const build = stageRequest("Build", "implement", scope, "Reused the shared validator.");
		expect(build.state).toMatchObject({ objective: "Reject empty names", projectRule: "Use the shared validator", criteria: ["Empty names are refused"] });
		expect(Object.keys(build.questions.result!.criteria)).toEqual(["pass", "incomplete", "off-standard", "defect"]);
		for (const stage of ["investigate", "verify"] as const) {
			const request = stageRequest("Look", stage, scope, "The rule is broken in the import path.");
			expect(request.state).not.toHaveProperty("projectRule");
			expect(Object.keys(request.questions.result!.criteria)).toEqual(["sound", "gap", "unsupported"]);
			expect(request.questions.result!.instructions).toMatch(/not its failure|is good work/);
		}
	});

	test("secrets, code and paths never leave for the judge; plain words do", () => {
		for (const secret of ["token: abc123", "Bearer abc.def", "glpat-abcdefghij", "a".repeat(40), "src/routes/user.ts", "/home/person/x", "https://example.invalid/a", "`rm -rf`"]) {
			expect(forJudge(`Before ${secret} after`, 200)).toContain("[redacted]");
			expect(forJudge(`Before ${secret} after`, 200)).not.toContain(secret);
		}
		expect(forJudge("Checked read/write access and the and/or rule", 200)).toBe("Checked read/write access and the and/or rule");
	});
});

describe("how the answer is read", () => {
	test("approval, or the exact areas that lack something", () => {
		const request = reviewRequest("Audit", rows);
		expect(read(request)).toEqual({ kind: "approved" });
		expect(read(request, key => key === "tests" ? "gap" : "ok")).toEqual({ kind: "concerns", concerns: [{ reason: "gap", area: "tests" }] });
		expect(read(stageRequest("Build", "implement", scope, "Done."), "off-standard")).toEqual({ kind: "concerns", concerns: [{ reason: "off-standard" }] });
	});

	test("a partial, foreign or tied answer is no opinion at all", () => {
		const request = reviewRequest("Audit", rows);
		const { answers } = opinion(request);
		const behavior = answers.behavior!;
		for (const broken of [
			undefined, {}, { behavior }, { ...answers, extra: behavior },
			{ ...answers, tests: { ...answers.tests, choice: "pass" } },
			{ ...answers, tests: { ...answers.tests, probabilities: { sound: 0.5, gap: 0.5, unsupported: 0 } } },
			{ ...answers, tests: { ...answers.tests, probabilities: { sound: 0.2, gap: 0, unsupported: 0 } } },
			{ ...answers, tests: { ...answers.tests, confidence: 2 } },
			{ ...answers, tests: { type: "text", choice: "sound" } },
		]) expect(readOpinion(request, broken)).toEqual({ kind: "unavailable" });
	});
});
