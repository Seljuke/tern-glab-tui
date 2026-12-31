import { describe, expect, test } from "bun:test";
import { resolveSwarmStatePath, swarmStateTempPath } from "./state_path";

describe("resolveSwarmStatePath", () => {
	test("missing flag refuses (no cwd fallback)", () => {
		const r = resolveSwarmStatePath(undefined);
		expect(r.ok).toBe(false);
		if (!r.ok) {
			expect(r.reason).toMatch(/state file path/i);
			expect(r.reason).not.toMatch(/swarm-state|--/);
		}
	});

	test("empty string refuses", () => {
		expect(resolveSwarmStatePath("").ok).toBe(false);
		expect(resolveSwarmStatePath("   ").ok).toBe(false);
	});

	test("relative path refuses", () => {
		const r = resolveSwarmStatePath(".swarm-state.json");
		expect(r.ok).toBe(false);
		if (!r.ok) {
			expect(r.reason).toMatch(/absolute/i);
			expect(r.reason).not.toMatch(/swarm-state|--/);
		}
	});

	test("absolute path accepted", () => {
		const r = resolveSwarmStatePath("/tmp/swarm/abc.json");
		expect(r.ok).toBe(true);
		if (r.ok) expect(r.path).toBe("/tmp/swarm/abc.json");
	});
});

describe("swarmStateTempPath", () => {
	test("fixed .tmp sibling", () => {
		expect(swarmStateTempPath("/tmp/x.json")).toBe("/tmp/x.json.tmp");
	});
});
