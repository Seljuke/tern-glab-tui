/**
 * Real omp EditTool + splitMagicSections + our editApprovalTargets (MV dests).
 * Loads packages via one cold `omp -e` (bun test does not resolve @oh-my-pi/*).
 */
import { beforeAll, describe, expect, test } from "bun:test";
import { spawnSync } from "child_process";
import * as fs from "fs";
import * as os from "os";
import * as path from "path";
import { fileURLToPath } from "url";

const OMP = process.env.OMP_BIN || "omp";
const HERE = path.dirname(fileURLToPath(import.meta.url));
const CONTENT = `# Install
[dependencies]
*** Update File: fake.ts
[a.py#A1B2]
MV a b
`;

/** Cold omp start can exceed 2 minutes; one process for all modes. */
const OMP_COLD_MS = 240_000;

const root = fs.mkdtempSync(path.join(os.tmpdir(), "sw-real-edit-"));
const wt = path.join(root, "wt");
const outside = path.join(root, "out");
fs.mkdirSync(wt, { recursive: true });
fs.mkdirSync(outside, { recursive: true });
const inside = path.join(wt, "ok.ts");
const bad = path.join(outside, "nope.ts");
const moved = path.join(outside, "moved.ts");

type ModeSpec = {
	/** Key in the JSON result (and EditTool mode name when different from label). */
	key: string;
	label: string;
	/** EditTool mode string passed to editApprovalTargets. */
	mode: string;
	args: Record<string, unknown>;
	mustInclude: string[];
};

const modeSpecs: ModeSpec[] = [
	{
		key: "sloppy",
		label: "sloppy",
		mode: "sloppy",
		args: {
			input:
				`@@:open ${inside}\n@@:find\na\n@@:rep\n${CONTENT}\n` +
				`@@:open ${bad}\n@@:find\nx\n@@:rep\ny\n`,
		},
		mustInclude: [bad],
	},
	{
		key: "hashline",
		label: "hashline",
		mode: "hashline",
		args: {
			input: `[${inside}#ABCD]\n+${CONTENT}\nMV ${bad}\n`,
		},
		mustInclude: [bad],
	},
	{
		key: "hashline-relative-mv",
		label: "hashline-relative-mv",
		mode: "hashline",
		args: {
			input: `[${inside}#ABCD]\n+x\nMV ../out/rel-dest.ts\n`,
		},
		mustInclude: [path.resolve(wt, "../out/rel-dest.ts")],
	},
	{
		key: "apply_patch",
		label: "apply_patch",
		mode: "apply_patch",
		args: {
			input:
				`*** Begin Patch\n*** Update File: ${inside}\n@@\n-a\n+${CONTENT}\n` +
				`*** Update File: ${bad}\n*** Move to: ${moved}\n@@\n-a\n+b\n*** End Patch\n`,
		},
		mustInclude: [bad, moved],
	},
	{
		key: "replace",
		label: "replace",
		mode: "replace",
		args: {
			path: inside,
			oldText: "a",
			newText: CONTENT,
		},
		mustInclude: [inside],
	},
	{
		key: "patch",
		label: "patch",
		mode: "patch",
		args: {
			path: inside,
			edits: [
				{ oldText: "a", newText: CONTENT },
				{ oldText: "b", newText: "c", rename: bad },
			],
		},
		mustInclude: [bad],
	},
	{
		key: "magic",
		label: "magic",
		mode: "magic",
		args: {
			input: `# ${inside}\n- change with ${CONTENT.split("\n")[0]}\n# ${bad}\n- outside\n`,
		},
		mustInclude: [bad],
	},
];

type BatchResult = {
	editToolType: string;
	splitType: string;
	byMode: Record<string, string[]>;
};

let batch: BatchResult | null = null;
let batchError: string | null = null;

function runAllModesOnce(): BatchResult {
	const editMod = path.join(HERE, "edit_targets.ts");
	const cases = modeSpecs.map((m) => ({
		key: m.key,
		mode: m.mode,
		args: m.args,
	}));
	const code = `
import { EditTool } from "@oh-my-pi/pi-coding-agent/edit";
import { splitMagicSections } from "@oh-my-pi/pi-coding-agent/edit/magic-sections";
import { bindEditTool, bindMagicSplit, editApprovalTargets } from ${JSON.stringify(editMod)};
bindEditTool(EditTool);
bindMagicSplit(splitMagicSections);
const cwd = ${JSON.stringify(wt)};
const cases = ${JSON.stringify(cases)};
const byMode = {};
for (const c of cases) {
  byMode[c.key] = editApprovalTargets(c.args, cwd, c.mode);
}
console.log(JSON.stringify({
  editToolType: typeof EditTool,
  splitType: typeof splitMagicSections,
  byMode,
}));
`;
	const r = spawnSync(OMP, ["-e", code], {
		encoding: "utf8",
		env: { ...process.env, BUN_BE_BUN: "1" },
		timeout: OMP_COLD_MS,
	});
	if (r.status !== 0) {
		const err = (r.stderr || "") + (r.error ? String(r.error) : "") + (r.stdout || "");
		throw new Error(`omp -e failed: ${err.trim() || `exit ${r.status}`}`);
	}
	const line = (r.stdout || "").trim().split("\n").filter(Boolean).pop() || "{}";
	const parsed = JSON.parse(line) as BatchResult;
	if (!parsed || typeof parsed.byMode !== "object" || parsed.byMode === null) {
		throw new Error(`omp -e returned unexpected JSON: ${line.slice(0, 500)}`);
	}
	return parsed;
}

describe("real EditTool + swarm editApprovalTargets (MV dests)", () => {
	beforeAll(() => {
		try {
			batch = runAllModesOnce();
			batchError = null;
		} catch (e) {
			batch = null;
			batchError = e instanceof Error ? e.message : String(e);
		}
	}, OMP_COLD_MS);

	function requireBatch(): BatchResult {
		if (batchError) {
			throw new Error(batchError);
		}
		if (!batch) {
			throw new Error("omp -e batch result missing");
		}
		return batch;
	}

	test(
		"omp resolves EditTool",
		() => {
			const b = requireBatch();
			expect(b.editToolType).toBe("function");
			expect(b.splitType).toBe("function");
		},
		10_000,
	);

	for (const m of modeSpecs) {
		test(
			`${m.label}: destination paths are targets (fail if missing)`,
			() => {
				const b = requireBatch();
				const targets = b.byMode[m.key];
				expect(Array.isArray(targets)).toBe(true);
				expect(targets!.length).toBeGreaterThan(0);
				for (const d of m.mustInclude) {
					const hit = targets!.some(
						(t) =>
							t === d ||
							path.resolve(t) === path.resolve(d) ||
							t.endsWith(path.basename(d)),
					);
					expect(hit).toBe(true);
				}
			},
			10_000,
		);
	}

	test("cleanup", () => {
		fs.rmSync(root, { recursive: true, force: true });
	});
});
