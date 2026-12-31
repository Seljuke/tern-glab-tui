import { describe, expect, test } from "bun:test";
import { readiness } from "./readiness";

const base = {
	id: "Build",
	needs: [] as string[],
	state: "pending" as const,
};

describe("readiness", () => {
	test("no plan refuses spawn", () => {
		const r = readiness({ nodes: [], nodeId: "Build" });
		expect(r.ok).toBe(false);
		if (!r.ok) expect(r.reason).toMatch(/no plan/i);
	});

	test("unknown id refused", () => {
		const r = readiness({ nodes: [base], nodeId: "Other" });
		expect(r.ok).toBe(false);
		if (!r.ok) expect(r.reason).toMatch(/not a planned/i);
	});

	test("needs not done blocks", () => {
		const r = readiness({
			nodes: [
				{ id: "Prep", needs: [], state: "running" },
				{ id: "Build", needs: ["Prep"], state: "pending" },
			],
			nodeId: "Build",
		});
		expect(r.ok).toBe(false);
		if (!r.ok) expect(r.reason).toMatch(/needs not done/i);
	});

	test("reserved node refused", () => {
		const r = readiness({
			nodes: [base],
			nodeId: "Build",
			reserved: new Set(["Build"]),
		});
		expect(r.ok).toBe(false);
		if (!r.ok) expect(r.reason).toMatch(/reserved/i);
	});

	test("already running refused", () => {
		const r = readiness({
			nodes: [{ ...base, state: "running" }],
			nodeId: "Build",
		});
		expect(r.ok).toBe(false);
		if (!r.ok) expect(r.reason).toMatch(/already running/i);
	});

	test("an accepted stage says how to run it again", () => {
		const r = readiness({ nodes: [{ ...base, state: "done" }], nodeId: "Build" });
		expect(r).toEqual({ ok: false, reason: expect.stringMatching(/already accepted.*swarm_decide with decision redo/) });
	});

	test("ready when needs are done", () => {
		const r = readiness({
			nodes: [
				{ id: "Prep", needs: [], state: "done" },
				{ id: "Build", needs: ["Prep"], state: "pending" },
			],
			nodeId: "Build",
		});
		expect(r.ok).toBe(true);
	});
});
