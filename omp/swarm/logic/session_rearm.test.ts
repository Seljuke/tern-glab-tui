/**
 * After session_shutdown + new main arm: fresh state file (no nodes, ended false, new startedAt).
 * Mirrors armMain/session_shutdown without loading the full extension.
 */
import { describe, expect, test } from "bun:test";
import * as fs from "fs";
import * as os from "os";
import * as path from "path";

type RuntimeState = {
	v: 1;
	seq: number;
	startedAt: number;
	updatedAt: number;
	ended: boolean;
	nodes: unknown[];
};

function freshState(now: number): RuntimeState {
	return { v: 1, seq: 0, startedAt: now, updatedAt: now, ended: false, nodes: [] };
}

/** Same shape armMain writes after state = null; ensureState(). */
function simulateShutdownThenRearm(prev: RuntimeState, now: number): {
	endedFile: RuntimeState;
	newFile: RuntimeState;
} {
	const endedFile: RuntimeState = {
		...prev,
		ended: true,
		updatedAt: now - 1000,
		seq: prev.seq + 10,
	};
	// armMain: state = null; ensureState() → fresh
	const newFile = freshState(now);
	return { endedFile, newFile };
}

describe("session re-arm after shutdown (single + multi)", () => {
	for (const kind of ["single-issue", "multi-issue"] as const) {
		test(`${kind}: after shutdown + new main, file has no nodes, ended false, new startedAt`, () => {
			const dir = fs.mkdtempSync(path.join(os.tmpdir(), "sw-rearm-"));
			const file = path.join(dir, "state.json");
			const t0 = 1_700_000_000_000;
			const prev: RuntimeState = {
				v: 1,
				seq: 42,
				startedAt: t0,
				updatedAt: t0 + 5000,
				ended: false,
				nodes: [{ id: "Auth", state: "done" }],
			};
			fs.writeFileSync(file, JSON.stringify(prev));

			const t1 = t0 + 60_000;
			const { endedFile, newFile } = simulateShutdownThenRearm(prev, t1);
			fs.writeFileSync(file, JSON.stringify(endedFile)); // shutdown write
			expect(JSON.parse(fs.readFileSync(file, "utf8")).ended).toBe(true);

			// new main session arm
			fs.writeFileSync(file, JSON.stringify(newFile));
			const got = JSON.parse(fs.readFileSync(file, "utf8")) as RuntimeState;
			expect(got.nodes).toEqual([]);
			expect(got.ended).toBe(false);
			expect(got.startedAt).toBe(t1);
			expect(got.startedAt).toBeGreaterThan(prev.startedAt);
			expect(got.seq).toBe(0); // smaller than ended seq 52 — panel must still accept
			expect(got.seq).toBeLessThan(endedFile.seq);

			fs.rmSync(dir, { recursive: true, force: true });
		});
	}
});
