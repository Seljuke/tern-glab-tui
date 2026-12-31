import { describe, expect, test } from "bun:test";
import { keepStarted, mergePlan, validatePlan, type StageRecord } from "./plan";
import { reviewAreas } from "./types";

const node = (id: string, extra: object = {}) => ({ id, title: id, needs: [] as string[], accept: ["done"], ...extra });
const error = (nodes: unknown, opts?: Parameters<typeof validatePlan>[1]) => {
	const r = validatePlan(nodes as never, opts);
	return r.ok ? undefined : r.error;
};

describe("validatePlan", () => {
	test("rejects an empty plan, too many nodes, bad or repeated ids", () => {
		expect(error([])).toMatch(/non-empty/i);
		expect(error(Array.from({ length: 25 }, (_, i) => node(`Node${i}`)))).toMatch(/24/);
		expect(error([node("Build"), node("BUILD")])).toMatch(/duplicate/i);
		expect(error([node("bad-id")])).toMatch(/CamelCase/);
	});

	test("rejects cycles, self dependencies and unknown needs", () => {
		expect(error([node("A", { needs: ["B"] }), node("B", { needs: ["A"] })])).toMatch(/cycle/i);
		expect(error([node("A", { needs: ["A"] })])).toMatch(/itself/);
		expect(error([node("A", { needs: ["Missing"] })])).toMatch(/unknown/);
	});

	test("issue work needs between 1 and 10 distinct criteria", () => {
		expect(error([node("A", { accept: [] })])).toMatch(/1–10/);
		expect(error([node("A", { accept: Array.from({ length: 11 }, (_, i) => `item ${i}`) })])).toMatch(/1–10/);
		const plan = validatePlan([node("A", { accept: ["same", " same", "other"], standard: "Use the shared validator" })]);
		expect(plan).toMatchObject({ ok: true, nodes: [{ accept: ["same", "other"], standard: "Use the shared validator" }] });
	});

	test("a stage is optional for one issue but must be a real one", () => {
		expect(validatePlan([node("Prep"), node("Build", { needs: ["Prep"], stage: "implement" })])).toMatchObject({ ok: true, nodes: [{ needs: [] }, { needs: ["Prep"], stage: "implement" }] });
		expect(error([node("A", { stage: "deploy" })])).toMatch(/no valid stage/);
	});

	test("a review is divided by area: every area has a reviewer, and nothing else is required", () => {
		const review = (id: string, covers?: unknown) => ({ id, title: id, needs: [], covers });
		expect(error([review("All")], { mode: "mr" })).toMatch(/needs covers/);
		expect(error([review("All", ["style"])], { mode: "mr" })).toMatch(/unknown area "style"/);
		expect(error([review("Half", reviewAreas.slice(0, 7))], { mode: "mr" })).toBe(
			`nobody reviews ${reviewAreas[7]}; add each area to covers of the closest reviewer ("not-applicable" with a reason is a valid answer)`);
		const plan = validatePlan([review("One", reviewAreas.slice(0, 5)), { ...review("Two", reviewAreas.slice(4)), stage: "verify", accept: ["run the tests"] }], { mode: "mr" });
		expect(plan).toMatchObject({ ok: true, nodes: [{ accept: [], covers: reviewAreas.slice(0, 5) }, { accept: [], covers: reviewAreas.slice(4) }] });
		// A reviewer has no delivery stage and no criteria that ask it to run anything.
		if (plan.ok) expect(plan.nodes[1]).not.toHaveProperty("stage");
	});
});

describe("sending a plan again", () => {
	const current: StageRecord[] = [
		{ ...node("Inspect"), state: "done", tries: 1 }, { ...node("Build", { needs: ["Inspect"] }), state: "running", tries: 1 },
		{ ...node("Retry"), state: "pending", tries: 1 }, { ...node("Check", { needs: ["Build"] }), state: "pending", tries: 0 },
	];

	test("started stages stay as they are, repeated or not; the others are replaced", () => {
		const kept = keepStarted(current, [node("Build", { title: "Other", needs: [], accept: ["other"] }), node("Publish", { needs: ["Build"] })]);
		expect(kept.map(n => n.id)).toEqual(["Inspect", "Retry", "Build", "Publish"]);
		expect(kept.find(n => n.id === "Build")).toMatchObject({ title: "Build", needs: ["Inspect"], accept: ["done"] });
	});

	test("a stage waiting to run again can get a better brief, not another place in the plan", () => {
		const [retry] = keepStarted(current, [node("Retry", { title: "Narrower", accept: ["smaller step"], needs: ["Inspect"] })]).slice(-1);
		expect(retry).toMatchObject({ title: "Narrower", accept: ["smaller step"], needs: [] });
	});

	test("merging keeps what each stage already has", () => {
		const planned = validatePlan(keepStarted(current, [node("Publish", { needs: ["Build"] })]));
		if (!planned.ok) throw new Error(planned.error);
		const merged = mergePlan(current, planned.nodes);
		expect(merged.map(({ id, state, tries }) => [id, state, tries])).toEqual([
			["Inspect", "done", 1], ["Build", "running", 1], ["Retry", "pending", 1], ["Publish", "pending", 0],
		]);
	});
});
