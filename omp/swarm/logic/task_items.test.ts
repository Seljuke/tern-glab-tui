import { describe, expect, test } from "bun:test";
import { dedupeTaskItemsByNodeId } from "./task_items";

describe("dedupeTaskItemsByNodeId", () => {
	test("keeps first of same id, refuses second", () => {
		const r = dedupeTaskItemsByNodeId([
			{ nodeId: "Build", index: 0 },
			{ nodeId: "Build", index: 1 },
			{ nodeId: "Test", index: 2 },
		]);
		expect(r.keep).toEqual([0, 2]);
		expect(r.refused).toEqual([{ nodeId: "Build", index: 1 }]);
	});

	test("non-swarm items always kept", () => {
		const r = dedupeTaskItemsByNodeId([
			{ nodeId: null, index: 0 },
			{ nodeId: null, index: 1 },
		]);
		expect(r.keep).toEqual([0, 1]);
		expect(r.refused).toEqual([]);
	});
});
