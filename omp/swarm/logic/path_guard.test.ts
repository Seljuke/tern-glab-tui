import { beforeAll, describe, expect, test } from "bun:test";
import * as fs from "fs";
import * as os from "os";
import * as path from "path";
import { bindEditTool, type EditMode } from "./edit_targets";
import {
	guardEditArgs,
	guardWritePath,
	rewriteReadPath,
	type Places,
} from "./path_guard";

class FakeEditTool {
	constructor(
		_s: { cwd: string },
		private mode?: EditMode,
	) {}
	approvalTargets(args: unknown): string[] {
		const a = (args || {}) as Record<string, unknown>;
		const mode = this.mode || "sloppy";
		if (mode === "replace" || mode === "magic") {
			const p = a.path != null ? String(a.path) : "";
			return p ? [p] : [];
		}
		if (mode === "patch") {
			const out: string[] = [];
			if (a.path != null) out.push(String(a.path));
			for (const e of Array.isArray(a.edits) ? a.edits : []) {
				const ren = (e as { rename?: string }).rename;
				if (ren) out.push(String(ren));
			}
			return out;
		}
		const input = String(a.input ?? "");
		if (mode === "apply_patch") {
			const paths: string[] = [];
			for (const line of input.split(/\r?\n/)) {
				const m = line.match(/^\*\*\* (?:Add|Update|Delete|Edit) File:\s+(\S+)/);
				if (m) paths.push(m[1]!);
				const mv = line.match(/^\*\*\* Move to:\s+(\S+)/);
				if (mv) paths.push(mv[1]!);
			}
			return paths;
		}
		if (mode === "hashline") {
			const paths: string[] = [];
			for (const line of input.split(/\r?\n/)) {
				const h = line.match(/^\[(.+?)#[0-9A-Fa-f]+\]\s*$/);
				if (h) paths.push(h[1]!);
				const mv = line.match(/^MV\s+(\S+)\s*$/);
				if (mv) paths.push(mv[1]!);
			}
			return paths;
		}
		const paths: string[] = [];
		for (const line of input.split(/\r?\n/)) {
			const m = line.match(/^@@:open\s+(\S+)/);
			if (m) paths.push(m[1]!);
		}
		return paths;
	}
}

beforeAll(() => bindEditTool(FakeEditTool as never));

function mkFixture() {
	const root = fs.mkdtempSync(path.join(os.tmpdir(), "swpg-"));
	const main = path.join(root, "main");
	const wt = path.join(root, "main.worktrees", "issue-1");
	const other = path.join(root, "main.worktrees", "issue-2");
	fs.mkdirSync(wt, { recursive: true });
	fs.mkdirSync(other, { recursive: true });
	fs.mkdirSync(main, { recursive: true });
	const places = (allow: string[] = [wt]): Places => ({
		allowWorktrees: allow,
		mainRepo: main,
		dirLabel: allow.join(", ") || wt,
	});
	return { root, main, wt, other, places };
}

describe("path guards", () => {
	test("basics", () => {
		const { wt, main, places, root } = mkFixture();
		expect(rewriteReadPath("a.ts", "/wt")).toBe("/wt/a.ts");
		expect(guardWritePath(path.join(wt, "ok.ts"), places()).ok).toBe(true);
		expect(guardWritePath(path.join(main, "secret"), places()).ok).toBe(false);
		const g = guardEditArgs(
			{ input: `@@:open ${path.join(wt, "a.py")}\n@@:find\na\n@@:rep\nb\n` },
			places(),
			"sloppy",
		);
		expect(g.ok).toBe(true);
		fs.rmSync(root, { recursive: true, force: true });
	});
});
