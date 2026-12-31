import { describe, expect, test } from "bun:test";
import { STATE_MAX_BYTES } from "./types";
import { serializeState, toDrawState } from "./state";

describe("toDrawState / serializeState", () => {
	test("emits epoch ms numbers not ISO strings", () => {
		const draw = toDrawState({
			startedAt: 1_700_000_000_000,
			updatedAt: 1_700_000_000_500,
			ended: false,
			nodes: [
				{
					id: "Build",
					title: "build it",
					needs: [],
					state: "running",
					tries: 1,
					startedAt: 1_700_000_000_100,
					agentId: "Build-1",
					tool: "edit",
					tokens: 12,
					// full result body must not appear in draw
					result: {
						outcome: "done",
						summary: "SECRET_BODY",
						checks: [],
						files: [],
						handoff: "SECRET_HANDOFF",
					},
				},
			],
			seq: 3,
		});
		expect(draw.v).toBe(1);
		expect(draw.startedAt).toBe(1_700_000_000_000);
		expect(typeof draw.startedAt).toBe("number");
		expect(typeof draw.updatedAt).toBe("number");
		expect(draw.nodes[0].startedAt).toBe(1_700_000_000_100);
		const json = JSON.stringify(draw);
		expect(json).not.toContain("SECRET_BODY");
		expect(json).not.toContain("SECRET_HANDOFF");
		expect(json).not.toContain("ISO");
	});

	test("serializeState omits result bodies and returns JSON", () => {
		const draw = toDrawState({
			startedAt: 100,
			updatedAt: 200,
			ended: false,
			seq: 1,
			nodes: [
				{
					id: "A",
					title: "a",
					needs: [],
					state: "done",
					tries: 1,
					checks: { passed: 1, total: 1 },
					result: { outcome: "done", summary: "full", checks: [], files: [], handoff: "h" },
				},
			],
		});
		const ser = serializeState(draw);
		expect(ser.ok).toBe(true);
		if (ser.ok) {
			const parsed = JSON.parse(ser.json);
			expect(parsed.nodes[0].result).toBeUndefined();
			expect(parsed.startedAt).toBe(100);
			expect(typeof parsed.updatedAt).toBe("number");
		}
	});

	test("multi branch/issues round-trip; single-issue omits both", () => {
		const multi = toDrawState({
			startedAt: 1,
			updatedAt: 2,
			ended: false,
			seq: 1,
			nodes: [
				{
					id: "A",
					title: "a",
					needs: [],
					state: "pending",
					tries: 0,
					branch: "feat/x",
					issues: [156, 158, 156],
				},
				{
					id: "B",
					title: "b",
					needs: [],
					state: "pending",
					tries: 0,
					branch: "feat/x",
					issues: [],
				},
			],
		});
		expect(multi.nodes[0].branch).toBe("feat/x");
		expect(multi.nodes[0].issues).toEqual([156, 158]);
		expect(multi.nodes[1].issues).toEqual([]);
		const ser = serializeState(multi);
		expect(ser.ok).toBe(true);
		if (ser.ok) {
			const p = JSON.parse(ser.json);
			expect(p.nodes[0].branch).toBe("feat/x");
			expect(p.nodes[0].issues).toEqual([156, 158]);
		}

		const single = toDrawState({
			startedAt: 1,
			updatedAt: 2,
			ended: false,
			seq: 1,
			nodes: [
				{
					id: "A",
					title: "a",
					needs: [],
					state: "pending",
					tries: 0,
				},
			],
		});
		expect(single.nodes[0].branch).toBeUndefined();
		expect(single.nodes[0].issues).toBeUndefined();
		const s2 = serializeState(single);
		expect(s2.ok).toBe(true);
		if (s2.ok) {
			expect(s2.json).not.toContain('"branch"');
			expect(s2.json).not.toContain('"issues"');
		}
	});

	test("rejects payload over STATE_MAX_BYTES", () => {
		const fatTitle = "T".repeat(80);
		const nodes = Array.from({ length: 24 }, (_, i) => ({
			id: `Node${i}`,
			title: fatTitle,
			needs: [] as string[],
			state: "pending" as const,
			tries: 0,
			note: "N".repeat(160),
			tool: "t".repeat(40),
			agentId: "a".repeat(48),
		}));
		// pad error to push over if still under
		const draw = toDrawState({
			startedAt: 1,
			updatedAt: 2,
			ended: false,
			seq: 1,
			nodes,
			error: "E".repeat(200),
		});
		// Force oversize by stuffing many notes via direct mutate after — serialize must refuse > 64KiB
		const huge = {
			...draw,
			nodes: draw.nodes.map((n) => ({
				...n,
				// still within field caps; add many fake fields? serialize only known fields
			})),
		};
		// Build a deliberately oversized object by repeating nodes beyond caps in raw form
		const bloated = {
			v: 1 as const,
			seq: 1,
			startedAt: 1,
			updatedAt: 2,
			ended: false,
			nodes: Array.from({ length: 24 }, (_, i) => ({
				id: `Node${i}`,
				title: "x".repeat(80),
				needs: Array.from({ length: 23 }, (_, j) => `Node${j % 24}`),
				state: "pending" as const,
				tries: 0,
				note: "n".repeat(160),
				tool: "t".repeat(40),
				agentId: "a".repeat(48),
			})),
			// extra junk that serialize should not keep — but size of legitimate max may be under 64k
			error: "e".repeat(200),
		};
		// Ensure oversize: attach a large internal pad only if serialize walks unknown keys —
		// plan: reject if JSON length > STATE_MAX_BYTES after sanitize.
		const pad = "P".repeat(STATE_MAX_BYTES);
		const over = { ...bloated, error: pad.slice(0, 200), _pad: pad } as typeof bloated & {
			_pad: string;
		};
		// serializeState must measure the emitted JSON; if under, force by huge note after sanitize still capped.
		// So we test the explicit reject path by passing pre-sized string via a test helper path:
		const ser = serializeState(bloated);
		// bloated may be under 64KiB; construct guaranteed oversize by many nodes with max fields
		// Calculate: if still ok, call with synthetic oversize through repeated serialize of padded error only —
		// STATE_MAX_BYTES gate on final JSON string length.
		if (ser.ok && ser.json.length <= STATE_MAX_BYTES) {
			// Guaranteed reject: many max-field nodes (size check is last; count can exceed MAX_NODES)
			const giant = {
				v: 1 as const,
				seq: 1,
				startedAt: 1,
				updatedAt: 2,
				ended: false,
				nodes: Array.from({ length: 2000 }, (_, i) => ({
					id: `N${i}`,
					title: "x".repeat(80),
					needs: [] as string[],
					state: "pending" as const,
					tries: 0,
					note: "n".repeat(160),
					tool: "t".repeat(40),
					agentId: "a".repeat(48),
				})),
			};
			const bad = serializeState(giant as never);
			expect(bad.ok).toBe(false);
			if (!bad.ok) expect(bad.error).toMatch(/size|bytes/i);
		} else {
			expect(ser.ok).toBe(false);
		}
		void over;
		void huge;
	});
});
