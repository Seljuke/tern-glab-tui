/**
 * Compare isolated branches the way Git will: by merging them.
 *
 * Every question here is about content. A branch is compared with itself over
 * time ("did it change after it was verified?") and with its siblings through a
 * real three-way merge. No commit, hash or byte ever has to match another branch.
 *
 * Trees are written to a private object store that borrows the repository's
 * objects, with a private index, so the user's repository is never written.
 */
import { spawn } from "child_process";
import * as fs from "fs";
import * as os from "os";
import * as path from "path";
import { cleanGitEnv } from "./git_env";

const TIMEOUT_MS = 60_000;
const MAX_OUTPUT = 4 * 1024 * 1024;

type Run = { code: number; out: string };

function git(args: string[], cwd: string, env: Record<string, string>): Promise<Run> {
	const { promise, resolve } = Promise.withResolvers<Run>();
	const child = spawn("git", ["-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null", ...args], {
		cwd, stdio: ["ignore", "pipe", "ignore"], timeout: TIMEOUT_MS, killSignal: "SIGKILL",
		env: {
			...cleanGitEnv(), GIT_OPTIONAL_LOCKS: "0", GIT_NO_LAZY_FETCH: "1", GIT_NO_REPLACE_OBJECTS: "1", LC_ALL: "C",
			GIT_AUTHOR_NAME: "swarm", GIT_AUTHOR_EMAIL: "swarm@localhost", GIT_COMMITTER_NAME: "swarm", GIT_COMMITTER_EMAIL: "swarm@localhost",
			...env,
		},
	});
	const chunks: Buffer[] = [];
	let bytes = 0;
	child.stdout.on("data", (chunk: Buffer) => {
		bytes += chunk.length;
		if (bytes > MAX_OUTPUT) child.kill("SIGKILL");
		else chunks.push(chunk);
	});
	child.once("error", () => resolve({ code: -1, out: "" }));
	child.once("close", code => resolve({ code: code ?? -1, out: Buffer.concat(chunks).toString("utf8") }));
	return promise;
}

export type BranchTree = { branch: string; tree: string };
export type MergeReport =
	/** `order` merges without conflicts in that sequence. */
	| { kind: "clean"; shared: string[] }
	| { kind: "conflicts"; shared: string[]; conflicts: { path: string; branches: string[] }[] }
	| { kind: "unavailable" };

export class Integration {
	private dir?: string;
	private objects = "";
	private readonly alternates = new Map<string, Promise<string>>();

	private async store(repo: string): Promise<Record<string, string>> {
		if (!this.dir) {
			this.dir = fs.mkdtempSync(path.join(os.tmpdir(), "tern-swarm-merge-"));
			this.objects = path.join(this.dir, "objects");
			fs.mkdirSync(this.objects, { mode: 0o700 });
		}
		let source = this.alternates.get(repo);
		if (!source) {
			this.alternates.set(repo, source = git(["rev-parse", "--path-format=absolute", "--git-path", "objects"], repo, {}).then(r => r.out.trim()));
		}
		return { GIT_OBJECT_DIRECTORY: this.objects, GIT_ALTERNATE_OBJECT_DIRECTORIES: await source };
	}

	/** The checkout's current content, committed or not. Equal trees mean equal content. */
	async tree(dir: string): Promise<string | undefined> {
		try {
			const env = await this.store(dir);
			const found = await git(["rev-parse", "--path-format=absolute", "--git-path", "index"], dir, {});
			const index = path.join(this.dir!, `index-${Math.random().toString(36).slice(2)}`);
			try {
				// Reusing the index keeps its stat cache, so only changed files are hashed.
				if (found.code === 0 && fs.existsSync(found.out.trim())) fs.copyFileSync(found.out.trim(), index);
				const own = { ...env, GIT_INDEX_FILE: index };
				if ((await git(["add", "--all", "--", "."], dir, own)).code !== 0) return;
				const written = await git(["write-tree"], dir, own);
				return written.code === 0 ? written.out.trim() : undefined;
			} finally {
				fs.rmSync(index, { force: true });
			}
		} catch {
			// An unreadable checkout has no comparable content.
		}
	}

	/** Paths that differ between two contents of the same branch. */
	async changed(dir: string, before: string, after: string): Promise<string[] | undefined> {
		if (before === after) return [];
		const r = await git(["diff-tree", "-r", "-z", "--name-only", before, after], dir, await this.store(dir));
		return r.code === 0 ? r.out.split("\0").filter(Boolean) : undefined;
	}

	/** Merge the branches one after another on top of their common base. */
	async merge(repo: string, base: string, branches: readonly BranchTree[]): Promise<MergeReport> {
		try {
			const env = await this.store(repo);
			const owners = new Map<string, string[]>();
			for (const { branch, tree } of branches) {
				for (const file of await this.changed(repo, `${base}^{tree}`, tree) ?? []) owners.set(file, [...owners.get(file) ?? [], branch]);
			}
			const shared = [...owners].filter(([, who]) => who.length > 1).map(([file]) => file).sort();
			const commit = async (tree: string) => {
				const r = await git(["commit-tree", tree, "-p", base, "-m", "swarm"], repo, env);
				return r.code === 0 ? r.out.trim() : undefined;
			};
			const conflicts = new Map<string, string[]>();
			let merged: string | undefined;
			const joined: string[] = [];
			for (const { branch, tree } of branches) {
				const next = await commit(tree);
				if (!next) return { kind: "unavailable" };
				if (!merged) { merged = next; joined.push(branch); continue; }
				const r = await git(["merge-tree", "--write-tree", "--name-only", "--no-messages", "-z", merged, next], repo, env);
				if (r.code !== 0 && r.code !== 1) return { kind: "unavailable" };
				const [result, ...files] = r.out.split("\0").filter(Boolean);
				if (r.code === 1) {
					for (const file of new Set(files)) {
						const who = [...(owners.get(file) ?? joined).filter(b => b !== branch), branch];
						conflicts.set(file, [...new Set([...conflicts.get(file) ?? [], ...who])]);
					}
					// Keep the earlier branches as they were; the lead settles this pair.
					continue;
				}
				merged = result && await commit(result);
				if (!merged) return { kind: "unavailable" };
				joined.push(branch);
			}
			return conflicts.size
				? { kind: "conflicts", shared, conflicts: [...conflicts].map(([file, who]) => ({ path: file, branches: who })).sort((a, b) => a.path < b.path ? -1 : 1) }
				: { kind: "clean", shared };
		} catch {
			return { kind: "unavailable" };
		}
	}

	dispose() {
		if (this.dir) fs.rmSync(this.dir, { recursive: true, force: true });
		this.dir = undefined;
		this.alternates.clear();
	}
}
