import { describe, expect, test } from "bun:test";
import { spawnSync } from "child_process";
import * as fs from "fs";
import * as os from "os";
import * as path from "path";
import { cleanGitEnv } from "./git_env";
import { createWorktrees, isReusableSwarmWorktree } from "./worktree_create";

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

function makeRepo(): { main: string; root: string } {
	const root = fs.mkdtempSync(path.join(os.tmpdir(), "sw-wt-"));
	const main = path.join(root, "main");
	fs.mkdirSync(main);
	git(main, ["init", "-b", "main"]);
	git(main, ["config", "user.email", "t@t"]);
	git(main, ["config", "user.name", "t"]);
	fs.writeFileSync(path.join(main, "README"), "hi\n");
	git(main, ["add", "README"]);
	git(main, ["commit", "-m", "init"]);
	return { main, root };
}

function makeSwarmRepo() {
	const { main, root } = makeRepo();
	const fork = git(main, ["rev-parse", "HEAD"]).trim();
	git(main, ["commit", "--allow-empty", "-m", "production"]);
	const dev = git(main, ["commit-tree", `${fork}^{tree}`, "-p", fork, "-m", "DEV"]).trim();
	git(main, ["update-ref", "refs/remotes/origin/dev", dev]);
	git(main, ["update-ref", "refs/remotes/origin/prod", "HEAD"]);
	const lead = path.join(`${main}.worktrees`, "issue-1");
	git(main, ["worktree", "add", "-b", "issue/1", lead, dev]);
	return { main, root, lead, dev };
}

async function withGitBoundary<T>(
	root: string, script: string, variables: Record<string, string>, run: () => Promise<T>,
): Promise<T> {
	const bin = path.join(root, "bin");
	fs.mkdirSync(bin);
	fs.writeFileSync(path.join(bin, "git"), script, { mode: 0o755 });
	const env = { PATH: `${bin}:${process.env.PATH ?? ""}`, ...variables };
	const saved = Object.entries(env).map(([key, value]) => {
		const previous = process.env[key];
		process.env[key] = value;
		return [key, previous] as const;
	});
	try {
		return await run();
	} finally {
		for (const [key, value] of saved) {
			if (value === undefined) delete process.env[key];
			else process.env[key] = value;
		}
	}
}

describe("isReusableSwarmWorktree", () => {
	test("only issue-N under main.worktrees", () => {
		const main = "/repo/main";
		expect(isReusableSwarmWorktree("/repo/main.worktrees/issue-1", main)).toBe(true);
		expect(isReusableSwarmWorktree("/repo/main", main)).toBe(false);
		expect(isReusableSwarmWorktree("/repo/main.worktrees/dev", main)).toBe(false);
	});
});

describe("verify-only worktrees (Task 3)", () => {
	test("verify-only creates detached worktree from base, never a branch", async () => {
		const { main, root } = makeRepo();
		const baseSha = git(main, ["rev-parse", "main"]).trim();
		const r = await createWorktrees({
			mainRepo: main,
			baseBranch: "main",
			nodes: [{ branch: "verify/158", issues: [158], verifyOnly: true }],
		});
		expect(r.ok).toBe(true);
		if (r.ok) {
			const m = r.mappings[0]!;
			expect(m.verifyOnly).toBe(true);
			expect(m.detached).toBe(true);
			expect(m.realBranch).toBe("");
			expect(m.dir).toBe(path.join(`${main}.worktrees`, "verify-158"));
			expect(git(m.dir, ["rev-parse", "HEAD"]).trim()).toBe(baseSha);
			expect(git(m.dir, ["branch", "--show-current"]).trim()).toBe("");
		}
		expect(git(main, ["branch", "--list", "verify/158"]).trim()).toBe("");
		fs.rmSync(root, { recursive: true, force: true });
	});

	test("verify-only never reuses an existing dirty branch worktree", async () => {
		const { main, root } = makeRepo();
		const dirtyDir = path.join(`${main}.worktrees`, "issue-158");
		git(main, ["worktree", "add", "-b", "issue/158", dirtyDir, "main"]);
		fs.writeFileSync(path.join(dirtyDir, "dirty.txt"), "x");
		const r = await createWorktrees({
			mainRepo: main,
			baseBranch: "main",
			nodes: [{ branch: "verify/158", issues: [158], verifyOnly: true }],
		});
		expect(r.ok).toBe(true);
		if (r.ok) {
			const m = r.mappings[0]!;
			expect(m.detached).toBe(true);
			expect(m.dir).toBe(path.join(`${main}.worktrees`, "verify-158"));
			expect(fs.existsSync(path.join(dirtyDir, "dirty.txt"))).toBe(true);
		}
		fs.rmSync(root, { recursive: true, force: true });
	});

	test("verify-only refuses a branched worktree already at verify-<iid>", async () => {
		const { main, root } = makeRepo();
		const dir = path.join(`${main}.worktrees`, "verify-158");
		git(main, ["worktree", "add", "-b", "feat/stale", dir, "main"]);
		const before = snap(main);
		const r = await createWorktrees({
			mainRepo: main,
			baseBranch: "main",
			nodes: [{ branch: "verify/158", issues: [158], verifyOnly: true }],
		});
		expect(r.ok).toBe(false);
		if (!r.ok) expect(r.error).toContain("verify-only");
		expect(snap(main).worktrees).toBe(before.worktrees);
		fs.rmSync(root, { recursive: true, force: true });
	});

	test("mixed verify-only + implementable on one branch refused", async () => {
		const { main, root } = makeRepo();
		const r = await createWorktrees({
			mainRepo: main,
			baseBranch: "main",
			nodes: [
				{ branch: "feat/a", issues: [156] },
				{ branch: "feat/a", issues: [158], verifyOnly: true },
			],
		});
		expect(r.ok).toBe(false);
		if (!r.ok) expect(r.error).toContain("verify-only");
		expect(fs.existsSync(path.join(`${main}.worktrees`, "issue-156"))).toBe(false);
		fs.rmSync(root, { recursive: true, force: true });
	});
});

describe("createWorktrees real git", () => {
	test("two wts; main branch unchanged", async () => {
		const { main, root } = makeRepo();
		const before = snap(main);
		const r = await createWorktrees({
			mainRepo: main,
			baseBranch: "main",
			nodes: [
				{ branch: "feat/a", issues: [10] },
				{ branch: "feat/b", issues: [20] },
			],
		});
		expect(r.ok).toBe(true);
		const after = snap(main);
		expect(after.porcelain).toBe(before.porcelain);
		expect(after.branch).toBe(before.branch);
		fs.rmSync(root, { recursive: true, force: true });
	});

	test("branch on main checkout not reused", async () => {
		const { main, root } = makeRepo();
		git(main, ["checkout", "-b", "dev"]);
		const before = snap(main);
		const r = await createWorktrees({
			mainRepo: main,
			baseBranch: "main",
			nodes: [{ branch: "dev", issues: [1] }],
		});
		expect(r.ok).toBe(false);
		if (!r.ok) {
			expect(r.error).toBe('branch "dev" already exists; choose another name');
		}
		expect(snap(main).worktrees).toBe(before.worktrees);
		expect(snap(main).branch).toBe("dev");
		fs.rmSync(root, { recursive: true, force: true });
	});

	test("junk dir blocks create and leaves no orphan branch", async () => {
		const { main, root } = makeRepo();
		const junk = path.join(`${main}.worktrees`, "issue-7");
		fs.mkdirSync(junk, { recursive: true });
		fs.writeFileSync(path.join(junk, "x"), "1");
		const before = snap(main);
		const r = await createWorktrees({
			mainRepo: main,
			baseBranch: "main",
			nodes: [{ branch: "feat/x", issues: [7] }],
		});
		expect(r.ok).toBe(false);
		if (!r.ok) {
			expect(r.error).toContain("already exists and is not a worktree");
		}
		expect(snap(main).branches).toBe(before.branches);
		expect(snap(main).branch).toBe("main");
		fs.rmSync(root, { recursive: true, force: true });
	});

	test("preflight refuses without creating first wt", async () => {
		const { main, root } = makeRepo();
		git(main, ["branch", "feat/taken"]);
		const before = snap(main);
		const r = await createWorktrees({
			mainRepo: main,
			baseBranch: "main",
			nodes: [
				{ branch: "feat/new", issues: [1] },
				{ branch: "feat/taken", issues: [2] },
			],
		});
		expect(r.ok).toBe(false);
		expect(snap(main).worktrees).toBe(before.worktrees);
		expect(fs.existsSync(path.join(`${main}.worktrees`, "issue-1"))).toBe(false);
		fs.rmSync(root, { recursive: true, force: true });
	});

	test("lead rename: flag is current name, plan is wanted name", async () => {
		const { main, root } = makeRepo();
		// plan issues [156] → dirName issue-156
		const leadDir = path.join(`${main}.worktrees`, "issue-156");
		git(main, ["worktree", "add", "-b", "issue/156", leadDir, "main"]);
		const before = snap(main);
		const r = await createWorktrees({
			mainRepo: main,
			baseBranch: "main",
			nodes: [
				{ branch: "fix/lockfile-cves", issues: [156] },
				{ branch: "other/y", issues: [200] },
			],
			leadBranchRename: true,
			leadBranch: "issue/156",
			leadDir,
		});
		expect(r.ok).toBe(true);
		if (r.ok) {
			const lead = r.mappings.find((m) => m.plannedBranch === "fix/lockfile-cves");
			expect(lead?.dir).toBe(path.resolve(leadDir));
			expect(lead?.realBranch).toBe("fix/lockfile-cves");
			expect(lead?.note).toContain("renamed");
			expect(git(leadDir, ["branch", "--show-current"]).trim()).toBe("fix/lockfile-cves");
		}
		expect(snap(main).branch).toBe(before.branch);
		expect(snap(main).branch).toBe("main");
		fs.rmSync(root, { recursive: true, force: true });
	});

	test("lead rename skipped when dirty: keep flag name, plan still ok", async () => {
		const { main, root } = makeRepo();
		const leadDir = path.join(`${main}.worktrees`, "issue-156");
		git(main, ["worktree", "add", "-b", "issue/156", leadDir, "main"]);
		fs.writeFileSync(path.join(leadDir, "dirt"), "x");
		const before = snap(main);
		const r = await createWorktrees({
			mainRepo: main,
			baseBranch: "main",
			nodes: [{ branch: "fix/lockfile-cves", issues: [156] }],
			leadBranchRename: true,
			leadBranch: "issue/156",
			leadDir,
		});
		expect(r.ok).toBe(true);
		if (r.ok) {
			const lead = r.mappings[0]!;
			expect(lead.realBranch).toBe("issue/156");
			expect(lead.note).toContain("kept lead branch name");
			expect(git(leadDir, ["branch", "--show-current"]).trim()).toBe("issue/156");
		}
		expect(snap(main).branch).toBe(before.branch);
		fs.rmSync(root, { recursive: true, force: true });
	});

	test("lead rename skipped when ahead of base: keep flag name", async () => {
		const { main, root } = makeRepo();
		const leadDir = path.join(`${main}.worktrees`, "issue-156");
		git(main, ["worktree", "add", "-b", "issue/156", leadDir, "main"]);
		fs.writeFileSync(path.join(leadDir, "extra"), "e");
		git(leadDir, ["add", "extra"]);
		git(leadDir, ["commit", "-m", "ahead"]);
		const r = await createWorktrees({
			mainRepo: main,
			baseBranch: "main",
			nodes: [{ branch: "fix/lockfile-cves", issues: [156] }],
			leadBranchRename: true,
			leadBranch: "issue/156",
			leadDir,
		});
		expect(r.ok).toBe(true);
		if (r.ok) {
			expect(r.mappings[0]!.realBranch).toBe("issue/156");
			expect(r.mappings[0]!.note).toContain("ahead");
		}
		expect(snap(main).branch).toBe("main");
		fs.rmSync(root, { recursive: true, force: true });
	});

	test("after rename, other worktrees still from base; main stays main", async () => {
		const { main, root } = makeRepo();
		const leadDir = path.join(`${main}.worktrees`, "issue-1");
		git(main, ["worktree", "add", "-b", "issue/1", leadDir, "main"]);
		const r = await createWorktrees({
			mainRepo: main,
			baseBranch: "main",
			nodes: [
				{ branch: "feat/lead", issues: [1] },
				{ branch: "feat/other", issues: [2] },
			],
			leadBranchRename: true,
			leadBranch: "issue/1",
			leadDir,
		});
		expect(r.ok).toBe(true);
		if (r.ok) {
			const other = r.mappings.find((m) => m.plannedBranch === "feat/other");
			expect(other).toBeTruthy();
			expect(fs.existsSync(other!.dir)).toBe(true);
		}
		expect(snap(main).branch).toBe("main");
		fs.rmSync(root, { recursive: true, force: true });
	});

	for (const verifyOnly of [false, true]) {
		test(`failed ${verifyOnly ? "detached" : "attached"} add preserves a checkout registered after preflight`, async () => {
			const { main, root } = makeRepo();
			const competingName = verifyOnly ? "verify-2" : "issue-2";
			const competingDir = path.join(`${main}.worktrees`, competingName);
			// The first add's hook registers another checkout before the second add can start.
			fs.writeFileSync(path.join(main, ".git", "hooks", "post-checkout"), `#!/bin/sh
case "$PWD" in
	*/issue-1)
		common=$(git rev-parse --path-format=absolute --git-common-dir) || exit 2
		competing="\${common%/.git}.worktrees/${competingName}"
		if [ ! -e "$competing/.git" ]; then
			git -c core.hooksPath=/dev/null worktree add -b competitor/2 "$competing" "$2" || exit $?
			printf 'independent work\\n' > "$competing/user-work"
		fi
		;;
esac
`, { mode: 0o755 });
			try {
				const result = await createWorktrees({
					mainRepo: main,
					baseBranch: "main",
					nodes: [{ branch: "topic/1", issues: [1] }, { branch: "topic/2", issues: [2], verifyOnly }],
				});
				expect(result).toMatchObject({ ok: false, error: expect.stringContaining("topic/2") });
				expect(git(main, ["worktree", "list", "--porcelain"])).toContain(`worktree ${competingDir}\n`);
				expect(git(competingDir, ["symbolic-ref", "HEAD"]).trim()).toBe("refs/heads/competitor/2");
				expect(fs.readFileSync(path.join(competingDir, "user-work"), "utf8")).toBe("independent work\n");
				expect(git(main, ["branch", "--list", "topic/2"]).trim()).toBe("");
			} finally {
				fs.rmSync(root, { recursive: true, force: true });
			}
		});
	}

	test("failed checkout setup does not remove an unowned directory at the registered path", async () => {
		const { main, root } = makeRepo();
		const attempted = path.join(root, "attempted-setup");
		// Move the initializing checkout out of the way while its registry entry still exists.
		fs.writeFileSync(path.join(main, ".git", "hooks", "post-checkout"), `#!/bin/sh
destination="$PWD"
common=$(git rev-parse --path-format=absolute --git-common-dir) || exit 2
printf '%s' "$destination" > "\${common%/main/.git}/attempted-setup"
mv "$destination" "$destination.initializing" || exit 2
mkdir "$destination" || exit 2
(
	unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR
	cd "$destination" || exit 2
	git init -b independent && printf 'unowned file\\n' > user-work && git add user-work &&
		git -c user.name=Independent -c user.email=independent@example.test commit -m independent
) || exit 2
exit 1
`, { mode: 0o755 });
		try {
			const result = await createWorktrees({
				mainRepo: main,
				baseBranch: "main",
				nodes: [{ branch: "topic/3", issues: [3] }],
			});
			expect(result).toMatchObject({ ok: false, error: expect.stringContaining("topic/3") });
			const dir = fs.readFileSync(attempted, "utf8");
			expect(fs.readFileSync(path.join(dir, "user-work"), "utf8")).toBe("unowned file\n");
			expect(git(dir, ["branch", "--show-current"]).trim()).toBe("independent");
			expect(git(main, ["branch", "--list", "topic/3"]).trim()).toBe("");
		} finally {
			fs.rmSync(root, { recursive: true, force: true });
		}
	});

	test("a losing add cannot delete a branch created and checked out by another operation", async () => {
		const { main, root } = makeRepo();
		const competingDir = path.join(`${main}.worktrees`, "issue-9");
		const requested = path.join(`${main}.worktrees`, "issue-3");
		// This checkout happens while the requested directory is being initialized.
		fs.writeFileSync(path.join(main, ".git", "hooks", "post-checkout"), `#!/bin/sh
common=$(git rev-parse --path-format=absolute --git-common-dir) || exit 2
git -c core.hooksPath=/dev/null worktree add -b topic/3 "\${common%/.git}.worktrees/issue-9" "$2"
`, { mode: 0o755 });
		try {
			const result = await createWorktrees({
				mainRepo: main,
				baseBranch: "main",
				nodes: [{ branch: "topic/3", issues: [3] }],
			});
			expect(result).toMatchObject({ ok: false, error: expect.stringContaining("topic/3") });
			expect(git(competingDir, ["symbolic-ref", "HEAD"]).trim()).toBe("refs/heads/topic/3");
			expect(git(competingDir, ["rev-parse", "HEAD"]).trim()).toBe(git(main, ["rev-parse", "HEAD"]).trim());
			expect(fs.existsSync(requested)).toBe(false);
		} finally {
			fs.rmSync(root, { recursive: true, force: true });
		}
	});

	test("a failed add cannot rename the lead from a refused plan", async () => {
		const { main, root } = makeRepo();
		const lead = path.join(`${main}.worktrees`, "issue-1");
		git(main, ["worktree", "add", "-b", "issue/1", lead, "main"]);
		fs.writeFileSync(path.join(main, ".git", "hooks", "post-checkout"), "#!/bin/sh\nexit 1\n", { mode: 0o755 });
		try {
			const result = await createWorktrees({
				mainRepo: main,
				baseBranch: "main",
				nodes: [{ branch: "topic/1", issues: [1] }, { branch: "topic/2", issues: [2] }],
				leadDir: lead,
				leadBranch: "issue/1",
				leadBranchRename: true,
			});
			expect(result).toMatchObject({ ok: false, error: expect.stringContaining("topic/2") });
			expect(git(lead, ["symbolic-ref", "HEAD"]).trim()).toBe("refs/heads/issue/1");
			expect(git(main, ["branch", "--list", "topic/1"]).trim()).toBe("");
		} finally {
			fs.rmSync(root, { recursive: true, force: true });
		}
	});

	test("a clean status result cannot authorize deleting a checkout swapped in afterward", async () => {
		const { main, root } = makeRepo();
		const replacement = path.join(root, "replacement");
		const swapped = path.join(root, "swapped");
		git(main, ["clone", "--local", main, replacement]);
		fs.writeFileSync(path.join(replacement, "README"), "unrelated dirty checkout\n");
		// Pass through to real Git, then move the competing checkout in before
		// the caller receives the original checkout's clean status result.
		const wrapper = `#!/bin/sh
/usr/bin/git "$@"
code=$?
if [ "$1" = --no-optional-locks ] && [ "$2" = status ] && [ "$code" = 0 ] && [ -f "$PWD/.git" ] && [ -d "$SWARM_TEST_REPLACEMENT" ]; then
	# The stale registration still resolves: a restored checkout can carry the same .git pointer.
	mv "$SWARM_TEST_REPLACEMENT/.git" "$SWARM_TEST_REPLACEMENT/.independent-git" &&
		cp "$PWD/.git" "$SWARM_TEST_REPLACEMENT/.git" &&
		mv "$PWD" "$PWD.original" && mv "$SWARM_TEST_REPLACEMENT" "$PWD" &&
		printf '%s' "$PWD" > "$SWARM_TEST_SWAPPED"
fi
exit "$code"
`;
		fs.writeFileSync(path.join(main, ".git", "hooks", "post-checkout"), "#!/bin/sh\nexit 1\n", { mode: 0o755 });
		try {
			const result = await withGitBoundary(root, wrapper, {
				SWARM_TEST_REPLACEMENT: replacement, SWARM_TEST_SWAPPED: swapped,
			}, () => createWorktrees({
				mainRepo: main, baseBranch: "main", nodes: [{ branch: "topic/3", issues: [3] }],
			}));
			expect(result.ok).toBe(false);
			expect(fs.existsSync(swapped)).toBe(true);
			const movedIn = fs.readFileSync(swapped, "utf8");
			expect(fs.existsSync(path.join(movedIn, "README"))).toBe(true);
			expect(fs.readFileSync(path.join(movedIn, "README"), "utf8")).toBe("unrelated dirty checkout\n");
		} finally {
			fs.rmSync(root, { recursive: true, force: true });
		}
	});

	test("a clean copy installed by a failing hook is not the originally reserved checkout", async () => {
		const { main, root } = makeRepo();
		const attempted = path.join(root, "clean-copy");
		fs.writeFileSync(path.join(main, ".git", "hooks", "post-checkout"), `#!/bin/sh
	common=$(git rev-parse --path-format=absolute --git-common-dir) || exit 2
	target="$PWD"
	mv "$target" "$target.original" && cp -R "$target.original" "$target" || exit 2
	printf '%s' "$target" > "\${common%/main/.git}/clean-copy"
	exit 1
`, { mode: 0o755 });
		try {
			const result = await createWorktrees({
				mainRepo: main, baseBranch: "main", nodes: [{ branch: "topic/3", issues: [3] }],
			});
			expect(result.ok).toBe(false);
			const dir = fs.readFileSync(attempted, "utf8");
			expect(fs.existsSync(path.join(dir, "README"))).toBe(true);
			expect(fs.readFileSync(path.join(dir, "README"), "utf8")).toBe("hi\n");
			expect(git(dir, ["status", "--porcelain"])).toBe("");
			if (!result.ok) expect(result.error).toContain(dir);
			expect(git(main, ["branch", "--list", "topic/3"]).trim()).toBe("");
		} finally {
			fs.rmSync(root, { recursive: true, force: true });
		}
	});

	test("failed checkout cannot relocate a competing worktree registered at unlock", async () => {
		const { main, root } = makeRepo();
		const publicDir = path.join(`${main}.worktrees`, "issue-3");
		const marker = path.join(root, "competing-registered");
		const wrapper = `#!/bin/sh
/usr/bin/git "$@"
code=$?
if [ "$1" = worktree ] && [ "$2" = unlock ] && [ "$code" = 0 ] && [ ! -e "$SWARM_TEST_MARKER" ]; then
	if [ "$3" = "$SWARM_TEST_PUBLIC" ]; then
		/usr/bin/git worktree move "$3" "$3.original" || exit 2
	fi
	/usr/bin/git -c core.hooksPath=/dev/null worktree add -b competing/3 "$SWARM_TEST_PUBLIC" main || exit 2
	printf 'competing work\\n' > "$SWARM_TEST_PUBLIC/user-work"
	touch "$SWARM_TEST_MARKER"
fi
exit "$code"
`;
		fs.writeFileSync(path.join(main, ".git", "hooks", "post-checkout"), "#!/bin/sh\nexit 1\n", { mode: 0o755 });
		try {
			const result = await withGitBoundary(root, wrapper, {
				SWARM_TEST_PUBLIC: publicDir, SWARM_TEST_MARKER: marker,
			}, () => createWorktrees({
				mainRepo: main, baseBranch: "main", nodes: [{ branch: "topic/3", issues: [3] }],
			}));
			expect(result.ok).toBe(false);
			expect(fs.existsSync(marker)).toBe(true);
			expect(git(main, ["worktree", "list", "--porcelain"])).toContain(`worktree ${publicDir}\n`);
			expect(git(publicDir, ["symbolic-ref", "HEAD"]).trim()).toBe("refs/heads/competing/3");
			expect(fs.readFileSync(path.join(publicDir, "user-work"), "utf8")).toBe("competing work\n");
		} finally {
			fs.rmSync(root, { recursive: true, force: true });
		}
	});

	for (const kind of ["empty", "populated"]) {
		test(`publication collision does not move a checkout into an existing ${kind} directory`, async () => {
			const { main, root } = makeRepo();
			const publicDir = path.join(`${main}.worktrees`, "issue-3");
			const wrapper = `#!/bin/sh
/usr/bin/git "$@"
code=$?
if [ "$1" = worktree ] && [ "$2" = unlock ] && [ "$code" = 0 ]; then
	mkdir "$SWARM_TEST_PUBLIC" || exit 2
	if [ "$SWARM_TEST_KIND" = populated ]; then
		printf 'competing files\\n' > "$SWARM_TEST_PUBLIC/user-work"
	fi
fi
exit "$code"
`;
			try {
				const result = await withGitBoundary(root, wrapper, {
					SWARM_TEST_PUBLIC: publicDir, SWARM_TEST_KIND: kind,
				}, () => createWorktrees({
					mainRepo: main, baseBranch: "main", nodes: [{ branch: "topic/3", issues: [3] }],
				}));
				expect(result.ok).toBe(false);
				expect(fs.readdirSync(publicDir)).toEqual(kind === "populated" ? ["user-work"] : []);
				if (kind === "populated") expect(fs.readFileSync(path.join(publicDir, "user-work"), "utf8")).toBe("competing files\n");
			} finally {
				fs.rmSync(root, { recursive: true, force: true });
			}
		});
	}

	test("publication atomically claims the final directory before invoking Git move", async () => {
		const { main, root } = makeRepo();
		const publicDir = path.join(`${main}.worktrees`, "issue-3");
		const marker = path.join(root, "publication-race");
		const wrapper = `#!/bin/sh
if [ "$1" = worktree ] && [ "$2" = move ]; then
	if mkdir "$SWARM_TEST_PUBLIC" 2>/dev/null; then
		printf 'competitor' > "$SWARM_TEST_MARKER"
	else
		printf 'reserved' > "$SWARM_TEST_MARKER"
	fi
fi
exec /usr/bin/git "$@"
`;
		try {
			const result = await withGitBoundary(root, wrapper, {
				SWARM_TEST_PUBLIC: publicDir, SWARM_TEST_MARKER: marker,
			}, () => createWorktrees({
				mainRepo: main, baseBranch: "main", nodes: [{ branch: "topic/3", issues: [3] }],
			}));
			expect(result).toMatchObject({ ok: true, mappings: [expect.objectContaining({ dir: publicDir })] });
			expect(fs.readFileSync(marker, "utf8")).toBe("reserved");
			expect(git(publicDir, ["symbolic-ref", "HEAD"]).trim()).toBe("refs/heads/topic/3");
			expect(fs.readFileSync(path.join(publicDir, "README"), "utf8")).toBe("hi\n");
		} finally {
			fs.rmSync(root, { recursive: true, force: true });
		}
	});

	test("failed checkout cleanup preserves ignored files", async () => {
		const { main, root } = makeRepo();
		const attempted = path.join(root, "attempted");
		fs.writeFileSync(path.join(main, ".git", "info", "exclude"), ".env\n");
		fs.writeFileSync(path.join(main, ".git", "hooks", "post-checkout"), `#!/bin/sh
	common=$(git rev-parse --path-format=absolute --git-common-dir) || exit 2
	printf '%s' "$PWD" > "\${common%/main/.git}/attempted"
	printf 'private local setting\\n' > .env
	exit 1
`, { mode: 0o755 });
		try {
			const result = await createWorktrees({
				mainRepo: main, baseBranch: "main", nodes: [{ branch: "topic/3", issues: [3] }],
			});
			expect(result.ok).toBe(false);
			const dir = fs.readFileSync(attempted, "utf8");
			expect(fs.existsSync(path.join(dir, ".env"))).toBe(true);
			expect(fs.readFileSync(path.join(dir, ".env"), "utf8")).toBe("private local setting\n");
			if (!result.ok) expect(result.error).toContain(dir);
		} finally {
			fs.rmSync(root, { recursive: true, force: true });
		}
	});

	for (const [what, launch, issue] of [
		["another launch", "bbbbbbbb", 2],
		["another issue group", "aaaaaaaa", 3],
	] as const) {
		test(`refuses an existing verify-only mapping for ${what}`, async () => {
			const { main, root, lead, dev } = makeSwarmRepo();
			const dir = path.join(`${main}.worktrees`, "verify-2-aaaaaaaa");
			git(main, ["worktree", "add", "--detach", dir, dev]);
			const before = snap(main);
			try {
				const result = await createWorktrees({
					mainRepo: main, swarmDevSha: dev, verifyLaunchId: launch, leadDir: lead,
					nodes: [{ branch: "verify/issue", issues: [issue], verifyOnly: true }],
					existing: [{ branch: "verify/issue", plannedBranch: "verify/issue", realBranch: "", dir,
						issues: [2], detached: true, verifyOnly: true }],
				});
				expect(result).toMatchObject({ ok: false, error: expect.stringMatching(/verify-only.*launch.*issue/) });
				expect(snap(main)).toEqual(before);
			} finally {
				fs.rmSync(root, { recursive: true, force: true });
			}
		});
	}

	test("reuses a same-launch verify mapping when mainRepo is relative", async () => {
		const { main, root, lead, dev } = makeSwarmRepo();
		const dir = path.join(`${main}.worktrees`, "verify-2-aaaaaaaa");
		git(main, ["worktree", "add", "--detach", dir, dev]);
		const before = snap(main);
		try {
			const result = await createWorktrees({
				mainRepo: path.relative(process.cwd(), main), swarmDevSha: dev, verifyLaunchId: "aaaaaaaa", leadDir: lead,
				nodes: [{ branch: "verify/issue", issues: [2], verifyOnly: true }],
				existing: [{ branch: "verify/issue", plannedBranch: "verify/issue", realBranch: "", dir,
					issues: [2], detached: true, verifyOnly: true }],
			});
			expect(result).toMatchObject({ ok: true, mappings: [expect.objectContaining({ dir, verifyOnly: true })] });
			expect(snap(main)).toEqual(before);
		} finally {
			fs.rmSync(root, { recursive: true, force: true });
		}
	});

	test("rejects a normal-name remote upstream that symbolically targets production", async () => {
		const { main, root, lead, dev } = makeSwarmRepo();
		const dir = path.join(`${main}.worktrees`, "issue-2");
		git(main, ["remote", "add", "origin", main]);
		git(main, ["symbolic-ref", "refs/remotes/origin/integration", "refs/remotes/origin/prod"]);
		git(main, ["worktree", "add", "-b", "topic/2", dir, dev]);
		git(dir, ["config", "branch.topic/2.remote", "origin"]);
		git(dir, ["config", "branch.topic/2.merge", "refs/heads/integration"]);
		try {
			expect(git(dir, ["rev-parse", "@{upstream}"]).trim()).toBe(git(main, ["rev-parse", "refs/remotes/origin/prod"]).trim());
			const result = await createWorktrees({
				mainRepo: main, swarmDevSha: dev, leadDir: lead, nodes: [{ branch: "topic/2", issues: [2] }],
			});
			expect(result).toMatchObject({ ok: false, error: expect.stringMatching(/protected upstream/) });
		} finally {
			fs.rmSync(root, { recursive: true, force: true });
		}
	});

	for (const upstream of ["prod", "dev"]) {
		test(`a DEV-based worktree explicitly tracking the local ${upstream} remote-tracking ref is ${upstream === "prod" ? "refused" : "reused"}`, async () => {
			const { main, root, lead, dev } = makeSwarmRepo();
			const dir = path.join(`${main}.worktrees`, "issue-2");
			git(main, ["worktree", "add", "-b", "topic/2", dir, dev]);
			git(dir, ["config", "branch.topic/2.remote", "."]);
			const source = `refs/remotes/origin/${upstream}`;
			git(dir, ["config", "branch.topic/2.merge", source]);
			try {
				expect(git(dir, ["rev-parse", "--symbolic-full-name", "@{upstream}"]).trim()).toBe(source);
				const result = await createWorktrees({
					mainRepo: main, swarmDevSha: dev, leadDir: lead, nodes: [{ branch: "topic/2", issues: [2] }],
				});
				if (upstream === "prod") expect(result).toMatchObject({ ok: false, error: expect.stringMatching(/protected upstream/) });
				else expect(result).toMatchObject({ ok: true, mappings: [expect.objectContaining({ dir, realBranch: "topic/2" })] });
			} finally {
				fs.rmSync(root, { recursive: true, force: true });
			}
		});
	}

	test("refuses a reused sibling whose branch tip goes off DEV during another checkout's hook", async () => {
		const { main, root, lead, dev } = makeSwarmRepo();
		const reused = path.join(`${main}.worktrees`, "issue-2");
		git(main, ["worktree", "add", "-b", "topic/2", reused, dev]);
		fs.writeFileSync(path.join(main, ".git", "hooks", "post-checkout"), `#!/bin/sh
case "$PWD" in
	*/issue-3) git update-ref refs/heads/topic/2 refs/remotes/origin/prod ;;
esac
`, { mode: 0o755 });
		try {
			const result = await createWorktrees({
				mainRepo: main, swarmDevSha: dev, leadDir: lead,
				nodes: [{ branch: "topic/2", issues: [2] }, { branch: "topic/3", issues: [3] }],
			});
			expect(result).toMatchObject({ ok: false, error: expect.stringMatching(/not based on DEV/) });
			expect(git(reused, ["rev-parse", "HEAD"]).trim()).toBe(git(main, ["rev-parse", "refs/remotes/origin/prod"]).trim());
		} finally {
			fs.rmSync(root, { recursive: true, force: true });
		}
	});

	test("refuses a newly added sibling whose upstream becomes protected in a later checkout", async () => {
		const { main, root, lead, dev } = makeSwarmRepo();
		fs.writeFileSync(path.join(main, ".git", "hooks", "post-checkout"), `#!/bin/sh
case "$PWD" in
	*/issue-3)
		git config branch.topic/2.remote . &&
		git config branch.topic/2.merge refs/remotes/origin/prod ;;
esac
`, { mode: 0o755 });
		try {
			const result = await createWorktrees({
				mainRepo: main, swarmDevSha: dev, leadDir: lead,
				nodes: [{ branch: "topic/2", issues: [2] }, { branch: "topic/3", issues: [3] }],
			});
			expect(result).toMatchObject({ ok: false, error: expect.stringMatching(/topic\/2.*protected upstream/) });
		} finally {
			fs.rmSync(root, { recursive: true, force: true });
		}
	});

	test("a later hook cannot replace a new worktree even with the same DEV-based branch", async () => {
		const { main, root, lead, dev } = makeSwarmRepo();
		const replaced = path.join(`${main}.worktrees`, "issue-2");
		fs.writeFileSync(path.join(main, ".git", "hooks", "post-checkout"), `#!/bin/sh
case "$PWD" in
	*/issue-3)
		common=$(git rev-parse --path-format=absolute --git-common-dir) || exit 2
		sibling="\${common%/.git}.worktrees/issue-2"
		if [ ! -e "$sibling/user-work" ]; then
			(
				unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE
				git worktree move "$sibling" "$sibling.original" &&
				git -c core.hooksPath=/dev/null -C "$sibling.original" switch --detach "$2" &&
				git -c core.hooksPath=/dev/null worktree add "$sibling" topic/2 &&
				printf 'replacement attached on DEV\\n' > "$sibling/user-work"
			) || exit 2
		fi
		;;
esac
`, { mode: 0o755 });
		try {
			const result = await createWorktrees({
				mainRepo: main, swarmDevSha: dev, leadDir: lead,
				nodes: [{ branch: "topic/2", issues: [2] }, { branch: "topic/3", issues: [3] }],
			});
			expect(result).toMatchObject({ ok: false, error: expect.stringMatching(/not the validated checkout/) });
			expect(git(replaced, ["symbolic-ref", "HEAD"]).trim()).toBe("refs/heads/topic/2");
			expect(git(replaced, ["rev-parse", "HEAD"]).trim()).toBe(dev);
			expect(fs.readFileSync(path.join(replaced, "user-work"), "utf8")).toBe("replacement attached on DEV\n");
		} finally {
			fs.rmSync(root, { recursive: true, force: true });
		}
	});

	test("never renames a replacement clone's clean branch even at the original lead tip", async () => {
		const { main, root, lead, dev } = makeSwarmRepo();
		const replacement = path.join(root, "replacement");
		git(main, ["clone", "--local", "-b", "issue/1", main, replacement]);
		fs.writeFileSync(path.join(main, ".git", "hooks", "post-checkout"), `#!/bin/sh
common=$(git rev-parse --path-format=absolute --git-common-dir) || exit 2
main=\${common%/.git}
replacement=\${main%/main}/replacement
lead="$main.worktrees/issue-1"
if [ -d "$replacement" ]; then
	mv "$lead" "$lead.original" && mv "$replacement" "$lead"
fi
`, { mode: 0o755 });
		try {
			const result = await createWorktrees({
				mainRepo: main, swarmDevSha: dev, leadDir: lead, leadBranch: "issue/1", leadBranchRename: true,
				nodes: [{ branch: "topic/1", issues: [1] }, { branch: "topic/2", issues: [2] }],
			});
			expect(result).toMatchObject({ ok: false, error: expect.stringMatching(/checkout.*Swarm repository/) });
			expect(git(lead, ["symbolic-ref", "HEAD"]).trim()).toBe("refs/heads/issue/1");
			expect(git(main, ["rev-parse", "refs/heads/issue/1"]).trim()).toBe(dev);
		} finally {
			fs.rmSync(root, { recursive: true, force: true });
		}
	});

	test("create failure text is one plain sentence with git last line in brackets", async () => {
		const { main, root } = makeRepo();
		// force failure: create branch tip then junk path that exists as file
		const wtRoot = `${main}.worktrees`;
		fs.mkdirSync(wtRoot, { recursive: true });
		// path exists as file not dir
		fs.writeFileSync(path.join(wtRoot, "issue-3"), "not a dir");
		const r = await createWorktrees({
			mainRepo: main,
			baseBranch: "main",
			nodes: [{ branch: "feat/plain", issues: [3] }],
		});
		expect(r.ok).toBe(false);
		if (!r.ok) {
			expect(r.error).toMatch(/already exists and is not a worktree|Could not create worktree/);
			expect(r.error.includes("\n")).toBe(false);
		}
		fs.rmSync(root, { recursive: true, force: true });
	});
});
