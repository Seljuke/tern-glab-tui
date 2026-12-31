import { describe, expect, test } from "bun:test";
import { formatJudgeLogLine } from "./judge_log";

describe("formatJudgeLogLine", () => {
	test("accept with provider/model", () => {
		expect(
			formatJudgeLogLine({
				nodeId: "Build",
				backend: "openai/gpt-4.1-mini",
				ms: 842,
				passed: 2,
				total: 3,
				verdict: "accept",
			}),
		).toBe(
			"swarm judge node=Build backend=openai/gpt-4.1-mini ms=842 passed=2/3 verdict=accept",
		);
	});

	test("reject", () => {
		expect(
			formatJudgeLogLine({
				nodeId: "Test",
				backend: "anthropic/claude-haiku-4",
				ms: 1200,
				passed: 0,
				total: 2,
				verdict: "reject",
			}),
		).toBe(
			"swarm judge node=Test backend=anthropic/claude-haiku-4 ms=1200 passed=0/2 verdict=reject",
		);
	});

	test("skipped off", () => {
		expect(
			formatJudgeLogLine({
				nodeId: "MapRoutes",
				backend: "none",
				ms: 0,
				passed: 0,
				total: 1,
				verdict: "skipped",
				skipReason: "off",
			}),
		).toBe(
			"swarm judge node=MapRoutes backend=none ms=0 passed=0/1 verdict=skipped reason=off",
		);
	});

	test("skipped timeout", () => {
		expect(
			formatJudgeLogLine({
				nodeId: "Review",
				backend: "none",
				ms: 5000,
				passed: 0,
				total: 2,
				verdict: "skipped",
				skipReason: "timeout",
			}),
		).toBe(
			"swarm judge node=Review backend=none ms=5000 passed=0/2 verdict=skipped reason=timeout",
		);
	});

	test("skipped error defaults reason when missing", () => {
		expect(
			formatJudgeLogLine({
				nodeId: "A",
				backend: "none",
				ms: 1,
				passed: 0,
				total: 0,
				verdict: "skipped",
			}),
		).toBe("swarm judge node=A backend=none ms=1 passed=0/0 verdict=skipped reason=error");
	});

	test("strips free text from backend and bad node id", () => {
		const line = formatJudgeLogLine({
			nodeId: "not valid",
			backend: 'evil "quote"\nsummary',
			ms: -3,
			passed: 1.9,
			total: 2,
			verdict: "accept",
		});
		expect(line).toBe("swarm judge node=Unknown backend=unknown ms=0 passed=1/2 verdict=accept");
		expect(line).not.toMatch(/summary|quote|evil/i);
	});
});
