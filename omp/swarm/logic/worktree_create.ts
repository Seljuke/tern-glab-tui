/**
 * Create / reuse git worktrees for multi-issue swarm (no shell).
 */
import { spawn } from "child_process";
import { randomUUID } from "crypto";
import * as fs from "fs";
import * as path from "path";
import { isValidBranchName } from "./branch_name";
import { cleanGitEnv } from "./git_env";
import { groupBranches, type BranchPlan } from "./worktree_plan";

export type WorktreeMapping = {
	branch: string;
	plannedBranch: string;
	realBranch: string;
	dir: string;
	issues: number[];
	note?: string;
	/** Verify-only: detached, read-only worktree at the fetched base. */
	verifyOnly?: boolean;
	detached?: boolean;
};

export type CreateWorktreesOpts = {
	mainRepo: string;
	nodes: { branch: string; issues: number[]; verifyOnly?: boolean }[];
	/** Rename the branch currently checked out in leadDir to this name. */
	leadBranchRename?: boolean;
	leadBranch?: string;
	/** Absolute path of the lead worktree (issue-<lowest>). */
	leadDir?: string;
	timeoutMs?: number;
	signal?: AbortSignal;
	existing?: WorktreeMapping[];
} & (
	| { baseBranch: string; swarmDevSha?: never }
	/** Plugin Swarm uses only the exact remote DEV commit verified by the caller. */
	| { swarmDevSha: string; baseBranch?: never; leadDir: string; swarmDefault?: string; verifyLaunchId?: string; expectedCheckouts?: ReadonlyMap<string, CheckoutIdentity> }
);

export type CreateResult =
	| { ok: true; mappings: WorktreeMapping[]; notes: string[]; checkouts?: ReadonlyMap<string, CheckoutIdentity> }
	| { ok: false; error: string; mappings: WorktreeMapping[] };

const PROTECTED_SWARM_BRANCHES: Readonly<Record<string, true>> = {
	dev: true, main: true, master: true, prd: true, prod: true, production: true, release: true, stable: true,
};

const DEFAULT_TIMEOUT = 60_000;
/** `git worktree add` only — long enough for slow hooks; others stay at DEFAULT_TIMEOUT. */
export const WORKTREE_ADD_TIMEOUT_MS = 5 * 60_000;
const KILL_GRACE_MS = 10_000;

export type GitResult = {
	code: number;
	stdout: string;
	stderr: string;
	/** Soft-stop reasons; never throws to the caller. */
	timedOut?: boolean;
	aborted?: boolean;
	retainedPath?: string;
};

/**
 * Run git. On timeout/abort: SIGTERM first, wait for exit, SIGKILL only after 10s.
 * Always resolves (no throw) so createWorktrees can return a plain refusal.
 */
function runGit(
	args: string[],
	cwd: string,
	timeoutMs: number,
	signal?: AbortSignal,
): Promise<GitResult> {
	return new Promise((resolve) => {
		if (signal?.aborted) {
			resolve({ code: 1, stdout: "", stderr: "aborted", aborted: true });
			return;
		}
		const child = spawn("git", args, {
			cwd,
			env: cleanGitEnv(),
			stdio: ["ignore", "pipe", "pipe"],
		});
		let stdout = "";
		let stderr = "";
		let stopReason: "timeout" | "aborted" | undefined;
		let killTimer: ReturnType<typeof setTimeout> | undefined;
		let settled = false;

		const finish = (r: GitResult) => {
			if (settled) return;
			settled = true;
			clearTimeout(timer);
			clearTimeout(killTimer);
			signal?.removeEventListener("abort", onAbort);
			resolve(r);
		};

		child.stdout?.on("data", (d) => {
			stdout += String(d);
		});
		child.stderr?.on("data", (d) => {
			stderr += String(d);
		});

		const softStop = (reason: "timeout" | "aborted") => {
			if (stopReason) return;
			stopReason = reason;
			try {
				child.kill("SIGTERM");
			} catch {
				/* */
			}
			killTimer = setTimeout(() => {
				try {
					child.kill("SIGKILL");
				} catch {
					/* */
				}
			}, KILL_GRACE_MS);
		};

		const timer = setTimeout(() => softStop("timeout"), timeoutMs);
		const onAbort = () => softStop("aborted");
		signal?.addEventListener("abort", onAbort, { once: true });

		child.on("error", (err) => {
			finish({
				code: 1,
				stdout,
				stderr: stderr || String(err),
				timedOut: stopReason === "timeout",
				aborted: stopReason === "aborted",
			});
		});
		child.on("close", (code) => {
			finish({
				code: code ?? 1,
				stdout,
				stderr,
				timedOut: stopReason === "timeout",
				aborted: stopReason === "aborted",
			});
		});
	});
}

export type CheckoutIdentity = {
	gitDir: string;
	commonDir: string;
	root: string;
	admin: string;
};

async function directoryIdentity(dir: string): Promise<string | undefined> {
	try {
		const stat = await fs.promises.lstat(dir, { bigint: true });
		if (stat.isDirectory()) return `${stat.dev}:${stat.ino}`;
	} catch {
		// A missing or inaccessible directory does not prove ownership.
	}
}

async function isVacant(dir: string): Promise<boolean> {
	try {
		await fs.promises.lstat(dir);
		return false;
	} catch (err) {
		return (err as NodeJS.ErrnoException).code === "ENOENT";
	}
}

export async function checkoutIdentity(dir: string, timeoutMs = DEFAULT_TIMEOUT, signal?: AbortSignal): Promise<CheckoutIdentity | undefined> {
	try {
		const before = await directoryIdentity(dir);
		if (!before) return;
		const r = await runGit(
			["rev-parse", "--path-format=absolute", "--show-toplevel", "--git-dir", "--git-common-dir"], dir, timeoutMs, signal,
		);
		const [top, gitDir, commonDir] = r.stdout.trimEnd().split("\n");
		if (r.code !== 0 || top !== path.resolve(dir) || !gitDir || !commonDir) return;
		const [root, admin] = await Promise.all([
			directoryIdentity(dir), fs.promises.stat(gitDir, { bigint: true }),
		]);
		if (root !== before) return;
		return { gitDir, commonDir, root, admin: `${admin.dev}:${admin.ino}` };
	} catch {
		// A missing or replaced checkout cannot be trusted.
	}
}

export function sameCheckout(actual: CheckoutIdentity | undefined, expected: CheckoutIdentity): boolean {
	return actual?.root === expected.root && actual.admin === expected.admin
		&& actual.gitDir === expected.gitDir && actual.commonDir === expected.commonDir;
}

async function registeredCheckout(
	mainRepo: string, dir: string, owner: string | undefined, timeoutMs: number,
): Promise<{ registration: ListedWorktree; identity: CheckoutIdentity } | undefined> {
	const [listed, identity] = await Promise.all([listWorktrees(mainRepo, timeoutMs), checkoutIdentity(dir, timeoutMs)]);
	if (!listed.ok || !identity) return;
	const resolved = path.resolve(dir);
	const registration = listed.list.find((w) => w.lockReason === owner && path.resolve(w.path) === resolved);
	if (!registration) return;
	if (owner === undefined) return { registration, identity };
	try {
		const lock = await fs.promises.readFile(path.join(identity.gitDir, "locked"), "utf8");
		if (lock.trimEnd() === owner) return { registration, identity };
	} catch {
		// No positive ownership evidence: leave the path alone.
	}
}

async function removeEmptyDirectory(dir: string, identity: string | undefined): Promise<void> {
	if (!identity || await directoryIdentity(dir) !== identity) return;
	try {
		await fs.promises.rmdir(dir);
	} catch {
		// Do not remove contents or a directory that has already moved.
	}
}

type AddResult = { ok: true; identity: CheckoutIdentity } | { ok: false; result: GitResult };

async function addOwnedWorktree(
	mainRepo: string,
	dir: string,
	baseSha: string,
	branch: string | null,
	timeoutMs: number,
	addTimeout: number,
	signal?: AbortSignal,
): Promise<AddResult> {
	const destination = path.dirname(dir);
	const occupied = `worktree destination ${dir} already exists or cannot be checked`;
	if (!await isVacant(dir)) return { ok: false, result: { code: 1, stdout: "", stderr: occupied } };

	let stagingRoot: string;
	try {
		stagingRoot = await fs.promises.mkdtemp(path.join(destination, ".swarm-add-"));
	} catch (err) {
		return { ok: false, result: { code: 1, stdout: "", stderr: `cannot reserve a private worktree: ${err}` } };
	}
	const rootIdentity = await directoryIdentity(stagingRoot);
	if (!rootIdentity) {
		return { ok: false, result: { code: 1, stdout: "", stderr: "cannot identify the staging directory", retainedPath: stagingRoot } };
	}
	const stage = path.join(stagingRoot, path.basename(dir));
	const owner = `swarm worktree add ${randomUUID()}`;
	let reserved: string | undefined;
	let proof: CheckoutIdentity | undefined;
	let lockReason: string | undefined = owner;
	let claimed = false;

	async function checkStage() {
		const found = await registeredCheckout(mainRepo, stage, lockReason, timeoutMs);
		if (found && found.identity.root === reserved && (!proof || sameCheckout(found.identity, proof))) return found;
	}

	async function refuse(result: GitResult): Promise<AddResult> {
		if (proof) {
			// Only discard a positively identified, clean, detached checkout in
			// this private reservation. No cleanup command ever names dir.
			if ((await checkStage())?.registration.branch === "" && await isClean(stage, timeoutMs, undefined, true)
				&& (await checkStage())?.registration.branch === "") {
				if (lockReason !== undefined) {
					const unlock = await runGit(["worktree", "unlock", stage], mainRepo, timeoutMs);
					if (unlock.code === 0) lockReason = undefined;
				}
				if (lockReason === undefined && (await checkStage())?.registration.branch === ""
					&& await isClean(stage, timeoutMs, undefined, true) && (await checkStage())?.registration.branch === "") {
					await runGit(["worktree", "remove", stage], mainRepo, timeoutMs);
				}
			}
		} else {
			await removeEmptyDirectory(stage, reserved);
		}
		if (!await isVacant(stage)) result.retainedPath = stage;
		if (claimed && !await isVacant(dir)) {
			result.retainedPath = result.retainedPath ? `${result.retainedPath}, ${dir}` : dir;
		}
		return { ok: false, result };
	}

	try {
		try {
			await fs.promises.mkdir(stage);
		} catch (err) {
			return await refuse({ code: 1, stdout: "", stderr: `cannot reserve a private checkout: ${err}` });
		}
		reserved = await directoryIdentity(stage);
		if (!reserved) return await refuse({ code: 1, stdout: "", stderr: "cannot identify the private checkout directory" });

		// Establish and verify both filesystem identities before running any
		// checkout hooks. The actual checkout below still runs Git's hooks.
		const register = await runGit(
			["worktree", "add", "--no-checkout", "--detach", "--lock", "--reason", owner, stage, baseSha],
			mainRepo, addTimeout, signal,
		);
		const owned = await checkStage();
		proof = owned?.identity;
		if (register.code !== 0 || register.timedOut || register.aborted) return await refuse(register);
		if (!owned || owned.registration.branch) {
			return await refuse({ code: 1, stdout: "", stderr: "cannot verify ownership of the private detached checkout" });
		}

		const checkout = await runGit(["checkout", "--detach", baseSha], stage, addTimeout, signal);
		if (checkout.code !== 0 || checkout.timedOut || checkout.aborted) return await refuse(checkout);
		if ((await checkStage())?.registration.branch !== "" || await revParse(stage, "HEAD", timeoutMs, signal) !== baseSha
			|| (branch === null && !await isClean(stage, timeoutMs, signal))) {
			return await refuse({ code: 1, stdout: "", stderr: `private checkout changed or is not at ${baseSha}${branch === null ? " and clean" : ""}` });
		}

		if (!await isVacant(dir)) return await refuse({ code: 1, stdout: "", stderr: occupied });
		if (branch !== null) {
			if ((await checkStage())?.registration.branch !== "") {
				return await refuse({ code: 1, stdout: "", stderr: "private checkout changed before branch attachment" });
			}
			const attach = await runGit(["switch", "-c", branch, baseSha], stage, addTimeout, signal);
			if (attach.code !== 0 || attach.timedOut || attach.aborted) return await refuse(attach);
		}
		const expectedBranch = branch ?? "";
		if ((await checkStage())?.registration.branch !== expectedBranch || await revParse(stage, "HEAD", timeoutMs, signal) !== baseSha) {
			return await refuse({ code: 1, stdout: "", stderr: "private checkout changed before publication" });
		}
		const unlock = await runGit(["worktree", "unlock", stage], mainRepo, timeoutMs, signal);
		if (unlock.code !== 0 || unlock.timedOut || unlock.aborted) return await refuse(unlock);
		lockReason = undefined;
		if ((await checkStage())?.registration.branch !== expectedBranch) {
			return await refuse({ code: 1, stdout: "", stderr: "private checkout changed at publication" });
		}
		// Claim the final name atomically: Git's move can otherwise overwrite
		// an empty directory that a competing mkdir installed after a check.
		try {
			await fs.promises.mkdir(dir, { mode: 0o700 });
		} catch (err) {
			const message = (err as NodeJS.ErrnoException).code === "EEXIST" ? occupied : `cannot claim worktree destination ${dir}: ${err}`;
			return await refuse({ code: 1, stdout: "", stderr: message });
		}
		claimed = true;
		if (!await directoryIdentity(dir) || await directoryIdentity(stage) !== reserved) {
			return await refuse({ code: 1, stdout: "", stderr: "checkout or destination changed during publication" });
		}
		// The parent form replaces only our empty reservation, never treating
		// that directory as a parent and nesting another checkout beneath it.
		const move = await runGit(["worktree", "move", stage, destination], mainRepo, addTimeout, signal);
		if (move.code !== 0 || move.timedOut || move.aborted) return await refuse(move);
		const published = await registeredCheckout(mainRepo, dir, undefined, timeoutMs);
		if (!published || published.registration.branch !== expectedBranch || !sameCheckout(published.identity, owned.identity)) {
			return { ok: false, result: { code: 1, stdout: "", stderr: "cannot verify the published checkout", retainedPath: dir } };
		}
		return { ok: true, identity: published.identity };
	} finally {
		await removeEmptyDirectory(stagingRoot, rootIdentity);
	}
}

export type ListedWorktree = { path: string; branch: string; lockReason?: string };

async function listWorktrees(
	mainRepo: string,
	timeoutMs: number,
	signal?: AbortSignal,
): Promise<{ ok: true; list: ListedWorktree[] } | { ok: false; error: string }> {
	const r = await runGit(
		["worktree", "list", "--porcelain", "-z"],
		mainRepo,
		timeoutMs,
		signal,
	);
	if (r.code !== 0) {
		return {
			ok: false,
			error: `git worktree list failed: ${(r.stderr || r.stdout).trim() || `exit ${r.code}`}`,
		};
	}
	const out: ListedWorktree[] = [];
	let cur: Partial<ListedWorktree> = {};
	const flush = () => {
		if (cur.path) {
			out.push({ path: cur.path, branch: cur.branch || "", lockReason: cur.lockReason });
			cur = {};
		}
	};
	for (const line of r.stdout.split("\0")) {
		if (line.startsWith("worktree ")) {
			flush();
			cur = { path: line.slice("worktree ".length) };
		} else if (line.startsWith("branch ")) {
			const ref = line.slice("branch ".length);
			cur.branch = ref.replace(/^refs\/heads\//, "");
		} else if (line === "locked" || line.startsWith("locked ")) {
			cur.lockReason = line.slice("locked ".length);
		} else if (line === "") {
			flush();
		}
	}
	flush();
	return { ok: true, list: out };
}

async function branchExists(
	mainRepo: string,
	name: string,
	timeoutMs: number,
	signal?: AbortSignal,
): Promise<boolean> {
	const r = await runGit(
		["show-ref", "--verify", "--quiet", `refs/heads/${name}`],
		mainRepo,
		timeoutMs,
		signal,
	);
	return r.code === 0;
}

async function isClean(
	cwd: string,
	timeoutMs: number,
	signal?: AbortSignal,
	includeIgnored = false,
): Promise<boolean> {
	const args = ["--no-optional-locks", "status", "--porcelain"];
	if (includeIgnored) args.push("--ignored", "--untracked-files=all");
	const r = await runGit(args, cwd, timeoutMs, signal);
	return r.code === 0 && r.stdout.trim() === "";
}

async function currentBranch(
	cwd: string,
	timeoutMs: number,
	signal?: AbortSignal,
): Promise<string | null> {
	const r = await runGit(["symbolic-ref", "--quiet", "HEAD"], cwd, timeoutMs, signal);
	const ref = r.stdout.trim();
	return r.code === 0 && ref.startsWith("refs/heads/") ? ref.slice("refs/heads/".length) : null;
}

/** Commits on HEAD not in base (0 = not ahead). */
async function commitsAheadOfBase(
	cwd: string,
	baseBranch: string,
	timeoutMs: number,
	signal?: AbortSignal,
): Promise<number | null> {
	const r = await runGit(
		["--no-replace-objects", "rev-list", "--count", `${baseBranch}..HEAD`],
		cwd,
		timeoutMs,
		signal,
	);
	if (r.code !== 0) return null;
	const n = Number(r.stdout.trim());
	return Number.isFinite(n) ? n : null;
}

async function revParse(
	cwd: string,
	ref: string,
	timeoutMs: number,
	signal?: AbortSignal,
): Promise<string | null> {
	const r = await runGit(["rev-parse", "--verify", ref], cwd, timeoutMs, signal);
	if (r.code !== 0) return null;
	const sha = r.stdout.trim();
	return sha || null;
}

/** Last non-empty line of git stderr/stdout for bracket detail. */
function gitLastLine(stderr: string, stdout: string): string {
	const text = (stderr || stdout || "").trim();
	if (!text) return "no detail from git";
	const lines = text.split(/\r?\n/).filter((l) => l.trim());
	return (lines[lines.length - 1] || text).trim();
}

/** Only dirs directly under <main>.worktrees/ named issue-<digits>. */
export function isReusableSwarmWorktree(wtPath: string, mainRepo: string): boolean {
	const root = path.resolve(`${mainRepo}.worktrees`);
	const rp = path.resolve(wtPath);
	if (rp === root) return false;
	if (!rp.startsWith(root + path.sep)) return false;
	const rel = rp.slice(root.length + 1);
	if (rel.includes(path.sep)) return false; // not direct child
	return /^issue-\d+$/.test(rel);
}

type Intent =
	| { kind: "reuse"; plan: BranchPlan; dir: string; realBranch: string; note: string }
	| { kind: "create"; plan: BranchPlan; dir: string }
	| { kind: "verify_only"; plan: BranchPlan; dir: string; reuse: boolean }
	| {
			kind: "lead_rename";
			plan: BranchPlan;
			dir: string;
			fromBranch: string;
			identity: CheckoutIdentity;
	  };

export async function createWorktrees(
	opts: CreateWorktreesOpts,
): Promise<CreateResult> {
	const timeoutMs = opts.timeoutMs ?? DEFAULT_TIMEOUT;
	const mainRepo = path.resolve(opts.mainRepo);
	const notes: string[] = [];
	const mappings: WorktreeMapping[] = [...(opts.existing ?? [])];
	const plans = groupBranches(opts.nodes);
	const wtRoot = `${mainRepo}.worktrees`;
	const leadDir = opts.leadDir ? path.resolve(opts.leadDir) : "";
	const devSha = opts.swarmDevSha;
	const baseRef = opts.swarmDevSha !== undefined ? opts.swarmDevSha : opts.baseBranch;
	const launchId = opts.swarmDevSha !== undefined ? opts.verifyLaunchId : undefined;
	const protectedDefault = opts.swarmDevSha !== undefined ? opts.swarmDefault : undefined;

	function isProtected(name: string): boolean {
		return PROTECTED_SWARM_BRANCHES[name] === true || name === protectedDefault;
	}

	const listed = await listWorktrees(mainRepo, timeoutMs, opts.signal);
	if (!listed.ok) {
		return { ok: false, error: listed.error, mappings };
	}
	let registered = listed.list;
	const verified = devSha === undefined ? undefined : new Map<string, { branch: string | null; identity: CheckoutIdentity }>();
	const aliases = verified && new Set<string>();
	const mappedDirs = verified && new Set<string>();
	const usedExisting = verified && new Set<number>();

	function claimMapping(dir: string, plannedBranch: string, realBranch: string): string | undefined {
		if (!aliases || !mappedDirs) return;
		const resolved = path.resolve(dir);
		const collision = aliases.has(plannedBranch) ? plannedBranch : realBranch && aliases.has(realBranch) ? realBranch : "";
		if (collision) return `worktree branch alias "${collision}" names more than one mapping`;
		if (mappedDirs.has(resolved)) return `worktree alias collision: ${dir} belongs to more than one mapping`;
		aliases.add(plannedBranch);
		if (realBranch) aliases.add(realBranch);
		mappedDirs.add(resolved);
	}

	function issueOwnershipError(dir: string, plan: BranchPlan): string | undefined {
		const iid = Number(path.basename(dir).slice("issue-".length));
		if (!plan.issues.includes(iid)) return `worktree ${dir} belongs to issue #${iid}, not the group on "${plan.branch}"`;
	}
	const mainIdentity = verified || opts.leadBranchRename
		? await checkoutIdentity(mainRepo, timeoutMs, opts.signal) : undefined;
	if ((verified || opts.leadBranchRename) && !mainIdentity) {
		return { ok: false, error: "cannot verify the Swarm repository's Git directory", mappings };
	}

	function upstreamRefError(ref: string, remote: string, configured: boolean): string | undefined {
		const tracking = ref.startsWith("refs/remotes/");
		let source = ref.startsWith("refs/heads/") ? ref.slice("refs/heads/".length) : "";
		if (tracking) {
			const name = ref.slice("refs/remotes/".length);
			const split = remote && remote !== "."
				? name.startsWith(`${remote}/`) ? remote.length : -1
				: name.indexOf("/");
			if (split > 0) source = name.slice(split + 1);
		}
		if (source && source !== "dev" && isProtected(source)) return `protected upstream "${ref}"`;
		if (!isValidBranchName(source) || (configured && tracking && source !== "dev")) return `unverifiable upstream ref "${ref}"`;
	}

	// null means a read-only verify checkout, never an attached branch.
	async function validateDevReuse(dir: string, branch: string | null, live = false): Promise<string | undefined> {
		if (devSha === undefined || !verified) return;
		const resolved = path.resolve(dir);
		const prior = verified.get(resolved);
		if (!live && prior?.branch === branch) return;
		const registration = registered.find((w) => path.resolve(w.path) === resolved);
		if (!registration) return `worktree ${dir} is not registered with the Swarm repository`;
		if (registration.lockReason !== undefined) return `worktree ${dir} is locked; refusing to reuse it`;
		if (branch !== null) {
			if (isProtected(branch)) return `worktree ${dir} is on protected branch "${branch}"`;
			if (!isReusableSwarmWorktree(dir, mainRepo)) return `worktree ${dir} is not an issue worktree of the Swarm repository`;
		}
		const [identity, head] = await Promise.all([
			checkoutIdentity(dir, timeoutMs, opts.signal),
			runGit(["symbolic-ref", "--quiet", "HEAD"], dir, timeoutMs, opts.signal),
		]);
		const expected = prior?.identity ?? (opts.swarmDevSha !== undefined ? opts.expectedCheckouts?.get(resolved) : undefined);
		if (!identity || identity.commonDir !== mainIdentity?.commonDir || (expected && !sameCheckout(identity, expected))) {
			return `worktree ${dir} is not the validated checkout of the Swarm repository`;
		}
		if (branch === null) {
			if (registration.branch || head.code !== 1
				|| await revParse(dir, "HEAD", timeoutMs, opts.signal) !== devSha
				|| !await isClean(dir, timeoutMs, opts.signal)) {
				return `verify-only worktree ${dir} must be clean and detached at fetched DEV`;
			}
		} else {
			if (!branch || registration.branch !== branch || head.code !== 0 || head.stdout.trim() !== `refs/heads/${branch}`) {
				return `worktree ${dir} is not attached to the expected branch${branch ? ` "${branch}"` : ""}`;
			}
			const [ancestry, upstream] = await Promise.all([
				runGit(["--no-replace-objects", "merge-base", "--is-ancestor", devSha, "HEAD"], dir, timeoutMs, opts.signal),
				runGit(["config", "--get-all", `branch.${branch}.merge`], dir, timeoutMs, opts.signal),
			]);
			if (ancestry.code !== 0) return `worktree ${dir} on branch "${branch}" is not based on DEV (${devSha})`;
			const upstreamError = `cannot verify upstream configuration for branch "${branch}" at ${dir}`;
			if (upstream.aborted || upstream.timedOut || (upstream.code !== 0 && upstream.code !== 1)) return upstreamError;
			if (upstream.code === 0) {
				for (const ref of upstream.stdout.replace(/\n$/, "").split("\n")) {
					const error = upstreamRefError(ref, "", true);
					if (error) return `worktree ${dir} on branch "${branch}" tracks ${error}`;
				}
				const resolvedUpstream = await runGit(
					["for-each-ref", "--format=%(upstream)%00%(upstream:remotename)", `refs/heads/${branch}`], dir, timeoutMs, opts.signal,
				);
				if (resolvedUpstream.code !== 0 || resolvedUpstream.aborted || resolvedUpstream.timedOut) return upstreamError;
				const [ref, remote = ""] = resolvedUpstream.stdout.trimEnd().split("\0");
				if (ref) {
					let error = upstreamRefError(ref, remote, false);
					if (!error) {
						const target = await runGit(["symbolic-ref", "--quiet", ref], dir, timeoutMs, opts.signal);
						if (target.aborted || target.timedOut || (target.code !== 0 && target.code !== 1)) return upstreamError;
						if (target.code === 0) error = upstreamRefError(target.stdout.trimEnd(), remote, false);
					}
					if (error) return `worktree ${dir} on branch "${branch}" tracks ${error}`;
				}
			}
		}
		verified.set(resolved, { branch, identity });
	}

	const verifySet = new Set<string>();
	for (const n of opts.nodes) {
		if (n.verifyOnly) verifySet.add(n.branch);
	}
	if (verified && (verifySet.size || mappings.some((m) => m.verifyOnly)) && (!launchId || !/^[0-9a-f]{8,64}$/i.test(launchId))) {
		return { ok: false, error: "verify-only worktrees need a valid Swarm launch ID", mappings };
	}

	function verifyDir(issues: number[]): string {
		const iid = Math.min(...issues);
		return path.join(wtRoot, launchId ? `verify-${iid}-${launchId}` : `verify-${iid}`);
	}
	if (verified) {
		for (const mapping of mappings) {
			if (mapping.verifyOnly && (!mapping.issues.length || path.resolve(mapping.dir) !== verifyDir(mapping.issues))) {
				return { ok: false, error: `verify-only worktree ${mapping.dir} does not match this launch and issue group`, mappings };
			}
			const error = claimMapping(mapping.dir, mapping.plannedBranch, mapping.realBranch)
				?? await validateDevReuse(mapping.dir, mapping.verifyOnly ? null : mapping.realBranch);
			if (error) return { ok: false, error, mappings };
		}
		if (!verified.has(leadDir)) {
			const registration = registered.find((w) => path.resolve(w.path) === leadDir);
			const error = await validateDevReuse(leadDir, opts.leadBranch ?? registration?.branch ?? "");
			if (error) return { ok: false, error, mappings };
		}
	}

	// Verify-only plans remain detached at the fetched base and cannot share
	// their worktrees with implementable nodes.
	for (const branch of verifySet) {
		const mixed = opts.nodes.some(
			(n) => n.branch === branch && !n.verifyOnly && n.issues.length > 0,
		);
		if (mixed) {
			return {
				ok: false,
				error: `branch "${branch}" mixes verify-only and implementable issues; verify-only issues need their own read-only branch`,
				mappings,
			};
		}
	}
	const intents: Intent[] = [];

	for (const plan of plans) {
		const verifyOnly = verifySet.has(plan.branch);
		if (verified && !verifyOnly && isProtected(plan.branch)) {
			return { ok: false, error: `cannot plan work on protected branch "${plan.branch}"`, mappings };
		}
		const existingAt = mappings.findIndex(
			(m) => m.plannedBranch === plan.branch || m.realBranch === plan.branch,
		);
		const existingMap = mappings[existingAt];
		if (existingMap && (verified || !verifyOnly)) {
			if (usedExisting) {
				if (usedExisting.has(existingAt)) {
					return { ok: false, error: `branch alias "${plan.branch}" refers to an already planned worktree`, mappings };
				}
				usedExisting.add(existingAt);
				if (!!existingMap.verifyOnly !== verifyOnly) {
					return { ok: false, error: `branch "${plan.branch}" cannot switch between verify-only and implementable work`, mappings };
				}
				if (verifyOnly) {
					if (!plan.issues.length || path.resolve(existingMap.dir) !== verifyDir(plan.issues)) {
						return { ok: false, error: `verify-only worktree ${existingMap.dir} does not match this launch and issue group`, mappings };
					}
				} else {
					const error = issueOwnershipError(existingMap.dir, plan);
					if (error) return { ok: false, error, mappings };
				}
				if (plan.issues.length !== existingMap.issues.length || plan.issues.some((iid, i) => iid !== existingMap.issues[i])) {
					mappings[existingAt] = { ...existingMap, issues: plan.issues };
				}
			}
			continue;
		}

		if (verifyOnly) {
			const byDir = verifyDir(plan.issues);
			const reg = registered.find(
				(w) => path.resolve(w.path) === path.resolve(byDir),
			);
			if (reg && verified) {
				const error = await validateDevReuse(byDir, null);
				if (error) return { ok: false, error, mappings };
				intents.push({ kind: "verify_only", plan, dir: byDir, reuse: true });
				continue;
			}
			if (reg) {
				return {
					ok: false,
					error: `verify-only worktree ${byDir} already exists as a branched worktree; remove it first — verify-only never reuses a branched checkout`,
					mappings,
				};
			}
			if (fs.existsSync(byDir)) {
				return {
					ok: false,
					error: `verify-only worktree ${byDir} already exists and is not a worktree of this repository`,
					mappings,
				};
			}
			intents.push({ kind: "verify_only", plan, dir: byDir, reuse: false });
			continue;
		}
		const byDirName = path.join(wtRoot, plan.dirName);
		/**
		 * `--swarm-lead-branch` is the name already checked out in the lead worktree
		 * (e.g. issue/156), not the planned name. When this plan owns the lead dir
		 * (issue-N = basename(leadDir)), try renaming flag → plan.branch in place.
		 * Failure of clean/ahead/target-exists keeps the flag name (not a plan error).
		 */
		const isLeadPlan =
			!!opts.leadBranchRename &&
			!!opts.leadBranch &&
			!!leadDir &&
			path.basename(leadDir) === plan.dirName;

		if (isLeadPlan) {
			const flag = opts.leadBranch!;
			const cur = await currentBranch(leadDir, timeoutMs, opts.signal);
			if (cur === flag) {
				if (cur === plan.branch) {
					intents.push({
						kind: "reuse",
						plan,
						dir: leadDir,
						realBranch: plan.branch,
						note: "lead already on planned branch",
					});
					continue;
				}
				const clean = await isClean(leadDir, timeoutMs, opts.signal);
				const ahead = clean
					? await commitsAheadOfBase(leadDir, baseRef, timeoutMs, opts.signal)
					: null;
				const targetExists = await branchExists(
					mainRepo,
					plan.branch,
					timeoutMs,
					opts.signal,
				);
				if (clean && ahead === 0 && !targetExists) {
					const identity = verified?.get(leadDir)?.identity ?? await checkoutIdentity(leadDir, timeoutMs, opts.signal);
					if (!identity || identity.commonDir !== mainIdentity?.commonDir) {
						return { ok: false, error: `lead worktree ${leadDir} is not a checkout of the Swarm repository`, mappings };
					}
					intents.push({ kind: "lead_rename", plan, dir: leadDir, fromBranch: cur, identity });
					continue;
				}
				// Keep the launch name; planned name is replaced by the real one.
				const why = !clean
					? "working tree not clean"
					: ahead !== null && ahead > 0
						? `${ahead} commit(s) ahead of ${baseRef}`
						: targetExists
							? `branch "${plan.branch}" already exists`
							: "could not compare to base";
				intents.push({
					kind: "reuse",
					plan,
					dir: leadDir,
					realBranch: cur,
					note: `kept lead branch name "${cur}" (${why}); planned "${plan.branch}" replaced by real name`,
				});
				continue;
			}
			// Current branch is not the flag — fall through to normal reuse/create.
		}

		const reusableOnBranch = registered.find(
			(w) =>
				w.branch === plan.branch && isReusableSwarmWorktree(w.path, mainRepo),
		);
		if (reusableOnBranch) {
			intents.push({
				kind: "reuse",
				plan,
				dir: reusableOnBranch.path,
				realBranch: reusableOnBranch.branch || plan.branch,
				note: "reused registered worktree",
			});
			continue;
		}

		const byDir = registered.find(
			(w) => path.resolve(w.path) === path.resolve(byDirName),
		);
		if (byDir && isReusableSwarmWorktree(byDir.path, mainRepo)) {
			intents.push({
				kind: "reuse",
				plan,
				dir: byDir.path,
				realBranch: byDir.branch || plan.branch,
				note: "reused worktree at planned path; real branch replaces planned name",
			});
			continue;
		}

		const elsewhere = registered.find((w) => w.branch === plan.branch);
		if (
			elsewhere ||
			(await branchExists(mainRepo, plan.branch, timeoutMs, opts.signal))
		) {
			return {
				ok: false,
				error: `branch "${plan.branch}" already exists; choose another name`,
				mappings,
			};
		}

		// Existing path that is not a registered reusable worktree → refuse before any create.
		if (fs.existsSync(byDirName)) {
			const regHere = registered.find(
				(w) => path.resolve(w.path) === path.resolve(byDirName),
			);
			if (
				!regHere ||
				!isReusableSwarmWorktree(regHere.path, mainRepo)
			) {
				return {
					ok: false,
					error: `the directory ${byDirName} already exists and is not a worktree of this repository; move it away or put its issues on another branch`,
					mappings,
				};
			}
		}

		intents.push({ kind: "create", plan, dir: byDirName });
	}

	if (verified) {
		for (const intent of intents) {
			const real = intent.kind === "reuse" ? intent.realBranch : intent.kind === "verify_only" ? "" : intent.plan.branch;
			const aliasError = claimMapping(intent.dir, intent.plan.branch, real);
			if (aliasError) return { ok: false, error: aliasError, mappings };
			if (intent.kind !== "reuse" && intent.kind !== "lead_rename") continue;
			const branch = intent.kind === "reuse" ? intent.realBranch : intent.fromBranch;
			const error = await validateDevReuse(intent.dir, branch) ?? issueOwnershipError(intent.dir, intent.plan);
			if (error) return { ok: false, error, mappings };
		}
	}

	const needsCreate = intents.some((intent) => intent.kind === "create" || (intent.kind === "verify_only" && !intent.reuse));
	const createBase = needsCreate ? devSha ?? await revParse(mainRepo, `${baseRef}^{commit}`, timeoutMs, opts.signal) : undefined;
	if (needsCreate && !createBase) return { ok: false, error: `cannot resolve base "${baseRef}" as a commit`, mappings };

	// Execute only after every planned and reused worktree is validated.
	try {
		fs.mkdirSync(wtRoot, { recursive: true });
	} catch (err) {
		return {
			ok: false,
			error: `cannot create worktrees root ${wtRoot}: ${err}`,
			mappings,
		};
	}

	const addTimeout = opts.timeoutMs ?? WORKTREE_ADD_TIMEOUT_MS;
	let renames: { intent: Extract<Intent, { kind: "lead_rename" }>; index: number }[] | undefined;
	for (const intent of intents) {
		if (intent.kind === "lead_rename") {
			const pending = renames ??= [];
			pending.push({ intent, index: mappings.length + pending.length });
			continue;
		}
		if (intent.kind === "create" || (intent.kind === "verify_only" && !intent.reuse)) {
			const attached = intent.kind === "create" ? intent.plan.branch : null;
			const add = await addOwnedWorktree(mainRepo, intent.dir, createBase!, attached, timeoutMs, addTimeout, opts.signal);
			if (!add.ok) {
				const { result } = add;
				const detail = result.aborted ? "aborted" : result.timedOut ? "timed out" : gitLastLine(result.stderr, result.stdout);
				const type = attached === null ? "verify-only worktree" : "worktree";
				const retained = result.retainedPath ? `; checkout or files preserved at ${result.retainedPath}` : "";
				return { ok: false, error: `Could not create ${type} for branch "${intent.plan.branch}" [${detail}]${retained}`, mappings };
			}
			verified?.set(path.resolve(intent.dir), { branch: attached, identity: add.identity });
		}
		if (intent.kind === "verify_only") {
			mappings.push({
				branch: intent.plan.branch,
				plannedBranch: intent.plan.branch,
				realBranch: "",
				dir: intent.dir,
				issues: intent.plan.issues,
				verifyOnly: true,
				detached: true,
				note: `verify-only detached worktree at ${baseRef}`,
			});
			notes.push(
				`verify-only detached worktree for ${intent.plan.branch} at ${intent.dir}`,
			);
			continue;
		}

		if (intent.kind === "reuse") {
			mappings.push({
				branch: intent.plan.branch,
				plannedBranch: intent.plan.branch,
				realBranch: intent.realBranch,
				dir: intent.dir,
				issues: intent.plan.issues,
				note: intent.note,
			});
			notes.push(`${intent.note} for ${intent.plan.branch} at ${intent.dir}`);
			continue;
		}

		mappings.push({
			branch: intent.plan.branch,
			plannedBranch: intent.plan.branch,
			realBranch: intent.plan.branch,
			dir: intent.dir,
			issues: intent.plan.issues,
		});
	}

	async function revalidateLiveMappings(): Promise<string | undefined> {
		if (!verified || !mainIdentity) return;
		if (!sameCheckout(await checkoutIdentity(mainRepo, timeoutMs, opts.signal), mainIdentity)) {
			return "the Swarm repository changed during worktree creation";
		}
		const refreshed = await listWorktrees(mainRepo, timeoutMs, opts.signal);
		if (!refreshed.ok) return refreshed.error;
		registered = refreshed.list;
		let leadChecked = false;
		for (const mapping of mappings) {
			const error = await validateDevReuse(mapping.dir, mapping.verifyOnly ? null : mapping.realBranch, true);
			if (error) return error;
			if (path.resolve(mapping.dir) === leadDir) leadChecked = true;
		}
		if (!leadChecked) return validateDevReuse(leadDir, verified.get(leadDir)!.branch, true);
	}

	// A sibling's checkout hooks may have changed any checkout in the plan.
	const recheck = await revalidateLiveMappings();
	if (recheck) return { ok: false, error: recheck, mappings };

	// An add failure must not rename the user's lead. Confirm the original
	// linked directory and only rename through the trusted main checkout.
	for (const { intent, index } of renames ?? []) {
		const [identity, mainNow, branch, clean, atBase] = await Promise.all([
			checkoutIdentity(intent.dir, timeoutMs, opts.signal),
			checkoutIdentity(mainRepo, timeoutMs, opts.signal),
			currentBranch(intent.dir, timeoutMs, opts.signal),
			isClean(intent.dir, timeoutMs, opts.signal),
			devSha !== undefined
				? revParse(intent.dir, "HEAD", timeoutMs, opts.signal).then((sha) => sha === devSha)
				: commitsAheadOfBase(intent.dir, baseRef, timeoutMs, opts.signal).then((ahead) => ahead === 0),
		]);
		if (!sameCheckout(identity, intent.identity) || !sameCheckout(mainNow, mainIdentity!)
			|| branch !== intent.fromBranch || !clean || !atBase) {
			return { ok: false, error: `lead worktree ${intent.dir} changed during planning; no rename performed`, mappings };
		}
		const ren = await runGit(["branch", "-m", intent.fromBranch, intent.plan.branch], mainRepo, timeoutMs, opts.signal);
		if (ren.code !== 0) {
			return {
				ok: false,
				error: `Could not rename lead branch "${intent.fromBranch}" to "${intent.plan.branch}" [${gitLastLine(ren.stderr, ren.stdout)}]`,
				mappings,
			};
		}
		mappings.splice(index, 0, {
			branch: intent.plan.branch,
			plannedBranch: intent.plan.branch,
			realBranch: intent.plan.branch,
			dir: intent.dir,
			issues: intent.plan.issues,
			note: `lead branch renamed from ${intent.fromBranch} in place`,
		});
		notes.push(`renamed lead branch ${intent.fromBranch} → ${intent.plan.branch} in ${intent.dir}`);
	}
	if (renames?.length) {
		const error = await revalidateLiveMappings();
		if (error) return { ok: false, error, mappings };
	}

	const usedBranches = new Set(plans.map((p) => p.branch));
	for (const m of opts.existing ?? []) {
		if (!usedBranches.has(m.plannedBranch) && !usedBranches.has(m.realBranch)) {
			notes.push(
				`orphan worktree kept at ${m.dir} (branch ${m.realBranch}); no nodes use it`,
			);
		}
	}

	return { ok: true, mappings, notes, ...(verified && {
		checkouts: new Map(Array.from(verified, ([dir, { identity }]) => [dir, identity] as const)),
	}) };
}

export function replacePlannedBranchNames(
	nodes: { branch: string; [k: string]: unknown }[],
	mappings: WorktreeMapping[],
): void {
	for (const n of nodes) {
		const m = mappings.find(
			(x) => x.plannedBranch === n.branch || x.realBranch === n.branch,
		);
		if (m) n.branch = m.realBranch;
	}
}

export type { BranchPlan };
