import { describe, expect, test } from "bun:test";
import { spawnSync } from "child_process";
import * as fs from "fs";
import * as os from "os";
import * as path from "path";
import { cleanGitEnv } from "./git_env";
import { createWorktrees } from "./worktree_create";

function git(cwd: string, args: string[]) {
	const r = spawnSync("git", args, {
		cwd,
		env: cleanGitEnv(),
		encoding: "utf8",
	});
	if (r.status !== 0) {
		throw new Error(`git ${args.join(" ")}: ${r.stderr || r.stdout}`);
	}
	return r.stdout;
}

function snap(main: string) {
	return {
		porcelain: git(main, ["status", "--porcelain"]),
		branch: git(main, ["branch", "--show-current"]).trim(),
		worktrees: git(main, ["worktree", "list"]),
		branches: git(main, ["branch"]),
	};
}

function makeRepoWithSlowCheckoutHook(): { main: string; root: string; hookFlag: string } {
	const root = fs.mkdtempSync(path.join(os.tmpdir(), "sw-abort-"));
	const main = path.join(root, "main");
	fs.mkdirSync(main);
	git(main, ["init", "-b", "main"]);
	git(main, ["config", "user.email", "t@t"]);
	git(main, ["config", "user.name", "t"]);
	// Allow hooks in this test repo (git may skip hooks when core.hooksPath unset — default ok)
	fs.writeFileSync(path.join(main, "README"), "hi\n");
	git(main, ["add", "README"]);
	git(main, ["commit", "-m", "init"]);
	const hook = path.join(main, ".git", "hooks", "post-checkout");
	const hookFlag = path.join(main, ".git", "entered-checkout-hook");
	fs.writeFileSync(
		hook,
		`#!/bin/sh
	common=$(git rev-parse --path-format=absolute --git-common-dir) || exit 2
	touch "$common/entered-checkout-hook"
	exec sleep 2
`,
		{ mode: 0o755 },
	);
	return { main, root, hookFlag };
}

describe("createWorktrees abort / timeout cleanup", () => {
	test("abort during worktree add: branches and worktrees unchanged; plain refusal", async () => {
		const { main, root, hookFlag } = makeRepoWithSlowCheckoutHook();
		const before = snap(main);
		const ac = new AbortController();
		const pending = createWorktrees({
			mainRepo: main,
			baseBranch: "main",
			nodes: [{ branch: "feat/slow", issues: [1] }],
			signal: ac.signal,
			// short timeout still > abort
			timeoutMs: 120_000,
		});
		await new Promise((r) => setTimeout(r, 400));
		ac.abort();
		const r = await pending;
		expect(r.ok).toBe(false);
		if (!r.ok) {
			expect(r.error).toContain("[aborted]");
			expect(r.error.includes("\n")).toBe(false);
		}
		expect(fs.existsSync(hookFlag)).toBe(true);
		const after = snap(main);
		expect(after.worktrees).toBe(before.worktrees);
		expect(after.branches).toBe(before.branches);
		expect(after.branch).toBe("main");
		expect(fs.existsSync(path.join(`${main}.worktrees`, "issue-1"))).toBe(false);
		expect(fs.readdirSync(`${main}.worktrees`)).toEqual([]);
		fs.rmSync(root, { recursive: true, force: true });
	}, 60_000);

	test("timeout during worktree add: same cleanup as abort", async () => {
		const { main, root, hookFlag } = makeRepoWithSlowCheckoutHook();
		const before = snap(main);
		const r = await createWorktrees({
			mainRepo: main,
			baseBranch: "main",
			nodes: [{ branch: "feat/to", issues: [2] }],
			timeoutMs: 800, // worktree add uses this when set
		});
		expect(r.ok).toBe(false);
		if (!r.ok) {
			expect(r.error).toMatch(/\[timed out\]|\[aborted\]/);
			expect(r.error.includes("\n")).toBe(false);
		}
		expect(fs.existsSync(hookFlag)).toBe(true);
		const after = snap(main);
		expect(after.worktrees).toBe(before.worktrees);
		expect(after.branches).toBe(before.branches);
		expect(after.branch).toBe("main");
		expect(fs.existsSync(path.join(`${main}.worktrees`, "issue-2"))).toBe(false);
		expect(fs.readdirSync(`${main}.worktrees`)).toEqual([]);
		fs.rmSync(root, { recursive: true, force: true });
	}, 60_000);
});
