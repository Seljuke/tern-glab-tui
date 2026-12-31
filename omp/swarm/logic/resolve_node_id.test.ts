import { describe, expect, test } from "bun:test";
import { resolveLifecycleNodeId } from "./resolve_node_id";

describe("resolveLifecycleNodeId (848e64c)", () => {
	const known = new Set(["Auth", "Build"]);
	const emptyMap = new Map<string, string>();

	test("Auth maps to Auth", () => {
		expect(
			resolveLifecycleNodeId("Auth", { agentToNode: emptyMap, nodeIds: known }),
		).toBe("Auth");
	});
	test("Auth-2 maps to Auth", () => {
		expect(
			resolveLifecycleNodeId("Auth-2", { agentToNode: emptyMap, nodeIds: known }),
		).toBe("Auth");
	});
	test("Auth.Child does NOT map to Auth — completing child changes nothing on Auth", () => {
		expect(
			resolveLifecycleNodeId("Auth.Child", {
				agentToNode: emptyMap,
				nodeIds: known,
			}),
		).toBeUndefined();
	});
	test("agentToNode wins when set from lifecycle", () => {
		const m = new Map([["agent-xyz", "Auth"]]);
		expect(
			resolveLifecycleNodeId("agent-xyz", { agentToNode: m, nodeIds: known }),
		).toBe("Auth");
	});
});
