import { describe, expect, test } from "bun:test";
import * as fs from "fs";
import * as os from "os";
import * as path from "path";
import {
	collectDiffSnapshot, defaultGitRunner, MAX_RUNNER_OUTPUT_BYTES, parseNameStatusZ, parseStatusPorcelainZ,
	type GitRunner,
} from "./diff_snapshot";

type Fake = { code?: number; stdout?: string };

function fakeGit(map: Record<string, Fake>): { run: GitRunner; calls: string[][] } {
	const calls: string[][] = [];
	const run: GitRunner = async (args, cwd) => {
		calls.push([...args]);
		const hit = map[`${cwd}::${args.join(" ")}`];
		return hit ? { code: hit.code ?? 0, stdout: hit.stdout ?? "", stderr: "" } : { code: 1, stdout: "", stderr: `unexpected: ${args.join(" ")}` };
	};
	return { run, calls };
}
/** One checkout whose base resolves to `base` and HEAD to `head`. */
const checkout = (dir: string, branch: string, extra: { ref?: string; committed?: string; status?: string } = {}): Record<string, Fake> => ({
	[`${dir}::rev-parse --abbrev-ref HEAD`]: { stdout: `${branch}\n` },
	[`${dir}::rev-parse --verify --end-of-options HEAD^{commit}`]: { stdout: "head\n" },
	[`${dir}::rev-parse --verify --end-of-options ${extra.ref ?? "dev"}^{commit}`]: { stdout: "base\n" },
	[`${dir}::diff --name-status -z --no-ext-diff --no-textconv base head --`]: { stdout: extra.committed ?? "" },
	[`${dir}::status --porcelain=v1 -z --untracked-files=all`]: { stdout: extra.status ?? "" },
});
const solo = { mode: "single-issue", branch: "issue-1", dir: "/wt", base: "dev" } as const;

describe("parsers", () => {
	test("status keeps renames, whitespace and newlines in paths exactly", () => {
		expect(parseStatusPorcelainZ(" M src/a.ts\0R  new name.ts\0old name.ts\0?? weird\npath.ts\0 D gone.ts\0MM both\0!! ignored\0", ["old name.ts"])).toEqual([
			{ path: "src/a.ts", change: "modified", area: "unstaged", preexisting: false },
			{ path: "new name.ts", change: "renamed", area: "staged", preexisting: true, oldPath: "old name.ts" },
			{ path: "weird\npath.ts", change: "added", area: "untracked", preexisting: false },
			{ path: "gone.ts", change: "deleted", area: "unstaged", preexisting: false },
			{ path: "both", change: "modified", area: "both", preexisting: false },
		]);
	});

	test("an unmerged, malformed or truncated status is never half-parsed", () => {
		for (const xy of ["DD", "AU", "UD", "UA", "DU", "AA", "UU"]) expect(parseStatusPorcelainZ(`${xy} conflicted\0`)).toBeNull();
		for (const broken of [" M\0", "R  only-new.ts\0", " M", "X  src/a.ts\0"]) expect(parseStatusPorcelainZ(broken)).toBeNull();
		expect(parseStatusPorcelainZ("")).toEqual([]);
	});

	test("name-status keeps both rename sides and refuses a truncated record", () => {
		expect(parseNameStatusZ("M\0src/a.ts\0R100\0old.ts\0new.ts\0D\0src/c.ts\0A\0b\0")).toEqual([
			{ path: "src/a.ts", change: "modified", area: "committed", preexisting: false },
			{ path: "new.ts", change: "renamed", area: "committed", preexisting: false, oldPath: "old.ts" },
			{ path: "src/c.ts", change: "deleted", area: "committed", preexisting: false },
			{ path: "b", change: "added", area: "committed", preexisting: false },
		]);
		expect(parseNameStatusZ("R100\0only-old.ts\0")).toBeNull();
	});
});

describe("collectDiffSnapshot", () => {
	test("each branch is read in its own checkout, with committed, uncommitted and earlier changes, and nothing is written", async () => {
		const { run, calls } = fakeGit({
			...checkout("/one", "feature/one", { committed: "M\0a.ts\0A\0committed.ts\0", status: " M a.ts\0?? b.ts\0" }),
			...checkout("/two", "feature/two"),
		});
		const snap = await collectDiffSnapshot({
			mode: "multi", baseline: { "/one": ["a.ts"] },
			branches: [{ branch: "feature/one", dir: "/one", base: "dev" }, { branch: "feature/two", dir: "/two", base: "dev" }],
		}, run);
		expect(snap).toMatchObject({ mode: "multi", status: "ok", targets: [{ branch: "feature/one", baseSha: "base", headSha: "head" }, { branch: "feature/two", entries: [] }] });
		expect(snap.targets[0]!.entries.map(e => `${e.area} ${e.change} ${e.path}${e.preexisting ? " before" : ""}`)).toEqual([
			"committed modified a.ts", "committed added committed.ts", "unstaged modified a.ts before", "untracked added b.ts",
		]);
		expect(new Set(calls.map(c => c[0]))).toEqual(new Set(["rev-parse", "status", "diff"]));
	});

	test("a merge request is its two published commits; the local checkout does not matter", async () => {
		const { run, calls } = fakeGit({
			"/repo::rev-parse --verify --end-of-options aaa^{commit}": { stdout: "aaa\n" },
			"/repo::rev-parse --verify --end-of-options bbb^{commit}": { stdout: "bbb\n" },
			"/repo::diff --name-status -z --no-ext-diff --no-textconv aaa bbb --": { stdout: "M\0src/x.ts\0R100\0old.ts\0new.ts\0" },
		});
		const spec = { mode: "mr", repo: "/repo", base: "aaa", head: "bbb" } as const;
		const snap = await collectDiffSnapshot(spec, run);
		expect(snap).toMatchObject({ status: "ok", targets: [{ entries: [{ path: "src/x.ts" }, { path: "new.ts", oldPath: "old.ts" }] }] });
		expect(calls.some(c => c[0] === "status")).toBe(false);
		expect(await collectDiffSnapshot({ ...spec, head: "ccc" }, run)).toMatchObject({ status: "unverifiable", reason: "mr-base-or-head-unverifiable" });
	});

	test("a checkout that is missing, on another branch or unreadable is reported with its cause", async () => {
		const cause = async (map: Record<string, Fake>, spec: Parameters<typeof collectDiffSnapshot>[0] = solo) => {
			const { status, reason } = await collectDiffSnapshot(spec, fakeGit(map).run);
			return `${status} ${reason}`;
		};
		const good = checkout("/wt", "issue-1");
		expect(await cause({})).toBe("missing worktree-missing");
		expect(await cause(checkout("/wt", "main"))).toBe("dirty branch-mismatch");
		expect(await cause({ ...good, "/wt::rev-parse --verify --end-of-options dev^{commit}": { code: 128 } })).toBe("unverifiable base-or-head-unverifiable");
		expect(await cause(checkout("/wt", "issue-1", { status: "UU conflicted\0" }))).toBe("unverifiable status-unverifiable");
		expect(await cause(checkout("/wt", "issue-1", { committed: "R100\0only-old.ts\0" }))).toBe("unverifiable base-diff-failed");
		const verify = { mode: "multi", branches: [{ branch: "verify/1", dir: "/wt", base: "dev", readOnly: true }] } as const;
		expect(await cause(good, { ...verify, branches: [...verify.branches] })).toBe("dirty verify-head-mismatch");
	});

	test("the worst branch gives the snapshot its status", async () => {
		const { run } = fakeGit({ ...checkout("/one", "one"), ...checkout("/two", "elsewhere") });
		const branches = ["one", "two", "three"].map(branch => ({ branch, dir: `/${branch}`, base: "dev" }));
		expect(await collectDiffSnapshot({ mode: "multi", branches }, run)).toMatchObject({
			status: "missing", reason: "worktree-missing", targets: [{ status: "ok" }, { reason: "branch-mismatch" }, { reason: "worktree-missing" }],
		});
	});
});

describe("defaultGitRunner", () => {
	async function withGitShim(body: string, run: (cwd: string) => Promise<void>) {
		const dir = fs.mkdtempSync(path.join(os.tmpdir(), "git-runner-shim-"));
		fs.writeFileSync(path.join(dir, "git"), `#!/bin/sh\n${body}\n`, { mode: 0o755 });
		const oldPath = process.env.PATH;
		process.env.PATH = `${dir}:${oldPath ?? ""}`;
		try {
			await run(dir);
		} finally {
			if (oldPath === undefined) delete process.env.PATH;
			else process.env.PATH = oldPath;
			fs.rmSync(dir, { recursive: true, force: true });
		}
	}

	test("output over the cap stops the producer and is not trusted", () =>
		withGitShim(`trap 'exit 0' TERM\nhead -c ${MAX_RUNNER_OUTPUT_BYTES + 1} /dev/zero\nsleep 1\n: > completed`, async cwd => {
			expect(await defaultGitRunner()(["status"], cwd)).toEqual({ code: 1, stdout: "", stderr: "output cap exceeded" });
			expect(fs.existsSync(path.join(cwd, "completed"))).toBe(false);
		}));

	test("reads take no locks and run nothing the repository configures", () =>
		withGitShim("printf '%s %s' \"$GIT_OPTIONAL_LOCKS\" \"$GIT_NO_LAZY_FETCH\"", async cwd => {
			expect(await defaultGitRunner()(["status"], cwd)).toMatchObject({ code: 0, stdout: "0 1" });
		}));
});
