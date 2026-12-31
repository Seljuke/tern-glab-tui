import { expect, test } from "bun:test";
import * as fs from "fs";
import * as os from "os";
import * as path from "path";
import { guardWorkerTool } from "./worker_guard";

function withWorkerTree(run: (worktree: string, sibling: string) => void) {
	const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "swarm-path-")));
	const worktree = path.join(root, "issue-7");
	const sibling = path.join(root, "issue-70");
	try {
		fs.mkdirSync(worktree);
		fs.mkdirSync(sibling);
		fs.writeFileSync(path.join(worktree, "tracked.ts"), "const tracked = true;\n");
		fs.writeFileSync(path.join(sibling, "outside.ts"), "const outside = true;\n");
		run(worktree, sibling);
	} finally {
		fs.rmSync(root, { recursive: true, force: true });
	}
}

test("worker searches pin every scope, retaining a glob and a line range", () => withWorkerTree((tree, sibling) => {
	const guard = (name: string, path?: string) => guardWorkerTool(tree, true, name, { path });
	expect(guard("find")).toMatchObject({ input: { path: tree } });
	expect(guard("read", "tracked.ts:1")).toMatchObject({ input: { path: `${tree}/tracked.ts:1` } });
	expect(guard("grep", "tracked.ts:1; *.{ts,tsx}")).toMatchObject({
		input: { path: `${tree}/tracked.ts:1;${tree}/**/*.{ts,tsx}` },
	});
	for (const target of [
		`tracked.ts;${sibling}/outside.ts`, `tracked.ts,${sibling}/outside.ts`, `tracked.ts ${sibling}/outside.ts`,
		"..\\issue-70\\*.ts", "ssh://host/file", "local:/private",
	]) {
		expect(guard("grep", target).action).toBe("block");
		expect(guard("glob", target).action).toBe("block");
	}
}));

test("worker paths reject escapes through links and alternate selector spellings", () => withWorkerTree((tree, sibling) => {
	fs.symlinkSync(sibling, path.join(tree, "elsewhere"));
	fs.symlinkSync(path.join(sibling, "outside.ts"), path.join(tree, "tracked.ts:1"));
	fs.symlinkSync(path.join(sibling, "missing.ts"), path.join(tree, "dangling"));
	fs.writeFileSync(path.join(tree, ".git"), "gitdir: sibling\n");
	fs.symlinkSync(path.join(tree, ".git"), path.join(tree, "metadata"));
	for (const [tool, input] of [
		["read", { path: "tracked.ts:1" }], ["find", { path: "elsewhere" }],
		["glob", { path: "elsewhere/**/*.ts" }], ["read", { path: "elsewhere/outside.ts" }],
		["write", { path: "elsewhere/new/child" }], ["write", { path: "dangling" }],
		["write", { path: "metadata" }], ["write", { path: ".git" }],
		["write", { path: `file://${tree}/tracked.ts` }], ["write", { path: "proc://viewer/kill" }],
		["write", { path: path.join(sibling, "outside.ts") }], ["ast_edit", { paths: ["elsewhere/outside.ts"] }],
	] as const) expect(guardWorkerTool(tree, false, tool, input).action).toBe("block");
	const aliasedCwd = guardWorkerTool(tree, false, "bash", { cwd: "elsewhere/..", command: "pwd" });
	expect(aliasedCwd).toMatchObject({ action: "block", reason: expect.stringContaining(tree) });
}));

test("structural writes can target known local files but not an unchecked recursive scope", () => withWorkerTree((tree) => {
	const ops = [{ pat: "true", out: "false" }];
	expect(guardWorkerTool(tree, false, "ast_edit", { paths: ["tracked.ts"], ops })).toMatchObject({
		input: { paths: [path.join(tree, "tracked.ts")], ops },
	});
	expect(guardWorkerTool(tree, false, "ast_edit", { paths: ["**/*.ts"], ops }).action).toBe("block");
	expect(guardWorkerTool(tree, true, "ast_edit", { paths: ["tracked.ts"], ops }).action).toBe("block");
}));
