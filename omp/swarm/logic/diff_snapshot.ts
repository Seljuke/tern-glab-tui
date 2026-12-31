/**
 * What changed in one checkout, or in one merge request, for the lead's final review.
 * Read-only Git through an injected runner with a cleaned environment.
 */
import { spawn } from "child_process";
import { cleanGitEnv } from "./git_env";

export type DiffChange = "added" | "modified" | "deleted" | "renamed";
export type DiffArea = "staged" | "unstaged" | "untracked" | "both" | "committed";

export type DiffEntry = {
	/** New side for renames. */
	path: string;
	oldPath?: string;
	change: DiffChange;
	area: DiffArea;
	/** Path was already dirty before this launch (baseline). */
	preexisting: boolean;
};

export type SnapshotStatus = "ok" | "missing" | "dirty" | "unverifiable";

export type SnapshotTarget = {
	branch: string;
	/** Ref the branch was based on (as passed by the caller). */
	base: string;
	status: SnapshotStatus;
	/** Failure for this particular target, independent of its siblings. */
	reason?: string;
	/** Resolved shas, or undefined when unverifiable. */
	baseSha?: string;
	headSha?: string;
	entries: DiffEntry[];
};

export type DiffSnapshot = {
	mode: "multi" | "single-issue" | "mr";
	/** The worst target. */
	status: SnapshotStatus;
	targets: SnapshotTarget[];
	/** Enum-friendly cause when status is not ok. */
	reason?: string;
};

type GitResult = { code: number; stdout: string; stderr: string };
export type GitRunner = (args: string[], cwd: string) => Promise<GitResult>;

/** Per-stream cap, far above the file list of any real change. */
export const MAX_RUNNER_OUTPUT_BYTES = 8 * 1024 * 1024;

export type DiffSnapshotSpec =
	| {
			mode: "multi";
			branches: {
				branch: string;
				dir: string;
				base: string;
				/** Verify-only target: detached at its base. */
				readOnly?: boolean;
			}[];
			baseline?: Record<string, string[]>;
	  }
	| { mode: "single-issue"; branch: string; dir: string; base: string; baseline?: string[] }
	| { mode: "mr"; repo: string; base: string; head: string };

const DEFAULT_TIMEOUT_MS = 30_000;

/** Spawn git directly (no shell), with a bounded timeout and SIGTERM -> SIGKILL escalation. */
export function defaultGitRunner(timeoutMs: number = DEFAULT_TIMEOUT_MS): GitRunner {
	return (args, cwd) => {
		const { promise, resolve } = Promise.withResolvers<GitResult>();
		const child = spawn("git", args, {
			cwd,
			env: { ...cleanGitEnv(), GIT_OPTIONAL_LOCKS: "0", GIT_NO_LAZY_FETCH: "1", GIT_NO_REPLACE_OBJECTS: "1" },
			stdio: ["ignore", "pipe", "pipe"],
		});
		const stdout: Buffer[] = [];
		const stderr: Buffer[] = [];
		let stopReason: string | undefined;
		let killTimer: ReturnType<typeof setTimeout> | undefined;

		const stop = (reason: string) => {
			if (stopReason) return;
			stopReason = reason;
			clearTimeout(timer);
			killTimer = setTimeout(() => child.kill("SIGKILL"), 10_000);
			child.kill("SIGTERM");
		};
		const timer = setTimeout(() => stop("git timeout"), timeoutMs);
		const finish = (result: GitResult) => {
			clearTimeout(timer);
			clearTimeout(killTimer);
			resolve(result);
		};
		const collect = (chunks: Buffer[]) => {
			let bytes = 0;
			return (chunk: Buffer) => {
				if (stopReason) return;
				bytes += chunk.length;
				if (bytes > MAX_RUNNER_OUTPUT_BYTES) stop("output cap exceeded");
				else chunks.push(chunk);
			};
		};
		child.stdout.on("data", collect(stdout));
		child.stderr.on("data", collect(stderr));
		child.once("error", (err) => finish({ code: 1, stdout: "", stderr: stopReason ?? String(err) }));
		child.once("close", (code) => finish(stopReason
			? { code: 1, stdout: "", stderr: stopReason }
			: { code: code ?? 1, stdout: Buffer.concat(stdout).toString(), stderr: Buffer.concat(stderr).toString() }));
		return promise;
	};
}

const CHANGES: Record<string, DiffChange> = {
	"?": "added", A: "added", M: "modified", D: "deleted", R: "renamed", C: "modified", T: "modified",
};

/** Area from a two-column XY status: X = index (staged), Y = worktree. */
function areaFor(xy: string): DiffArea {
	if (xy === "??") return "untracked";
	const staged = xy[0] !== " ";
	const unstaged = xy[1] !== " ";
	return staged && unstaged ? "both" : staged ? "staged" : "unstaged";
}

function changeFor(xy: string): DiffChange {
	for (const ch of xy) if (CHANGES[ch]) return CHANGES[ch];
	return "modified";
}

/**
 * Parse NUL-delimited `git status --porcelain=v1 -z`. Records are
 * `XY path\0` (rename: `XY new\0old\0`). Returns null on any
 * malformed/truncated record so callers treat it as unverifiable.
 */
export function parseStatusPorcelainZ(text: string, preexistingPaths?: string[]): DiffEntry[] | null {
	if (text === "") return [];
	const pre = new Set(preexistingPaths ?? []);
	const tokens = text.split("\0");
	if (tokens[tokens.length - 1] !== "") return null;
	const out: DiffEntry[] = [];
	for (let i = 0; i < tokens.length - 1; i++) {
		const record = tokens[i]!;
		const xy = record.slice(0, 2);
		// UU/AU/UD/UA/DU and the double-add/delete forms are all
		// unmerged index entries, not an ordinary staged or unstaged diff.
		if (record.length < 4 || record[2] !== " " || !/^(?:[ MADRCT]{2}|\?\?|!!)$/.test(xy)
			|| xy === "AA" || xy === "DD" || xy === "  ") return null;
		if (xy === "!!") continue;
		const path = record.slice(3);
		if (/[RC]/.test(xy)) {
			const oldPath = tokens[++i];
			if (!oldPath) return null;
			out.push({ path, oldPath, change: "renamed", area: areaFor(xy), preexisting: pre.has(path) || pre.has(oldPath) });
		} else {
			out.push({ path, change: changeFor(xy), area: areaFor(xy), preexisting: pre.has(path) });
		}
	}
	return out;
}

/**
 * Parse NUL-delimited `git diff --name-status -z` output. Returns null on
 * any malformed/truncated record (missing path, unknown status letter)
 * so callers treat it as unverifiable rather than half-parsed.
 */
export function parseNameStatusZ(text: string): DiffEntry[] | null {
	if (text === "") return [];
	const tokens = text.split("\0");
	if (tokens[tokens.length - 1] !== "") return null;
	const out: DiffEntry[] = [];
	for (let i = 0; i < tokens.length - 1; i++) {
		const code = tokens[i]!;
		if (!/^[AMDCRTUX?][0-9]*$/.test(code)) return null;
		if (code.startsWith("R") || code.startsWith("C")) {
			const oldPath = tokens[++i];
			const path = tokens[++i];
			if (!oldPath || !path) return null;
			out.push({ path, oldPath, change: "renamed", area: "committed", preexisting: false });
		} else {
			const path = tokens[++i];
			if (!path) return null;
			const change = code.startsWith("A") ? "added" : code.startsWith("D") ? "deleted" : "modified";
			out.push({ path, change, area: "committed", preexisting: false });
		}
	}
	return out;
}

async function revParse(run: GitRunner, cwd: string, ref: string): Promise<string | undefined> {
	const r = await run(["rev-parse", "--verify", "--end-of-options", `${ref}^{commit}`], cwd);
	const sha = r.stdout.trim();
	return r.code === 0 && sha ? sha : undefined;
}

async function currentBranch(run: GitRunner, cwd: string): Promise<string | undefined> {
	const r = await run(["rev-parse", "--abbrev-ref", "HEAD"], cwd);
	const b = r.stdout.trim();
	return r.code === 0 && b ? b : undefined;
}

async function committedChanges(run: GitRunner, dir: string, base: string, head: string): Promise<DiffEntry[] | null> {
	const r = await run(["diff", "--name-status", "-z", "--no-ext-diff", "--no-textconv", base, head, "--"], dir);
	return r.code === 0 ? parseNameStatusZ(r.stdout) : null;
}

export async function readWorktreeStatus(run: GitRunner, dir: string, baseline?: string[]): Promise<DiffEntry[] | null> {
	const status = await run(["status", "--porcelain=v1", "-z", "--untracked-files=all"], dir);
	return status.code === 0 ? parseStatusPorcelainZ(status.stdout, baseline) : null;
}

async function worktreeTarget(
	run: GitRunner, dir: string, branch: string, base: string, baseline: string[], readOnly = false,
): Promise<SnapshotTarget> {
	const actual = await currentBranch(run, dir);
	if (!actual) return { branch, base, entries: [], status: "missing", reason: "worktree-missing" };
	const headSha = await revParse(run, dir, "HEAD");
	const baseSha = await revParse(run, dir, base);
	const target = { branch, base, baseSha, headSha };
	if (!headSha || !baseSha) return { ...target, branch: actual, entries: [], status: "unverifiable", reason: "base-or-head-unverifiable" };
	if (readOnly ? actual !== "HEAD" || headSha !== baseSha : actual !== branch) {
		return { ...target, entries: [], status: "dirty", reason: readOnly ? "verify-head-mismatch" : "branch-mismatch" };
	}
	const working = await readWorktreeStatus(run, dir, baseline);
	if (!working) return { ...target, entries: [], status: "unverifiable", reason: "status-unverifiable" };
	if (readOnly && working.length > 0) return { ...target, entries: working, status: "dirty", reason: "verify-worktree-dirty" };
	// Commits first, so a file both committed and edited is still listed as uncommitted work.
	const committed = await committedChanges(run, dir, baseSha, headSha);
	if (!committed) return { ...target, entries: working, status: "unverifiable", reason: "base-diff-failed" };
	return { ...target, entries: [...committed, ...working], status: "ok" };
}

const SEVERITY: Record<SnapshotStatus, number> = { ok: 0, dirty: 1, unverifiable: 2, missing: 3 };

/** A worktree on the wrong branch is reported, never moved or silently accepted. */
export async function collectDiffSnapshot(spec: DiffSnapshotSpec, run: GitRunner = defaultGitRunner()): Promise<DiffSnapshot> {
	const targets: SnapshotTarget[] = [];
	if (spec.mode === "mr") {
		const baseSha = await revParse(run, spec.repo, spec.base);
		const headSha = await revParse(run, spec.repo, spec.head);
		const target = { branch: spec.head, base: spec.base, baseSha, headSha };
		const entries = baseSha && headSha ? await committedChanges(run, spec.repo, baseSha, headSha) : null;
		targets.push(entries ? { ...target, status: "ok", entries }
			: { ...target, status: "unverifiable", entries: [], reason: baseSha && headSha ? "mr-diff-failed" : "mr-base-or-head-unverifiable" });
	} else if (spec.mode === "single-issue") {
		targets.push(await worktreeTarget(run, spec.dir, spec.branch, spec.base, spec.baseline ?? []));
	} else {
		for (const b of spec.branches) targets.push(await worktreeTarget(run, b.dir, b.branch, b.base, spec.baseline?.[b.dir] ?? [], b.readOnly));
	}
	let worst: SnapshotTarget | undefined;
	for (const t of targets) if (!worst || SEVERITY[t.status] > SEVERITY[worst.status]) worst = t;
	return { mode: spec.mode, status: worst?.status ?? "ok", targets, ...(worst?.reason && { reason: worst.reason }) };
}
