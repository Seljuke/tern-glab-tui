import { beforeAll, describe, expect, test } from "bun:test";
import * as fs from "fs";
import * as os from "os";
import * as path from "path";
import { bindEditTool, bindMagicSplit, type EditMode } from "./edit_targets";
import { guardToolCall, type GuardPlace } from "./multi_guard";
import { outsideWriteError } from "./path_guard";
import { guardWorkerTool } from "./worker_guard";

/** Minimal EditTool stand-in for table tests (production binds real EditTool). */
class FakeEditTool {
	constructor(
		_s: { cwd: string },
		private mode?: EditMode,
	) {}
	approvalTargets(args: unknown): string[] {
		const a = (args || {}) as Record<string, unknown>;
		const source = this.mode === "apply_patch"
			? /^\*\*\* (?:Add|Update|Delete|Edit) File:\s+(\S+)/
			: /^@@:open\s+(\S+)/;
		const paths: string[] = [];
		for (const line of String(a.input ?? "").split(/\r?\n/)) {
			const match = source.exec(line);
			if (match) paths.push(match[1]!);
		}
		return paths;
	}
}

beforeAll(() => {
	bindEditTool(FakeEditTool as never);
	// Same shape as omp splitMagicSections: "# path\n- change"
	bindMagicSplit((input: string) => {
		const runs: { path: string; text: string }[] = [];
		let cur: { path: string; text: string } | null = null;
		for (const line of input.split(/\r?\n/)) {
			const h = line.match(/^#\s+(\S+)\s*$/);
			if (h) {
				if (cur) runs.push(cur);
				cur = { path: h[1]!, text: "" };
				continue;
			}
			if (cur) cur.text += line + "\n";
		}
		if (cur) runs.push(cur);
		return { runs, outside: "" };
	});
});

function fixture() {
	const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "swmg-")));
	const M = path.join(root, "main");
	const L = path.join(root, "main.worktrees", "issue-1");
	const B = path.join(root, "main.worktrees", "issue-2");
	fs.mkdirSync(L, { recursive: true });
	fs.mkdirSync(B, { recursive: true });
	fs.mkdirSync(M, { recursive: true });
	const dirLB = `${L}, ${B}`;
	const lead: GuardPlace = {
		kind: "lead",
		mainRepo: M,
		allowWorktrees: [L, B],
		dirLabel: dirLB,
		leadDir: L,
		editMode: "sloppy",
	};
	return { root, M, L, B, lead, dirLB };
}

describe("guardWorkerTool", () => {
	test("workers cannot use lead write allowances for host scratch or OMP artifacts", () => {
		const { B, root } = fixture();
		try {
			for (const target of [path.join(root, "scratch.ts"), "local://x.md", "local:x"]) {
				expect(guardWorkerTool(B, false, "write", { path: target }).action).toBe("block");
			}
		} finally {
			fs.rmSync(root, { recursive: true, force: true });
		}
	});

	test("relative edit targets are checked from the edit session cwd", () => {
		const { B, L, root } = fixture();
		try {
			const patch = (target: string) => ({
				input: `@@:open ${target}\n@@:find\na\n@@:rep\nb\n`,
			});
			expect(guardWorkerTool(B, false, "edit", patch("src/x.ts"), { cwd: L, mode: "sloppy" }).action).toBe("block");
			expect(guardWorkerTool(B, false, "edit", patch("src/x.ts"), { cwd: B, mode: "sloppy" }).action).toBe("none");
			expect(guardWorkerTool(B, false, "edit", patch(path.join(B, "src/x.ts")), { cwd: L, mode: "sloppy" }).action).toBe("none");
		} finally {
			fs.rmSync(root, { recursive: true, force: true });
		}
	});

	test("apply_patch moves must keep both source and destination in the worker checkout", () => {
		const { B, L, root } = fixture();
		try {
			const move = (destination: string) => guardWorkerTool(B, false, "edit", {
				input: `*** Begin Patch\n*** Update File: ${path.join(B, "a.ts")}\n*** Move to: ${destination}\n@@\n-a\n+b\n*** End Patch\n`,
			}, { cwd: L, mode: "apply_patch" });
			expect(move(path.join(B, "b.ts")).action).toBe("none");
			expect(move("b.ts").action).toBe("block");
		} finally {
			fs.rmSync(root, { recursive: true, force: true });
		}
	});

	test("magic edits must keep every section in the worker checkout", () => {
		const { B, L, root } = fixture();
		try {
			const own = `# ${path.join(B, "in.ts")}\n- keep\n`;
			const outside = `# ${path.join(L, "out.ts")}\n- edit\n`;
			const edit = (input: string) => guardWorkerTool(B, false, "edit", { input }, { cwd: L, mode: "magic" });
			expect(edit(own).action).toBe("none");
			expect(edit(own + outside).action).toBe("block");
		} finally {
			fs.rmSync(root, { recursive: true, force: true });
		}
	});

	test("worker grep and glob without a scope stay inside the checkout", () => {
		const { B, root } = fixture();
		try {
			for (const tool of ["grep", "glob"]) {
				expect(guardWorkerTool(B, false, tool)).toEqual({ action: "input", input: { path: B } });
				expect(guardWorkerTool(B, false, tool, { path: "" })).toEqual({ action: "input", input: { path: B } });
			}
		} finally {
			fs.rmSync(root, { recursive: true, force: true });
		}
	});
});

describe("guardToolCall (lead)", () => {
	test("non-verify lead writes under L and B; relative writes use L; M is refused", () => {
		const { lead, L, B, M, dirLB, root } = fixture();
		const rel = guardToolCall(lead, "write", { path: "src/x.ts" });
		expect(rel.action).toBe("input");
		if (rel.action === "input") expect(rel.input.path).toBe(path.join(L, "src/x.ts"));
		expect(guardToolCall(lead, "write", { path: path.join(L, "a") }).action).toBe("input");
		expect(guardToolCall(lead, "write", { path: path.join(B, "a") }).action).toBe("input");
		const m = guardToolCall(lead, "write", { path: path.join(M, "a") });
		expect(m.action).toBe("block");
		if (m.action === "block") {
			expect(m.reason).toBe(outsideWriteError(path.join(M, "a"), dirLB));
		}
		fs.rmSync(root, { recursive: true, force: true });
	});

	test("lead bash no cwd → L; cwd B allowed; cwd M refused", () => {
		const { lead, L, B, M, dirLB, root } = fixture();
		const def = guardToolCall(lead, "bash", {});
		expect(def.action).toBe("input");
		if (def.action === "input") expect(def.input.cwd).toBe(L);
		const b = guardToolCall(lead, "bash", { cwd: B });
		expect(b.action).toBe("input");
		const m = guardToolCall(lead, "bash", { cwd: M });
		expect(m).toEqual({
			action: "block",
			reason: `swarm: run commands in ${dirLB}.`,
		});
		fs.rmSync(root, { recursive: true, force: true });
	});

	test("lead treats local:x as a relative name but leaves local:// as an OMP URI", () => {
		const { lead, L, root } = fixture();
		try {
			expect(guardToolCall(lead, "write", { path: "local:x" })).toEqual({
				action: "input", input: { path: path.join(L, "local:x") },
			});
			expect(guardToolCall(lead, "write", { path: "local://x.md" })).toEqual({
				action: "input", input: { path: "local://x.md" },
			});
			expect(guardToolCall(lead, "read", { path: "agent:x" })).toEqual({
				action: "input", input: { path: path.join(L, "agent:x") },
			});
		} finally {
			fs.rmSync(root, { recursive: true, force: true });
		}
	});

	test("lead LSP resolves relative files for previews but blocks mutations", () => {
		const { lead, L, root } = fixture();
		try {
			const preview = { action: "rename", apply: false, file: "a.ts" };
			expect(guardToolCall(lead, "lsp", preview)).toEqual({
				action: "input", input: { ...preview, file: path.join(L, "a.ts") },
			});
			for (const input of [
				{ action: "rename", file: "a.ts" },
				{ action: "code_actions", apply: true },
				{ action: "request" },
			]) {
				expect(guardToolCall(lead, "lsp", input).action).toBe("block");
			}
		} finally {
			fs.rmSync(root, { recursive: true, force: true });
		}
	});

	test("verify-only lead blocks writes to L even when another worktree is listed first", () => {
		const { lead, L, B, root } = fixture();
		try {
			const verifyLead = { ...lead, allowWorktrees: [B, L], verifyOnlyWorktrees: [L] };
			for (const target of ["src/x.ts", path.join(L, "src/x.ts")]) {
				const result = guardToolCall(verifyLead, "write", { path: target });
				expect(result.action).toBe("block");
				if (result.action === "block") expect(result.reason).toContain("read-only");
			}
		} finally {
			fs.rmSync(root, { recursive: true, force: true });
		}
	});

	test("verify-only lead permits writes to a separate implementation worktree", () => {
		const { lead, L, B, root } = fixture();
		try {
			const target = path.join(B, "src/x.ts");
			expect(guardToolCall({ ...lead, verifyOnlyWorktrees: [L] }, "write", { path: target })).toEqual({
				action: "input",
				input: { path: target },
			});
		} finally {
			fs.rmSync(root, { recursive: true, force: true });
		}
	});

	test("verify-only lead blocks an edit that would move a file into L", () => {
		const { lead, L, B, root } = fixture();
		try {
			const result = guardToolCall({ ...lead, verifyOnlyWorktrees: [L], editMode: "apply_patch" }, "edit", {
				input: `*** Begin Patch\n*** Update File: ${path.join(B, "x.ts")}\n*** Move to: ${path.join(L, "x.ts")}\n@@\n-a\n+b\n*** End Patch\n`,
			});
			expect(result.action).toBe("block");
			if (result.action === "block") expect(result.reason).toContain("read-only");
		} finally {
			fs.rmSync(root, { recursive: true, force: true });
		}
	});

	test("verify-only lead blocks AST edits in L", () => {
		const { lead, L, root } = fixture();
		try {
			const result = guardToolCall({ ...lead, verifyOnlyWorktrees: [L] }, "ast_edit", { paths: "src" });
			expect(result.action).toBe("block");
			if (result.action === "block") expect(result.reason).toContain("read-only");
		} finally {
			fs.rmSync(root, { recursive: true, force: true });
		}
	});

	test("verify-only lead refuses an LSP rename in L with a read-only reason", () => {
		const { lead, L, root } = fixture();
		try {
			const result = guardToolCall({ ...lead, verifyOnlyWorktrees: [L] }, "lsp", { action: "rename", file: "x.ts" });
			expect(result.action).toBe("block");
			if (result.action === "block") expect(result.reason).toContain("read-only");
		} finally {
			fs.rmSync(root, { recursive: true, force: true });
		}
	});

	test("a mixed lead cannot edit a verify-only sibling but can edit its own checkout", () => {
		const { lead, L, B, root } = fixture();
		try {
			const mixedLead = { ...lead, allowWorktrees: [B, L], verifyOnlyWorktrees: [B] };
			for (const [target, action] of [
				[path.join(B, "a.ts"), "block"],
				[path.join(L, "a.ts"), "none"],
				["a.ts", "none"],
			]) {
				const result = guardToolCall(mixedLead, "edit", {
					input: `@@:open ${target}\n@@:find\na\n@@:rep\nb\n`,
				});
				expect(result.action).toBe(action);
				if (result.action === "block") expect(result.reason).toContain("read-only");
			}
			expect(guardToolCall(mixedLead, "write", { path: "a.ts" })).toEqual({
				action: "input",
				input: { path: path.join(L, "a.ts") },
			});
		} finally {
			fs.rmSync(root, { recursive: true, force: true });
		}
	});

	test("mixed verify mappings do not make an unmapped lead checkout writable", () => {
		const { lead, L, B, root } = fixture();
		try {
			const grouped = path.join(path.dirname(L), "group-1-3");
			fs.mkdirSync(grouped);
			const mixedLead = { ...lead, allowWorktrees: [grouped, B], verifyOnlyWorktrees: [B] };
			const result = guardToolCall(mixedLead, "write", { path: path.join(L, "a.ts") });
			expect(result.action).toBe("block");
			if (result.action === "block") expect(result.reason).toContain("outside your worktree");
		} finally {
			fs.rmSync(root, { recursive: true, force: true });
		}
	});

	test("verify-only lead pins relative reads and unscoped searches to L", () => {
		const { lead, L, root } = fixture();
		try {
			const verifyLead = { ...lead, verifyOnlyWorktrees: [L] };
			expect(guardToolCall(verifyLead, "read", { path: "src/x.ts:2-4" })).toEqual({
				action: "input",
				input: { path: path.join(L, "src/x.ts:2-4") },
			});
			expect(guardToolCall(verifyLead, "grep", { pattern: "needle" })).toEqual({
				action: "input",
				input: { path: L, pattern: "needle" },
			});
		} finally {
			fs.rmSync(root, { recursive: true, force: true });
		}
	});

	test("lead AST edits reject absent and empty scopes", () => {
		const { lead, root } = fixture();
		try {
			for (const input of [null, {}, { paths: [] }]) {
				expect(guardToolCall(lead, "ast_edit", input).action).toBe("block");
			}
		} finally {
			fs.rmSync(root, { recursive: true, force: true });
		}
	});
});
