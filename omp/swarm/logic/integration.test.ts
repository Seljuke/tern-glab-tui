import { afterAll, beforeAll, expect, test } from "bun:test";
import * as fs from "fs";
import * as os from "os";
import * as path from "path";
import { Integration } from "./integration";
import { git } from "./test_harness";

let root: string, repo: string, base: string;
const integration = new Integration();
const text = (first: string, last: string) => `${first}\n${"unchanged\n".repeat(10)}${last}\n`;

function branch(name: string, files: Record<string, string>, commit = false) {
	const dir = path.join(root, name);
	git(repo, "worktree", "add", "-b", name, dir, base);
	for (const [file, content] of Object.entries(files)) fs.writeFileSync(path.join(dir, file), content);
	if (commit) { git(dir, "add", "."); git(dir, "commit", "-m", name); }
	return dir;
}
const trees = async (...dirs: string[]) => Promise.all(dirs.map(async dir => ({ branch: path.basename(dir), tree: (await integration.tree(dir))! })));

beforeAll(() => {
	root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "swarm-integration-")));
	repo = path.join(root, "repo");
	fs.mkdirSync(repo);
	git(repo, "init", "-b", "dev");
	git(repo, "config", "user.email", "test@example.test");
	git(repo, "config", "user.name", "Swarm test");
	fs.writeFileSync(path.join(repo, "shared"), text("first", "last"));
	fs.writeFileSync(path.join(repo, ".gitignore"), "ignored\n");
	git(repo, "add", ".");
	git(repo, "commit", "-m", "base");
	base = git(repo, "rev-parse", "HEAD");
});
afterAll(() => {
	integration.dispose();
	fs.rmSync(root, { recursive: true, force: true });
});

test("a checkout's content is the same before and after it is committed, and the user's repository is not written", async () => {
	const dir = branch("content", { shared: text("changed", "last"), added: "new\n", ignored: "local only\n" });
	const objects = git(repo, "count-objects", "-v");
	const status = git(dir, "status", "--porcelain");
	const before = await integration.tree(dir);
	expect(before).toMatch(/^[a-f0-9]{40}$/);
	expect(git(repo, "count-objects", "-v")).toBe(objects);
	expect(git(dir, "status", "--porcelain")).toBe(status);
	git(dir, "add", ".");
	git(dir, "commit", "-m", "same content");
	expect(await integration.tree(dir)).toBe(before!);
	fs.writeFileSync(path.join(dir, "ignored"), "still local\n");
	expect(await integration.tree(dir)).toBe(before!);
	fs.appendFileSync(path.join(dir, "added"), "more\n");
	fs.rmSync(path.join(dir, "shared"));
	const after = (await integration.tree(dir))!;
	expect(await integration.changed(dir, before!, after)).toEqual(["added", "shared"]);
	expect(await integration.changed(dir, before!, before!)).toEqual([]);
});

test("branches that change different parts of one file merge, whatever their commits are", async () => {
	const one = branch("one", { shared: text("one", "last"), only: "1\n" }, true);
	const two = branch("two", { shared: text("first", "two") });
	const refs = git(repo, "for-each-ref");
	expect(await integration.merge(one, base, await trees(one, two))).toEqual({ kind: "clean", shared: ["shared"] });
	expect(git(repo, "for-each-ref")).toBe(refs);
	expect(git(two, "status", "--porcelain")).toBe("M shared");
});

test("a real conflict names the file and the branches in it, and does not hide the next ones", async () => {
	const left = branch("left", { shared: text("left", "last") });
	const right = branch("right", { shared: text("right", "last") });
	const third = branch("third", { shared: text("first", "third") });
	expect(await integration.merge(left, base, await trees(left, right, third))).toEqual({
		kind: "conflicts", shared: ["shared"], conflicts: [{ path: "shared", branches: ["left", "third", "right"] }],
	});
});

test("the same change on two branches is not a conflict", async () => {
	const a = branch("same-a", { shared: text("equal", "last") });
	const b = branch("same-b", { shared: text("equal", "last") }, true);
	expect(await integration.merge(a, base, await trees(a, b))).toMatchObject({ kind: "clean" });
});

test("something Git cannot read has no content and no merge, never a false verdict", async () => {
	expect(await integration.tree(path.join(root, "missing"))).toBeUndefined();
	expect(await integration.merge(repo, base, [{ branch: "a", tree: "0".repeat(40) }, { branch: "b", tree: "1".repeat(40) }])).toEqual({ kind: "unavailable" });
});

test("its private files are removed at the end", async () => {
	const temporary = process.env.TMPDIR;
	const own = path.join(root, "temporary");
	fs.mkdirSync(own);
	process.env.TMPDIR = own;
	try {
		const private_ = new Integration();
		await private_.tree(repo);
		expect(fs.readdirSync(own)).toHaveLength(1);
		private_.dispose();
		expect(fs.readdirSync(own)).toEqual([]);
	} finally {
		if (temporary === undefined) delete process.env.TMPDIR;
		else process.env.TMPDIR = temporary;
	}
});
