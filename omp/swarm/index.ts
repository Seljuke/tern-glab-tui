/**
 * Swarm extension — single --extension entry.
 * Workers deliver, the judge advises the lead, the lead decides. State files are draw-only.
 */
import { spawnSync } from "child_process";
import { randomUUID } from "crypto";
import * as fs from "fs";
import * as os from "os";
import * as path from "path";
import { lookup } from "@oh-my-pi/pi-coding-agent/config/registry";
import { EditTool } from "@oh-my-pi/pi-coding-agent/edit";
import { splitMagicSections } from "@oh-my-pi/pi-coding-agent/edit/magic-sections";
import { resolveJudge } from "@oh-my-pi/pi-coding-agent/judgment";
import {
	resolveEditToolMode,
	type EditModeSessionLike,
} from "@oh-my-pi/pi-coding-agent/utils/edit-mode";

import { bindEditTool, bindMagicSplit, type EditMode } from "./logic/edit_targets";
import {
	isSafeSwarmWorkerModel,
	modelsMatchIgnoringThinking,
	stripTaskWorkerModelOverrides,
	WORKER_MODEL_FALLBACK_MSG,
} from "./logic/worker_model";
import { unsafeCleanupReason, WORKER_COMMAND_SCOPE } from "./logic/command_safety";
import { isValidBranchName } from "./logic/branch_name";
import {
	collectDiffSnapshot,
	defaultGitRunner,
	readWorktreeStatus,
	type DiffSnapshot,
	type DiffSnapshotSpec,
	type GitRunner,
	type SnapshotTarget,
} from "./logic/diff_snapshot";
import {
	branchPoints,
	finalizeSwarm,
	reviewPoints,
	type FinalizeResult,
	type FinalizeState,
	type OpenPoint,
	type StaleCheck,
} from "./logic/finalize";
import { applySpawnSignal, createSpawnTree, rememberPlan, rememberReopened, type SpawnRef, type SpawnSignal } from "./logic/goal_projection";
import { allocatedSuffix, childFileMatches, GoalRelay, GoalWorker, type SessionIdentity, type WorkerPolicy } from "./logic/goal_relay";
import type { EffectiveCapacity, GoalNotice } from "./logic/goal_snapshot";
import { GoalWriter } from "./logic/goal_writer";
import {
	isSwarmImage,
	resolveImageRead,
	stripImageMarkers,
	SwarmImageStore,
	workerImageRefs,
	type SwarmImageContent,
	type WorkerImageRef,
} from "./logic/image_access";
import { standaloneViewer } from "./logic/standalone_viewer";
import { Integration, type MergeReport } from "./logic/integration";
import { guardToolCall, isNativeWrite, type GuardPlace } from "./logic/multi_guard";
import { guardWorkerTool } from "./logic/worker_guard";
import { glabInvocationAllowed, parseGlabCommand, type GlabFilter } from "./logic/glab_bridge";
import { GLAB_WORKER_DOCS } from "./logic/glab_cli_docs";
import { resolveLifecycleNodeId } from "./logic/resolve_node_id";
import { readOpinion, reviewRequest, stageRequest, type JudgeRequest, type Opinion } from "./logic/judge";
import { formatJudgeLogLine } from "./logic/judge_log";
import {
	advanceGoal, canDispatchDescendant, initialGoal, MAX_ROUNDS,
	type GoalEvent, type GoalOperation, type Question,
} from "./logic/goal_supervisor";
import { applyLifecycleEvent } from "./logic/lifecycle";
import {
	swarmWorktreeBanner,
	applyMultiSwarmPlan,
	stageLine,
	type MultiPlanNodeIn,
} from "./logic/multi_plan";
import { keepStarted, mergePlan, validatePlan, type StageRecord } from "./logic/plan";
import { MailboxWriter, mailboxRecordFromState } from "./logic/mailbox";
import { readiness as gateReadiness } from "./logic/readiness";
import { analysedRows, reportProblem, unmetCriteria } from "./logic/report";
import { sanitizeText } from "./logic/sanitize";
import { serializeState, toDrawState } from "./logic/state";
import { resolveSwarmStatePath, swarmStateTempPath } from "./logic/state_path";
import { dedupeTaskItemsByNodeId } from "./logic/task_items";
import {
	checkoutIdentity, createWorktrees, sameCheckout,
	type CheckoutIdentity, type WorktreeMapping,
} from "./logic/worktree_create";
import { leadCwdMessage, leadWorktreePath } from "./logic/worktree_plan";

// Production: same EditTool the agent uses for edit (approvalTargets = write destinations).
bindEditTool(EditTool as never);

function glabOutput(stdout: string, stderr: string, filter?: GlabFilter): string {
	let selected = stdout;
	if (filter) {
		if (filter.lines === 0) selected = "";
		else {
			const lines = stdout.split("\n");
			selected = (filter.kind === "head" ? lines.slice(0, filter.lines) : lines.slice(-filter.lines)).join("\n");
		}
	}
	const merged = selected + (stderr ? (selected && !selected.endsWith("\n") ? "\n" : "") + stderr : "");
	return merged.length > 1_000_000 ? `${merged.slice(0, 1_000_000)}\n[glab output truncated]` : merged;
}

function brokeredGlabCommand(argv: string[], worktree: string, filter?: GlabFilter): string {
	const result = spawnSync("glab", argv.slice(1), {
		cwd: worktree, encoding: "utf8", timeout: 120_000, maxBuffer: 16 * 1024 * 1024,
	});
	const output = glabOutput(result.stdout ?? result.error?.message ?? "", result.stderr ?? "", filter);
	const code = typeof result.status === "number" ? result.status : 1;
	const encoded = Buffer.from(output, "utf8").toString("base64");
	return `printf %s '${encoded}' | base64 -d; exit ${code}`;
}
bindMagicSplit(splitMagicSections);
import {
	AGENT_ID_CAP,
	CHECK_CAP,
	EVIDENCE_CAP,
	HANDOFF_CAP,
	isReviewArea,
	MAX_TRIES,
	MIN_WRITE_GAP_MS,
	NOTE_CAP,
	REASONING_CAP,
	REVIEW_AREAS,
	REVIEW_CONCLUSIONS,
	reviewAreas,
	SUMMARY_CAP,
	TOOL_CAP,
	type ReviewArea,
	type ReviewRow,
	type StructuredResult,
	type SwarmCheckResult,
	type SwarmFileEntry,
	type SwarmNodeRuntime,
	type SwarmStateFile,
} from "./logic/types";

const RESERVE_TTL_MS = 45_000;
const HEARTBEAT_MS = 5_000;
const JUDGE_TIMEOUT_MS = 15_000;
// The host's one-shot launch lifetime bounds the age of its dev fetch.
const HOST_LAUNCH_TTL_MS = 300_000;
const GIT_OBJECT_ID = /^(?:[a-f0-9]{40}|[a-f0-9]{64})$/i;

/** Multi-issue context for one authorized launch. */
type MultiCtx = {
	admitted: number[];
	eligible: number[];
	baseBranch: string;
	planDevSha?: string;
	protectedDefault?: string;
	launchId?: string;
	leadBranchFlag: string | null;
	mainRepo: string;
	leadDir: string;
	mappings: WorktreeMapping[];
	/** The exact mapping assigned to each validated plan node. */
	nodeWorktrees: Map<string, WorktreeMapping>;
	triaged?: boolean;
	verifyOnlyIids?: number[];
	verifyLeadIid?: number;
	fetchedDev?: Promise<string | undefined>;
};

type TrustedLaunch =
	| Readonly<{ mode: "single-issue"; iid: number; branch: string; base: string }>
	| Readonly<{ mode: "mr"; iid: number; base: string; head: string }>;

function parseTrustedLaunch(raw: unknown): TrustedLaunch | undefined {
	if (typeof raw !== "string" || raw.length > 420) return undefined;
	const [mode, id, first, second, ...extra] = raw.split(":");
	if (extra.length || !id || !/^[1-9]\d*$/.test(id) || !first || !second) return undefined;
	const iid = Number(id);
	if (!Number.isSafeInteger(iid)) return undefined;
	const objectId = (s: string) => GIT_OBJECT_ID.test(s) && /[1-9a-f]/i.test(s);
	if (mode === "mr" && objectId(first) && objectId(second) && first.length === second.length) {
		return { mode, iid, base: first.toLowerCase(), head: second.toLowerCase() };
	}
	if (mode === "single-issue" && first.length <= 255 && !/^[-/]|[\s\x00-\x1f\x7f]/.test(first) && objectId(second)) {
		return { mode, iid, branch: first, base: second.toLowerCase() };
	}
	return undefined;
}

type StandaloneWorkspaceRepo = {
	name: string;
	path: string;
	branch: string;
};

type StandaloneWorkspace = {
	root: string;
	repos: readonly StandaloneWorkspaceRepo[];
};

type FinalizeScope = {
	spec: DiffSnapshotSpec;
	checkouts?: ReadonlyMap<string, CheckoutIdentity>;
	/** Standalone chat mode (current checkout), not a Tern panel launch. */
	standalone?: boolean;
	/** Temporary checkouts created for standalone Swarm outside a Git repository. */
	workspace?: StandaloneWorkspace;
};

function standaloneWorkspaceNote(workspace: StandaloneWorkspace): string {
	const repos = workspace.repos
		.map((repo) => `- ${repo.name}: ${repo.path}${repo.branch ? ` (branch ${repo.branch})` : ""}`)
		.join("\n");
	return `Temporary Swarm workspace: ${workspace.root} (temporary checkouts; they may be removed when Swarm turns off).\nRepository checkouts:\n${repos}\nWork only inside this temporary workspace; the original repositories are untouched.`;
}

type StandaloneArm = {
	statePath: string;
	root: string;
	scope: FinalizeScope;
};

	type ArmCtx = SessionIdentity & {
		cwd?: string;
		hasUI?: boolean;
		isIdle?: () => boolean;
		hasPendingMessages?: () => boolean;
		modelRegistry?: unknown;
		model?: unknown;
		ui?: {
			setStatus?: (k: string, v: string | undefined) => void;
			notify?: (m: string, t?: "info" | "warning" | "error") => void;
		};
		setInterval?: (fn: () => void, ms: number) => unknown;
		sessionModes?: {
			getState(): Partial<Record<"plan" | "vibe" | "precise" | "goal", { status?: string }>>;
		};
	};

/** One authorized physical run of a stage, in that stage's own checkout. */
type Attempt = Readonly<{
	attemptId: string;
	target: string;
	writing: boolean;
	readableAgents?: readonly string[];
	/** Exact image references assigned to this attempt, never a directory scope. */
	images?: readonly WorkerImageRef[];
	/** The checkout's content before a writer started. Only ever compared with the same checkout. */
	before?: string;
}>;

type ToolSchema = {
	optional: () => ToolSchema;
	describe: (description: string) => ToolSchema;
};

type DirectSpawn = {
	ref: SpawnRef; id: string; file?: string; started: boolean; stopped?: true;
	/** Identified by a parent-local start and, for an alias, a matching session claim. Not write authority. */
	observedAgentId?: string;
};
type PlanInput = { nodes?: MultiPlanNodeIn[]; action?: "status" };
type DecideInput = { id?: string; decision?: string; reason?: string };
type FinalizeParams = { keep?: { point?: string; reason?: string }[] };

/**
 * `--swarm-issues`: absent → null (normal swarm). Present → distinct positive
 * whole numbers separated by commas only, returned ascending. Untriaged
 * requires 2..24; `--swarm-triaged` allows 1..24.
 */
function parseIssuesFlag(
	raw: unknown,
	triaged = false,
): { ok: true; issues: number[] } | { ok: false; error: string } | null {
	if (raw === undefined || raw === null || raw === false || raw === "") return null;
	const text = Array.isArray(raw) ? raw.map(String).join(",") : String(raw);
	if (raw === true || !text.trim()) {
		return {
			ok: false,
			error:
				"--swarm-issues needs a comma-separated list of 2 to 24 distinct positive whole numbers (example: 10,20,30).",
		};
	}
	if (!reIssuesList(text)) {
		return {
			ok: false,
			error:
				"--swarm-issues must be whole numbers separated by commas only (example: 10,20,30).",
		};
	}
	const parts = text.split(",").map((s) => s.trim()).filter(Boolean);
	const nums: number[] = [];
	const seen = new Set<number>();
	for (const part of parts) {
		if (!/^\d+$/.test(part)) {
			return {
				ok: false,
				error: `--swarm-issues entry "${part}" is not a whole number.`,
			};
		}
		const n = Number(part);
		if (!Number.isInteger(n) || n <= 0) {
			return {
				ok: false,
				error: `--swarm-issues entry "${part}" is not a positive whole number.`,
			};
		}
		if (seen.has(n)) {
			return {
				ok: false,
				error: `--swarm-issues lists issue #${n} more than once.`,
			};
		}
		seen.add(n);
		nums.push(n);
	}
	if (nums.length < (triaged ? 1 : 2) || nums.length > 24) {
		return {
			ok: false,
			error: triaged
				? `--swarm-issues needs between 1 and 24 distinct issues (got ${nums.length}).`
				: `--swarm-issues needs between 2 and 24 distinct issues (got ${nums.length}).`,
		};
	}
	nums.sort((a, b) => a - b);
	return { ok: true, issues: nums };
}

function reIssuesList(text: string): boolean {
	return /^\s*\d+\s*(,\s*\d+\s*)*$/.test(text);
}

function realpathSafe(p: string): string {
	try {
		return fs.realpathSync(p);
	} catch {
		return path.resolve(p);
	}
}

function mainRepoFromCwd(
	cwd: string,
): { mainRepo: string; leadDir: string; leadIid: number; verifyLaunchId?: string } | null {
	const rp = realpathSafe(cwd);
	const m = rp.match(/^(.*)\.worktrees\/issue-(\d+)$/);
	if (m) return { mainRepo: m[1]!, leadDir: rp, leadIid: Number(m[2]) };
	const v = rp.match(/^(.*)\.worktrees\/verify-(\d+)-([0-9a-fA-F]{8,64})$/);
	return v ? { mainRepo: v[1]!, leadDir: rp, leadIid: Number(v[2]), verifyLaunchId: v[3] } : null;
}

function devTrackingRef(base: string): string | undefined {
	const m = /^(?:refs\/remotes\/)?([a-zA-Z0-9][a-zA-Z0-9._/-]*)\/dev$/.exec(base);
	return m ? `refs/remotes/${m[1]}/dev` : undefined;
}

const MAX_FOLLOW_UPS = 16;
const MAX_EXAMINED = 400;

const str = (description?: string, maxLength?: number) => ({ type: "string", ...(maxLength && { maxLength }), ...(description && { description }) });
const listOf = (items: object, extra?: object) => ({ type: "array", items, ...extra });
const strict = (properties: Record<string, object>) => ({ type: "object", additionalProperties: false, required: Object.keys(properties), properties });

/** What a reviewer returns: one conclusion per area still open, never a list of proofs. */
function reviewSchema(open: readonly ReviewArea[]) {
	return strict({
		summary: str("What you reviewed and the overall conclusion."),
		analysis: listOf(strict({
			area: { type: "string", enum: open },
			conclusion: { type: "string", enum: REVIEW_CONCLUSIONS },
			reasoning: str("What you examined, what you concluded and why. For a defect: the scenario, its impact and a remedy. Plain prose, no paths, code or secrets.", REASONING_CAP),
		}), { minItems: open.length }),
		examined: listOf(str(), { description: "Changed paths you actually read, relative to the repository.", maxItems: MAX_EXAMINED }),
		handoff: str("Each finding for the final report: severity, file and line, failure scenario and suggested fix."),
	});
}

function stageSchema(accept: readonly string[]) {
	return strict({
		outcome: { type: "string", enum: ["done", "failed", "blocked"], description: "done: your stage is finished. failed: a verification found the change wrong. blocked: something stopped you." },
		summary: str(),
		delivery: str("For the lead: what you did or found, why it is right, how you checked it and what is left. Plain prose, no paths, code or secrets.", 1000),
		checks: listOf(strict({ check: { type: "string", enum: accept }, passed: { type: "boolean" }, evidence: str() })),
		files: listOf(strict({ path: str(), change: { type: "string", enum: ["added", "modified", "deleted"] } })),
		handoff: str("What the next stage needs: files, cause, decisions and commands."),
		followUps: listOf(strict({ id: str("Short name", 64), done: { type: "boolean" } }), {
			description: "Necessary work outside this stage that you found, and whether it was done. [] when there is none.", maxItems: MAX_FOLLOW_UPS,
		}),
	});
}

type RuntimeResult = StructuredResult & { delivery: string; followUps: { id: string; done: boolean }[] };

type TaskSpawnIdentity = {
	agentId: string;
	parentToolCallId: string;
	itemIndex: number;
};

type RuntimeNode = SwarmNodeRuntime & StageRecord & {
	result?: RuntimeResult;
	/** Review areas already approved. A later round only has to close the others. */
	approved?: ReadonlyMap<ReviewArea, ReviewRow>;
	/** Changed paths read in any round. */
	examined?: ReadonlySet<string>;
	/** The checkout's content when the last result arrived. */
	tree?: string;
	followUps?: ReadonlyMap<string, boolean>;
	/** Why the lead kept a result against advice. */
	keptReason?: string;
	/** Agent of the previous round, so a redo can build on its result. */
	previousAgent?: string;
	activeSpawn?: TaskSpawnIdentity;
	attempt?: Attempt;
};

type SpawnReservation = {
	started?: boolean;
	plan: Pick<RuntimeNode, "id" | "branch" | "stage" | "issues" | "needs" | "accept" | "covers"> & { round: number; tries: number };
	expiresAt: number;
	timer: ReturnType<typeof setTimeout>;
	identity: TaskSpawnIdentity;
};

type RuntimeState = {
	v: 1;
	seq: number;
	startedAt: number;
	updatedAt: number;
	ended: boolean;
	error?: string;
	nodes: RuntimeNode[];
	finalize: FinalizeState;
};

function nowMs(): number {
	return Date.now();
}

function rowsOf(value: unknown): Record<string, unknown>[] {
	return Array.isArray(value) ? value.filter((row): row is Record<string, unknown> => !!row && typeof row === "object") : [];
}

function parseStructured(raw: unknown, review: boolean): RuntimeResult | null {
	if (!raw || typeof raw !== "object") return null;
	const o = raw as Record<string, unknown>;
	const summary = sanitizeText(o.summary, SUMMARY_CAP);
	const handoff = sanitizeText(o.handoff, HANDOFF_CAP);
	const base = { summary, handoff, checks: [], files: [], followUps: [], delivery: "" };
	if (review) {
		if (!Array.isArray(o.analysis)) return null;
		const analysis: ReviewRow[] = rowsOf(o.analysis).flatMap(row => {
			const conclusion = REVIEW_CONCLUSIONS.find(c => c === row.conclusion);
			return isReviewArea(row.area) && conclusion
				? [{ area: row.area, conclusion, reasoning: sanitizeText(row.reasoning, REASONING_CAP) }] : [];
		});
		const examined = (Array.isArray(o.examined) ? o.examined : []).slice(0, MAX_EXAMINED)
			.map(p => sanitizeText(p, 500).replace(/^\.\//, "")).filter(Boolean);
		return { ...base, outcome: "done", analysis, examined };
	}
	const { outcome } = o;
	if (outcome !== "done" && outcome !== "failed" && outcome !== "blocked") return null;
	const checks: SwarmCheckResult[] = rowsOf(o.checks).map(row => ({
		check: sanitizeText(row.check, CHECK_CAP), passed: row.passed === true, evidence: sanitizeText(row.evidence, EVIDENCE_CAP),
	}));
	const files: SwarmFileEntry[] = rowsOf(o.files).flatMap(row => {
		const file = sanitizeText(row.path, 500);
		const change = row.change;
		return file && (change === "added" || change === "modified" || change === "deleted") ? [{ path: file, change }] : [];
	});
	const followUps = rowsOf(o.followUps).slice(0, MAX_FOLLOW_UPS).flatMap(row => {
		const id = sanitizeText(row.id, 64);
		return id ? [{ id, done: row.done === true }] : [];
	});
	return { ...base, outcome, checks, files, followUps, delivery: sanitizeText(o.delivery, 1000) || summary };
}

/** Only the JSON sibling of the session file — never a bare relative path in cwd/repo. */
function readResultBesideSession(
	sessionFile: string | undefined,
	agentId: string,
	review: boolean,
): RuntimeResult | null {
	if (!sessionFile || typeof sessionFile !== "string") return null;
	if (!path.isAbsolute(sessionFile)) return null;
	const dir = path.dirname(sessionFile);
	const safeId = String(agentId || "").replace(/[^A-Za-z0-9._-]/g, "");
	if (!safeId) return null;
	const cand = path.join(dir, `${safeId}.json`);
	if (path.dirname(cand) !== dir) return null;
	try {
		if (!fs.existsSync(cand) || !fs.statSync(cand).isFile()) return null;
		const raw = JSON.parse(fs.readFileSync(cand, "utf8"));
		return parseStructured(raw, review) || parseStructured(raw?.result, review) || parseStructured(raw?.output, review);
	} catch {
		return null;
	}
}

function extractFromProgress(p: Record<string, unknown>, review: boolean): RuntimeResult | null {
	const etd = p.extractedToolData as Record<string, unknown> | undefined;
	const y = etd?.yield;
	const last = (Array.isArray(y) ? y.at(-1) : y) as Record<string, unknown> | undefined;
	return last && typeof last === "object" ? parseStructured(last.data ?? last, review) : null;
}

const checkoutProblems: Record<string, string> = {
	"worktree-missing": "its worktree is missing",
	"branch-mismatch": "its worktree is on another branch",
	"verify-head-mismatch": "its read-only checkout is no longer at DEV",
	"base-or-head-unverifiable": "its commits cannot be read",
	"head-not-from-launch-dev": "its branch no longer descends from this launch's DEV commit",
	"status-unverifiable": "it has unresolved conflicts, or Git cannot read its status",
};
/** Plain words for a checkout Git cannot use right now. */
function checkoutProblem(reason: string | undefined): string {
	return checkoutProblems[reason ?? ""] ?? (reason?.startsWith("mr-") ? "the merge request commits cannot be read; fetch them again" : "Git cannot read it");
}

const SWARM_STANDALONE_PROMPT = `Swarm mode is active in this standalone chat.
How this swarm works:
- You lead: plan, hand out the work, decide on results, do the final review and write the report. Workers do everything else.
- \`swarm_plan\`, \`swarm_decide\` and \`swarm_finalize\` are direct tools. Use their schemas, not shell commands, and do not search the repository for them.
- Call \`swarm_plan\` before reading source code. Read the repository's rules and use at most two \`glob\` calls to learn the layout.
- When a plan is accepted, immediately call \`task\` for every ready id, with \`name\` exactly as returned, in one batch when supported. Do the same whenever more ids become ready. A plan alone starts nobody. Respect the concurrency and recursion settings.
- In each task, write the scope and where to look. The tool adds the place to work, the criteria, the earlier results and the result format.
- Plan stages: investigate finds the cause or place to change and never edits; implement makes the complete change with tests; verify is another agent that runs the project's checks and does not fix. Give each node a concrete objective in \`title\`, 1-10 yes/no items in \`accept\` that define done, and in \`standard\` the project rule it must follow when one applies. Always end with a \`verify\` stage.
- Stay in the checkout or temporary workspace shown below. Workers share this checkout; the tool allows one writer at a time. Only stop processes you started, by saved PID, never by name, pattern or port. If a port is busy, choose another.
- Before cleanup, verify the exact path or resource ID belongs to this task. Remove only your own temporary files and containers. Never discard existing changes, prune shared Docker resources or ask a worker to bypass its limits. If ownership is uncertain, leave it alone and report the blocker.
- An approved result moves on by itself. When the judge or the worker's own report raises something, you receive a message with the stage and the reason. The judge advises only you; the worker is not told. Read the result, see whether the point is right, and call \`swarm_decide\`: \`redo\`, then dispatch that id again and say in your own words what must change; or \`accept\` with your reason. Everything else keeps running.
- Settle these decisions yourself. Ask the user only when the answer would change what they asked for.
- When every stage is accepted, review the whole change yourself and call \`swarm_finalize\`. It tells you what changed after its verification and which follow-ups are open. Settle each open point or have the stage done again; or keep it with \`keep\` and your reason. Report only after it returns ready.
- Never commit, push, open a merge request, comment, approve or merge unless the user asks you to. Report what changed, the files, the checks that ran with their results, what was kept and why, and anything left open. Never claim something ran that did not run.`;

export default function swarmExtension(pi: unknown) {
	const api = pi as {
		zod: {
			object: (s: Record<string, unknown>) => ToolSchema;
			array: (s: ToolSchema) => ToolSchema;
			string: () => ToolSchema;
			number: () => ToolSchema;
			enum: (values: string[]) => ToolSchema;
		};
		pi: { settings: unknown };
		events: { on: (name: string, fn: (e: unknown) => void) => void | (() => void) };
		logger?: { warn?: (m: string) => void; info?: (m: string) => void; error?: (m: string) => void };
		getFlag: (name: string) => unknown;
		registerFlag: (name: string, opts: Record<string, unknown>) => void;
		registerTool: (def: Record<string, unknown>) => void;
		registerCommand?: (name: string, options: { description?: string; handler: (args: string, ctx: never) => Promise<void> | void }) => void;
		getActiveTools?: () => string[];
		setActiveTools?: (names: string[]) => Promise<void>;
		sendUserMessage: (
			content: string | ({ type: "text"; text: string } | { type: "image"; data: string; mimeType: string })[],
			options?: { deliverAs?: "followUp" | "aside"; attribution?: "agent" },
		) => Promise<void>;
		on: (event: string, handler: (...args: never[]) => unknown) => void;
	};

	const z = api.zod;
	let multiCtx: MultiCtx | null = null;
	let swarmWorkerModel: string | null = null;
	let workerModelFallbackWarned = false;
	let notifyUser: ((message: string, type?: "info" | "warning" | "error") => void) | null = null;
	let goal = initialGoal();
	const reservationsByWriter = new Map<string, SpawnReservation>();
	type QueuedTask = { operation: GoalOperation; images?: readonly WorkerImageRef[] };
	const queuedCalls = new Map<string, readonly QueuedTask[]>();
	const awaitingStops = new Map<string, TaskSpawnIdentity>();
	const authorizedSpawns = new Set<string>();
	let tree = createSpawnTree();
	const direct = new Map<string, DirectSpawn>();
	const subscriptions: (() => void)[] = [];
	let writer: GoalWriter | undefined;
	let relay: GoalRelay | undefined;
	let worker: GoalWorker | undefined;
	const childArtifacts = new Set<string>();
	let attached: Promise<void> | undefined;
	let disposeRelay: (() => void) | undefined;
	let capacity: EffectiveCapacity | undefined;
	let finalNotice: GoalNotice | undefined;
	const judging = new Set<AbortController>();
	let integration = new Integration();
	/** Attempts whose open question the lead has already been told about. */
	const announced = new Set<string>();
	/** Live idle probe bound to the current main launch; absent when no launch is active. */
	let leadIsIdle: (() => boolean) | undefined;
	/** Final review: stable short ids for open points, and the ones the lead kept. */
	const pointIds = new Map<string, string>();
	const keptPoints = new Map<string, string>();

	/** One fatal reason for the whole session; refuses plan/task/spawn. */
	let fatalReason: string | null = null;
	let fatalNotified = false;
	let notifyUi: ((msg: string) => void) | null = null;

	/**
	 * @param userMsg Plain one-sentence panel copy (+ what to do).
	 * @param logDetail Optional technical detail for the log only.
	 */
	function setFatal(userMsg: string, logDetail?: string) {
		const msg = sanitizeText(userMsg, 200);
		if (!msg) return;
		if (!fatalReason) fatalReason = msg;
		if (state) {
			state.error = fatalReason;
			state.finalize = "blocked";
			state.ended = true;
			dirty = true;
			try {
				writeStateSync(true);
			} catch {
				/* never throw into omp handlers */
			}
		}
		if (!fatalNotified) {
			fatalNotified = true;
			const logLine = logDetail && logDetail.trim() ? logDetail.trim() : fatalReason;
			try {
				api.logger?.error?.(`swarm fatal: ${logLine}`);
			} catch {
				/* */
			}
			try {
				notifyUi?.(fatalReason);
			} catch {
				/* */
			}
		}
	}

	function refuseFatal(): { content: { type: string; text: string }[]; details: { error: string } } {
		const reason = fatalReason || "Swarm is not available. Choose another mode or update omp.";
		return {
			content: [{ type: "text", text: reason }],
			details: { error: reason },
		};
	}

	try {
		const rec = lookup("task.structured");
		if (!rec) {
			// Defer setFatal until statePath known — armMain will re-check.
			(api as { _swarmStructuredMissing?: boolean })._swarmStructuredMissing = true;
		} else {
			rec.override(api.pi.settings, true);
		}
	} catch (err) {
		(api as { _swarmStructuredError?: string })._swarmStructuredError = String(err);
	}

	api.registerFlag("swarm-state", {
		description: "Absolute path to swarm DAG state JSON (required; atomic 0600 writes)",
		type: "string",
	});
	api.registerFlag("swarm-judge", {
		description: "Let the session's judge read each result and advise the lead (default on). It never blocks a stage by itself.",
		type: "boolean",
		default: true,
	});
	api.registerFlag("swarm-issues", {
		description:
			"Comma-separated issue iids for multi-issue swarm (≥2). Enables worktrees and path guards.",
		type: "string",
	});
	api.registerFlag("swarm-base", {
		description:
			"Project remote DEV branch for group worktrees, e.g. upstream/dev (required with --swarm-issues; no default)",
		type: "string",
	});
	api.registerFlag("swarm-default", {
		description: "GitLab project default branch to protect in group Swarm (never used as a base)",
		type: "string",
	});
	api.registerFlag("swarm-triaged", {
		description:
			"Triaged swarm: preflight reduced the eligible subset, so --swarm-issues may hold 1..24 ids. Verify-only ids travel in --swarm-verify-only and never appear in implement nodes.",
		type: "boolean",
		default: false,
	});
	api.registerFlag("swarm-verify-only", {
		description:
			"Comma-separated verify-only iids (provisional, merged into dev). Verify-only nodes get a fresh detached dev worktree and are read-only.",
		type: "string",
	});
	api.registerFlag("swarm-lead-branch", {
		description:
			"Name of the branch already checked out in the lead worktree (e.g. issue/156). When set, swarm may rename it in place to the plan's branch for that issue if the tree is clean and not ahead of --swarm-base; otherwise the current name is kept and replaces the planned name.",
		type: "string",
	});
	api.registerFlag("swarm-launch", {
		description: "Immutable plugin launch binding for one checked-out issue branch or one published MR diff.",
		type: "string",
	});
	api.registerFlag("swarm-worker-model", {
		description:
			"Model selector (provider/id) for every Swarm worker agent spawned via task. Launch-only; never written to settings. Invalid values fatal the Swarm.",
		type: "string",
	});

	let statePath = "";
	let state: RuntimeState | null = null;
	let lastWriteAt = 0;
	let writeTimer: ReturnType<typeof setTimeout> | null = null;
	let dirty = false;
	let isMain = false;
	let armed = false;
	const runGit = defaultGitRunner();
	const snapshotGit: GitRunner = async (args, dir) => {
		if (await fs.promises.realpath(dir).catch(() => undefined) !== dir) {
			return { code: 1, stdout: "", stderr: "Snapshot root is unavailable or no longer canonical" };
		}
		return runGit(args, dir);
	};
	let launchDir = "";
	let trustedLaunch: { supplied: boolean; binding?: TrustedLaunch } | undefined;
	let finalizeScope: FinalizeScope | undefined;
	let standaloneMode = false;
	let standaloneStateDir: string | undefined;
	const imageStore = new SwarmImageStore(() => standaloneStateDir);
	// omp's input hook sees the attachment bytes; its command handler only receives text.
	let submission: { session: string; args: string; images: SwarmImageContent[] } | undefined;
	let finalizeRevision = 0;
	const preparedAttempts = new WeakMap<SpawnReservation, Attempt>();
	const baselineByDir = new Map<string, string[] | null>();
	/** Fixed for this launch. A session switch must not revive the same authorization. */
	let armedMainSessionId: string | null = null;
	let armedMainAgentId: string | undefined;
	let judgeEnabled = true;
	let judgeCtx: {
		settings: unknown;
		registry: unknown;
		model: unknown;
		sessionId?: string;
	} | null = null;

	const reserved = new Map<string, SpawnReservation>();
	const agentToNode = new Map<string, string>();
	let lifecycleEpoch = 0;
	let mailbox: {
		writer: MailboxWriter;
		launchId: string;
		eligible: number[];
		accepted: Set<number>;
	} | undefined;

	function ensureState(): RuntimeState {
		if (!state) {
			const t = nowMs();
			state = { v: 1, seq: 0, startedAt: t, updatedAt: t, ended: false, nodes: [], finalize: "pending" };
		}
		return state;
	}

	function nodeById(id: string): RuntimeNode | undefined {
		return state?.nodes.find((n) => n.id === id);
	}

	/** Lifecycle labels map to plan nodes; they do not grant a worker policy. */
	function resolveNodeId(agentId: string): string | undefined {
		if (!state || !agentId) return undefined;
		return resolveLifecycleNodeId(agentId, {
			agentToNode,
			nodeIds: state.nodes.map((n) => n.id),
			agentIdOnNode: (id) => state?.nodes.find((n) => n.agentId === id)?.id,
		});
	}

	function sessionEditMode(ctx: {
		model?: unknown;
		sessionManager?: { getSessionId?: () => string };
	}): EditMode | undefined {
		try {
			const session = {
				settings: api.pi.settings,
				getActiveModelString: () => {
					const m = ctx.model as { id?: string } | string | undefined;
					if (typeof m === "string") return m;
					if (m && typeof m === "object" && typeof m.id === "string") return m.id;
					return undefined;
				},
			} as EditModeSessionLike;
			return resolveEditToolMode(session) as EditMode;
		} catch (err) {
			api.logger?.error?.(
				`swarm: could not resolve edit mode (${err instanceof Error ? err.message : String(err)})`,
			);
			return undefined;
		}
	}

	function multiActive(): boolean {
		return multiCtx != null;
	}

	function dirForNodeId(nodeId: string | undefined): string | undefined {
		return nodeId ? multiCtx?.nodeWorktrees.get(nodeId)?.dir : undefined;
	}

	function translatePlannedBranches(
		nodes: MultiPlanNodeIn[], mappings: WorktreeMapping[],
	): { ok: true; nodes: MultiPlanNodeIn[] } | { ok: false; error: string } {
		if (!mappings.length) return { ok: true, nodes };
		const used = new Map<WorktreeMapping, string>();
		let translated: MultiPlanNodeIn[] | undefined;
		for (let i = 0; i < nodes.length; i++) {
			const n = nodes[i];
			if (typeof n?.branch !== "string") continue;
			const branch = n.branch.trim();
			const m = mappings.find((x) => x.plannedBranch === branch || x.realBranch === branch);
			if (!m) continue;
			const prior = used.get(m);
			if (prior && prior !== branch) {
				return { ok: false, error: `branch aliases "${prior}" and "${branch}" refer to the same worktree` };
			}
			used.set(m, branch);
			if (!m.verifyOnly && branch !== m.realBranch) (translated ??= nodes.slice())[i] = { ...n, branch: m.realBranch };
		}
		return { ok: true, nodes: translated ?? nodes };
	}

	function clearReserve(nodeId: string, stopped = false) {
		const r = reserved.get(nodeId);
		if (r) {
			clearTimeout(r.timer);
			reserved.delete(nodeId);
			const slot = direct.get(JSON.stringify([r.identity.parentToolCallId, r.identity.itemIndex]));
			if (slot && !slot.started) {
				relay?.stop(slot.ref);
				observe({ kind: stopped ? "stopped" : "stop-unconfirmed", ref: slot.ref });
			}
		}
	}

	function expireReserve(nodeId: string) {
		clearReserve(nodeId);
		const node = nodeById(nodeId);
		if (node?.state === "pending") {
			node.note = sanitizeText(
				(node.note ? node.note + "; " : "") + "spawn reservation expired (no lifecycle started)",
				NOTE_CAP,
			);
			markDirty();
		}
	}

	function reserve(node: RuntimeNode, identity: TaskSpawnIdentity) {
		const { id, branch, stage, issues, needs, accept, covers } = node;
		const { round, tries } = goal.operations.get(id)!;
		const reservation: SpawnReservation = {
			plan: { id, branch, stage, issues: issues?.slice(), needs, accept, covers, round, tries },
			expiresAt: nowMs() + RESERVE_TTL_MS,
			timer: setTimeout(() => {
				if (reserved.get(id) === reservation) expireReserve(id);
			}, RESERVE_TTL_MS),
			identity,
		};
		reserved.set(id, reservation);
	}

	function sameList<T>(a: readonly T[] | undefined, b: readonly T[] | undefined): boolean {
		return a === b || (!!a && !!b && a.length === b.length && a.every((v, i) => v === b[i]));
	}

	/** The reservation still describes the same stage, brief and round. */
	function reservationCurrent({ plan }: SpawnReservation, node: RuntimeNode | undefined): boolean {
		const op = node && goal.operations.get(node.id);
		return !!op && op.status === "pending" && op.round === plan.round && op.tries === plan.tries
			&& node.branch === plan.branch && node.stage === plan.stage
			&& sameList(node.issues, plan.issues) && sameList(node.needs, plan.needs)
			&& sameList(node.accept, plan.accept) && sameList(node.covers, plan.covers);
	}

	function matchesSpawn(
		identity: TaskSpawnIdentity | undefined,
		agentId: unknown,
		parentToolCallId: unknown,
		itemIndex: unknown,
	): boolean {
		return !!identity && identity.agentId === agentId
			&& identity.parentToolCallId === parentToolCallId && identity.itemIndex === itemIndex;
	}

	function exactReserve(agentId: unknown, parentToolCallId: unknown, itemIndex: unknown): SpawnReservation | undefined {
		for (const [id, reservation] of reserved) {
			if (!matchesSpawn(reservation.identity, agentId, parentToolCallId, itemIndex)) continue;
			// A queued lifecycle event can arrive before the expiry timer runs.
			if (nowMs() >= reservation.expiresAt) {
				expireReserve(id);
				return;
			}
			return reservation;
		}
	}

	function reservedIds(): Set<string> {
		const now = nowMs();
		for (const [id, reservation] of reserved) {
			if (now >= reservation.expiresAt) expireReserve(id);
		}
		return new Set(reserved.keys());
	}

	function observe(signal: SpawnSignal) {
		applySpawnSignal(tree, signal, nowMs());
		writer?.dirty();
	}

	function authorize(reservation: SpawnReservation, prepared: Attempt, dispatchKey: string) {
		preparedAttempts.set(reservation, prepared);
		authorizedSpawns.add(dispatchKey);
		const { agentId, parentToolCallId, itemIndex } = reservation.identity;
		const ref = {
			parentSession: relay?.root?.file ?? armedMainSessionId ?? "", childId: agentId,
			callId: parentToolCallId, item: itemIndex, attemptId: prepared.attemptId,
		};
		const nodeId = reservation.plan.id;
		direct.set(dispatchKey, { ref, id: nodeId, started: false });
		relay?.prepare(ref);
		observe({ kind: "queued", ref, root: { nodeId, round: goal.operations.get(nodeId)!.round } });
	}

	function physicalStop(id: string, call: unknown, item: unknown, status: unknown, file?: unknown) {
		const slot = direct.get(JSON.stringify([call, item]));
		if (!slot || (slot.observedAgentId ?? slot.ref.childId) !== id || (slot.file && file && slot.file !== file)) return false;
		relay?.stop(slot.ref, slot.file);
		observe({ kind: status === "failed" ? "failed" : status === "completed" && slot.started ? "succeeded" : "stopped", ref: slot.ref });
		slot.stopped = true;
		// The unactivated lease still names the assignment label.
		releaseWriter(slot.ref.childId, call, item);
		if (matchesSpawn(awaitingStops.get(slot.id), id, call, item)) awaitingStops.delete(slot.id);
		return true;
	}

	function publishImplementStart(iids: readonly number[]) {
		if (!mailbox) return;
		const { writer, launchId, eligible, accepted } = mailbox;
		const count = accepted.size;
		for (const iid of iids) accepted.add(iid);
		if (accepted.size === count) return;
		const record = mailboxRecordFromState({ eligible, accepted });
		if (record) writer.publish(launchId, record);
	}

	function writeStateSync(force = false) {
		if (!statePath || !state || !isMain) return;
		if (!dirty && !force) return;
		const now = Date.now();
		const gap = now - lastWriteAt;
		if (!force && gap < MIN_WRITE_GAP_MS) {
			if (!writeTimer) {
				writeTimer = setTimeout(() => {
					writeTimer = null;
					writeStateSync(true);
				}, MIN_WRITE_GAP_MS - gap);
			}
			return;
		}
		if (writeTimer) {
			clearTimeout(writeTimer);
			writeTimer = null;
		}
		dirty = false;
		state.seq += 1;
		state.updatedAt = nowMs();

		const draw: SwarmStateFile = toDrawState({
			seq: state.seq,
			startedAt: state.startedAt,
			updatedAt: state.updatedAt,
			ended: state.ended,
			error: state.error,
			nodes: state.nodes.map((n) => ({
				...n,
				// result stays in memory only
			})),
		});
		const ser = serializeState(draw);
		if (!ser.ok) {
			draw.error = sanitizeText(ser.error, 200);
			const fallback = serializeState(draw);
			if (!fallback.ok) {
				api.logger?.warn?.(`swarm: state write refused: ${ser.error}`);
				return;
			}
			atomicWrite(fallback.json);
			lastWriteAt = Date.now();
			return;
		}
		atomicWrite(ser.json);
		lastWriteAt = Date.now();
	}

	function atomicWrite(json: string) {
		if (!statePath) return;
		try {
			const dir = path.dirname(statePath);
			fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
			try {
				fs.chmodSync(dir, 0o700);
			} catch {
				/* best-effort on platforms that ignore mode */
			}
			const tmp = swarmStateTempPath(statePath);
			fs.writeFileSync(tmp, json, { encoding: "utf8", mode: 0o600 });
			try {
				fs.chmodSync(tmp, 0o600);
			} catch {
				/* */
			}
			fs.renameSync(tmp, statePath);
			try {
				fs.chmodSync(statePath, 0o600);
			} catch {
				/* */
			}
		} catch (err) {
			try {
				api.logger?.error?.(`swarm: state write failed: ${err}`);
			} catch {
				/* */
			}
			if (!fatalNotified) {
				fatalNotified = true;
				try {
					notifyUi?.(`swarm: state write failed (gate continues in memory)`);
				} catch {
					/* */
				}
			}
			// Gate keeps working from memory — never throw into omp handlers.
		}
	}

	function markDirty() {
		dirty = true;
		writeStateSync(false);
		writer?.dirty();
	}

	async function watchCapacity() {
		// Optional public subpath: older or separately bundled runtimes may omit it.
		// runner.withActiveSettings wins over the hint. No legitimate cwd contains
		// NUL, so a missing scope cannot select the singleton or another launch.
		const scope = await import("@oh-my-pi/pi-coding-agent/config/settings")
			.then(settings => settings.findScopedSettings?.("\0")).catch(() => undefined);
		if (!scope || !armed || tree.cancelled) return;
		let depth: EffectiveCapacity["depth"];
		let concurrency: number | undefined;
		for (const key of ["task.maxRecursionDepth", "task.maxConcurrency"]) {
			const changed = (value: unknown) => {
				if (!armed || tree.cancelled) return;
				const n = typeof value === "number" && Number.isSafeInteger(value) ? value : undefined;
				if (key === "task.maxRecursionDepth") depth = n !== undefined && n < 0 ? "unbounded" : n;
				else concurrency = n !== undefined && n >= 0 ? n : undefined;
				capacity = depth !== undefined || concurrency !== undefined ? { depth, concurrency } : undefined;
				writer?.dirty();
			};
			try {
				const setting = lookup(key);
				if (!setting) continue;
				changed(setting.get(scope));
				if (setting.listen) subscriptions.push(setting.listen(scope, changed));
			} catch { /* Missing capabilities are independent, never guessed. */ }
		}
	}

	function registerGoalRelay(ctx: SessionIdentity, emit: (signal: SpawnSignal) => void): () => void {
		if (ctx.agent?.kind === "main") {
			relay = new GoalRelay(ctx, liveWorkerPolicy, emit);
			attached = relay.listen();
			return () => relay?.close();
		}
		const parent = ctx.sessionManager?.getSessionFile?.();
		worker = new GoalWorker();
		attached = worker.connect(ctx, {
			on(name, handler) {
				return api.events.on(name, (event: unknown) => {
					if (parent && name === "task:subagent:lifecycle" && event && typeof event === "object") {
						const { id, sessionFile, status } = event as Record<string, unknown>;
						if (status === "started" && typeof id === "string" && childFileMatches(parent, id, sessionFile)) childArtifacts.add(id);
					}
					return handler(event);
				});
			},
		});
		return () => {
			childArtifacts.clear();
			worker?.close();
		};
	}

	function endProjection() {
		applySpawnSignal(tree, { kind: "cancel" }, nowMs());
		writer?.flush(true);
		disposeRelay?.();
		for (const unsubscribe of subscriptions.splice(0)) unsubscribe();
	}

	let heartbeatTimer: ReturnType<typeof setInterval> | null = null;
	let awaitingLeadIdle = false;

	function stopHeartbeat() {
		awaitingLeadIdle = false;
		if (heartbeatTimer != null) {
			clearInterval(heartbeatTimer);
			heartbeatTimer = null;
		}
	}

	function startHeartbeat(ctx?: { setInterval?: (fn: () => void, ms: number) => unknown }) {
		stopHeartbeat();
		const tick = () => {
			if (!state || !statePath || !isMain || state.ended) return;
			if (awaitingLeadIdle) tellLead(lifecycleEpoch);
			state.updatedAt = nowMs();
			writeStateSync(true);
			writer?.flush();
		};
		const setter =
			ctx && typeof ctx.setInterval === "function"
				? (fn: () => void, ms: number) => ctx.setInterval!(fn, ms)
				: setInterval;
		heartbeatTimer = setter(tick, HEARTBEAT_MS) as ReturnType<typeof setInterval>;
	}

	function dispatchBlock(ctx: SessionIdentity): string | undefined {
		if (fatalReason) return fatalReason;
		if (goal.phase !== "running") return `swarm gate: this Swarm was ${goal.phase}. Start a new one from the panel.`;
		if (!isMain || !armed || state?.ended) return "swarm gate: no live Swarm session.";
		const sid = ctx.sessionManager?.getSessionId?.();
		if (sid && sid !== armedMainSessionId) return "swarm gate: wrong main session.";
		if (relay?.unavailable) return "swarm gate: the worker policy relay could not start. Restart the Swarm from the panel after checking local temporary storage.";
	}

	function readiness(nodeId: string) {
		const operation = goal.operations.get(nodeId);
		if (operation?.status === "deciding") {
			return { ok: false as const, reason: `swarm gate: the result of ${nodeId} waits for your decision. Call swarm_decide first.` };
		}
		const ready = gateReadiness({ nodes: state?.nodes ?? [], nodeId, reserved: reservedIds() });
		if (ready.ok && awaitingStops.has(nodeId)) return { ok: false as const, reason: `swarm gate: awaiting confirmation the previous ${nodeId} attempt has stopped.` };
		return ready;
	}

	function readyTasks(): string[] {
		const ids: string[] = [];
		for (const node of state?.nodes ?? []) {
			if (node.state !== "pending" && node.state !== "failed" && node.state !== "aborted") continue;
			if (readiness(node.id).ok && multiWorktreeReady(node.id).ok) ids.push(node.id);
		}
		return ids;
	}

	function dispatchInstruction(ids: string[]): string {
		if (ids.length && capacity?.depth === 0) return "The active profile disables subagents. Report the configuration blocker; do not take over worker tasks.";
		if (ids.length) return `Call task now with name=<id> for: ${ids.join(", ")}. Batch independent items when supported; respect the session limits.`;
		return goal.questions.length ? `Settle ${goal.questions.map(q => q.id).join(", ")} with swarm_decide.`
			: "No task is ready. Wait for running workers, or call swarm_finalize when every stage is accepted.";
	}

	// Intake belongs to this launch, not to a plan revision. An invalid plan
	// or a queued spawn must not buy another round of solo investigation.
	const intake = new Set<string>();
	function intakeOnce(key: string): boolean {
		if (intake.has(key)) return false;
		intake.add(key);
		return true;
	}

	function planningInput(tool: string, input?: Record<string, unknown>): boolean {
		const binding = trustedLaunch?.binding;
		if (tool === "glob") return intakeOnce("files:1") || intakeOnce("files:2");
		const file = String(input?.path ?? "");
		if (tool === "read") {
			const absolute = path.isAbsolute(file) ? file : path.resolve(launchDir, file);
			const relative = launchDir ? path.relative(launchDir, absolute) : file;
			if (!relative.startsWith("..") && !path.isAbsolute(relative)) {
				const rules = /^(?:\.\/)?(AGENTS|CONTRIBUTING|README)\.md(?::[\d,:+-]+)?$/i.exec(relative);
				if (rules) return intakeOnce(rules[1]!.toLowerCase());
				if (/^(?:\.\/)?\.gitlab-ci\.yml(?::[\d,:+-]+)?$/i.test(relative)) return intakeOnce("gitlab-ci");
			}
		}
		// Only the standalone metadata commands supplied in the launch prompt,
		// never a shell pipeline, script or arbitrary Git inspection.
		const cmd = tool === "bash" ? String(input?.command ?? "").trim() : "";
		if (binding?.mode === "mr") {
			// Enough to split the review by area and file; reading the diff itself is the reviewers' work.
			const listing = /^git (?:diff --(?:name-only|name-status|stat|numstat|shortstat)|log --oneline) ([a-f0-9]+)(?: |\.\.\.?)([a-f0-9]+)$/.exec(cmd);
			if (listing && listing[1] === binding.base && listing[2] === binding.head) return intakeOnce(`${intake.has("mr-fetch")}:${cmd}`);
			const fetch = /^git fetch [\w][\w./-]* refs\/merge-requests\/(\d+)\/head$/.exec(cmd);
			if (fetch && Number(fetch[1]) === binding.iid) return intakeOnce("mr-fetch");
		}
		const view = tool === "bash" ? (() => {
			const parts = cmd.split("&&").map(part => part.trim());
			while (parts.length && /^(?:pwd|git branch --show-current)$/.test(parts[parts.length - 1]!)) parts.pop();
			return parts.length === 1
				? /^glab (issue|mr) view ([1-9]\d*) --comments --repo (['"]?)https:\/\/[\w.:-]+\/[\w./-]+\3$/.exec(parts[0]!)
				: null;
		})() : null;
		const target = tool === "read"
			? /^(issue|mr):\/\/([1-9]\d*)$/.exec(file)
			: view;
		if (!target || target[1] !== (binding?.mode === "mr" ? "mr" : "issue")) return false;
		const iid = Number(target[2]);
		if (!(multiCtx ? multiCtx.admitted.includes(iid) : binding?.iid === iid)) return false;
		return intakeOnce(`${tool}:${iid}`);
	}

	function firstWaveBlock(tool: string, input?: Record<string, unknown>): string | undefined {
		if (tool === "task" || tool === "swarm_plan" || tool === "swarm_decide" || tool === "swarm_finalize" || tool === "todo") return;
		const nodes = state?.nodes;
		// Any first outcome (even a failure) frees the lead to read the code,
		// weigh the judge's advice and do the final review.
		if (!nodes || [...goal.operations.values()].some(op => op.status === "accepted" || op.status === "deciding" || (op.status === "pending" && op.tries + op.priorStarts > 0))) return;
		const uri = String(input?.path ?? "");
		if (tool === "read" && /^(skill|help|agent|proc|local):\/\//.test(uri)) return;
		if (tool === "write" && /^(agent|local):\/\//.test(uri)) return;
		// Older command catalogs can still route the planner through bash.
		// Discovery and control calls are not worker investigation.
		if (tool === "bash") {
			const command = String(input?.command ?? "").trim();
			if (/^swarm_(plan|decide|finalize)(?:\s|$)/.test(command) || /^[\w.-]+ --help$/.test(command)) return;
		}
		if (!nodes.length) {
			if (planningInput(tool, input)) return;
			return "swarm gate: delegate source investigation and tests. Call the swarm_plan tool directly with {nodes:[...]} now; its schema is in your tools. Then dispatch the returned ready IDs via task.";
		}
		if (tool === "wait" && (queuedCalls.size || reservedIds().size || nodes.some(n => n.tries > 0))) return;
		return `swarm gate: delegate this work to the first wave. ${dispatchInstruction(readyTasks())}`;
	}

	function liveWorkerPolicy(attemptId: string): WorkerPolicy | undefined {
		if (!isMain || !armed || state?.ended || fatalReason || relay?.unavailable || !canDispatchDescendant(goal, attemptId)) return;
		const node = state?.nodes.find(n => n.attempt?.attemptId === attemptId);
		if (!node?.attempt || !node.activeSpawn || node.state !== "running") return;
		const { target, writing } = node.attempt;
		return {
			readOnly: !writing, model: swarmWorkerModel, readableAgents: node.attempt.readableAgents,
			...(node.attempt.images?.length ? { images: node.attempt.images } : {}),
			place: { kind: "worker", worktree: target },
		};
	}

	/** An inline worker has to be the exact immediate child of this fileless session. */
	function inlineWorker(ctx: SessionIdentity) {
		const agent = ctx.agent;
		const sid = ctx.sessionManager?.getSessionId?.();
		if (agent?.kind !== "sub" || !agent.id || !sid || sid !== armedMainSessionId
			|| relay?.root || relay?.unavailable || ctx.sessionManager?.getSessionFile?.()
			|| (agent.depth !== undefined && agent.depth !== 1)
			|| (agent.parentId !== undefined && armedMainAgentId !== undefined && agent.parentId !== armedMainAgentId)) return;
		const attempt = state?.nodes.find(n => n.activeSpawn?.agentId === agent.id)?.attempt;
		if (attempt) return liveWorkerPolicy(attempt.attemptId);
	}

	function workerArtifact(raw: unknown, policy: WorkerPolicy): boolean {
		if (typeof raw !== "string") return false;
		if (/^(?:skill|help):\/\/[\w.-]+(?:\/[\w.-]+)*(?::[\d,:+-]+|:raw)?$/.test(raw)
			&& !/(?:^|\/)\.\.?(?=\/|:|$)/.test(raw)) return true;
		// A numbered read uses the launch project. Never accept an explicit
		// host or project, or expose the host's GitLab credentials to the shell.
		if (/^(?:issue:\/\/[1-9]\d*|mr:\/\/[1-9]\d*(?:\/diff(?:\/\d+)?)?)$/.test(raw)) return true;
		if (/^https?:\/\/[^\s"'<>]+$/.test(raw)) return true;
		const id = /^agent:\/\/([\w-]+(?:\.[\w-]+)*)$/.exec(raw)?.[1];
		return id !== undefined && (childArtifacts.has(id) || policy.readableAgents?.includes(id) === true);
	}

	/** Only an implementation may change its checkout. Reviews, investigations and verifications read. */
	function newAttempt(node: RuntimeNode, assignedImages?: readonly WorkerImageRef[]): Attempt | undefined {
		if (!finalizeScope) return;
		const mapping = multiCtx?.nodeWorktrees.get(node.id);
		if (multiCtx && !mapping) return;
		let readableAgents = node.previousAgent ? [node.previousAgent] : undefined;
		for (const id of node.needs) {
			const dependency = nodeById(id);
			if (dependency?.agentId && dirForNodeId(id) === dirForNodeId(node.id)) {
				(readableAgents ??= []).push(dependency.agentId);
			}
		}
		const images = assignedImages ?? workerImageRefs(imageStore.activeImages());
		return {
			attemptId: randomUUID(), target: mapping?.dir ?? launchDir, readableAgents,
			...(images.length ? { images } : {}),
			writing: finalizeScope.spec.mode !== "mr" && !mapping?.verifyOnly && node.stage !== "verify" && node.stage !== "investigate",
		};
	}

	/** Probe only the authorized directory, never create a scratch file. */
	function writerPermitted(target: string) {
		try {
			if (fs.realpathSync(target) !== target) return false;
			fs.accessSync(target, fs.constants.W_OK | fs.constants.X_OK);
			return true;
		} catch {
			return false;
		}
	}

	function releaseWriter(agent: unknown, call: unknown, index: unknown) {
		// Do not confuse losing a reservation or a plan revision with an actual stop.
		for (const [target, lease] of reservationsByWriter) {
			if (matchesSpawn(lease.identity, agent, call, index)) reservationsByWriter.delete(target);
		}
	}

	/** Multi: refuse spawn until swarm_plan finished a worktree mapping for this node. */
	function multiWorktreeReady(nodeId: string): { ok: true } | { ok: false; reason: string } {
		if (!multiActive()) return { ok: true };
		if (dirForNodeId(nodeId)) return { ok: true };
		return {
			ok: false,
			reason: `node "${nodeId}" has no worktree yet; wait for swarm_plan to finish`,
		};
	}

	/** Serialize plan installation and finalization; lifecycle updates can still arrive during I/O. */
	let planChain: Promise<unknown> = Promise.resolve();
	function runPlanExclusive<T>(fn: () => Promise<T>): Promise<T> {
		const run = planChain.then(fn);
		planChain = run.then(
			() => undefined,
			() => undefined,
		);
		return run;
	}

	function invalidateFinalize() {
		finalNotice = undefined;
		finalizeRevision++;
		if (state) state.finalize = "pending";
	}

	async function recordBaseline(dir: string): Promise<string[] | null> {
		const known = baselineByDir.get(dir);
		if (known !== undefined) return known;
		const entries = await readWorktreeStatus(snapshotGit, dir);
		const baseline = entries?.flatMap((e) => e.oldPath ? [e.path, e.oldPath] : [e.path]) ?? null;
		baselineByDir.set(dir, baseline);
		return baseline;
	}

	async function remoteDevTip(repo: string, ref: string): Promise<string | undefined> {
		// Match the exact tracking ref, not revision DWIM (even a tag using the
		// fully qualified-looking name can otherwise resolve a missing ref).
		const tracking = await snapshotGit(
			["for-each-ref", "--format=%(refname) %(objectname) %(objecttype) %(symref)", ref], repo,
		);
		const [name, tip, type, symref] = tracking.stdout.trimEnd().split(" ");
		if (tracking.code === 0 && name === ref && tip && GIT_OBJECT_ID.test(tip) && type === "commit" && !symref) return tip;
	}

	async function fetchedDevTip(repo: string, base: string): Promise<string | undefined> {
		const ref = devTrackingRef(base);
		if (!ref) return undefined;
		const launchTime = nowMs();
		const [tip, fetched, fetchPath] = await Promise.all([
			remoteDevTip(repo, ref),
			snapshotGit(["rev-parse", "--verify", "FETCH_HEAD^{commit}"], repo),
			snapshotGit(["rev-parse", "--git-path", "FETCH_HEAD"], repo),
		]);
		if (!tip || fetched.code !== 0 || fetchPath.code !== 0 || fetched.stdout.trim() !== tip) return undefined;
		// Worktree creation itself doesn't fetch. Require the launch's recent
		// fetch receipt to agree with the exact remote-tracking DEV object.
		try {
			const stat = await fs.promises.stat(path.resolve(repo, fetchPath.stdout.trim()));
			return stat.isFile() && stat.mtimeMs >= launchTime - HOST_LAUNCH_TTL_MS ? tip : undefined;
		} catch {
			return undefined;
		}
	}

	/** Each checkout is read on its own. Nothing relates one agent's commits to another's. */
	async function currentSnapshot({ spec }: FinalizeScope): Promise<DiffSnapshot> {
		const snapshot = await collectDiffSnapshot(spec, snapshotGit);
		if (spec.mode === "mr") return snapshot;
		const checkouts = spec.mode === "multi" ? spec.branches : [spec];
		for (const [i, { base, dir }] of checkouts.entries()) {
			const t = snapshot.targets[i];
			if (t?.status !== "ok" || t.headSha === base) continue;
			if ((await snapshotGit(["merge-base", "--is-ancestor", base, t.headSha!], dir)).code !== 0) {
				t.status = snapshot.status = "unverifiable";
				t.reason = snapshot.reason = "head-not-from-launch-dev";
			}
		}
		return snapshot;
	}

	async function singleOrMrScope(binding: TrustedLaunch | undefined): Promise<FinalizeScope | undefined> {
		if (!binding) return undefined;
		const dir = launchDir;
		const issue = mainRepoFromCwd(dir);
		const verifyCommit = async (sha: string) => {
			const result = await snapshotGit(["rev-parse", "--verify", "--end-of-options", `${sha}^{commit}`], dir);
			return result.code === 0 && result.stdout.trim() === sha;
		};
		if (binding.mode === "mr") {
			if (issue) return undefined;
			const [base, head, root] = await Promise.all([
				verifyCommit(binding.base), verifyCommit(binding.head), snapshotGit(["rev-parse", "--show-toplevel"], dir),
			]);
			if (!base || !head || root.code !== 0 || realpathSafe(root.stdout.trim()) !== dir) return undefined;
			return { spec: { mode: "mr", repo: dir, base: binding.base, head: binding.head } };
		}
		if (!issue || issue.verifyLaunchId || issue.leadIid !== binding.iid) return undefined;
		const [branch, base, ancestry, checkout] = await Promise.all([
			snapshotGit(["symbolic-ref", "--quiet", "HEAD"], dir),
			verifyCommit(binding.base),
			snapshotGit(["merge-base", "--is-ancestor", binding.base, "HEAD"], dir),
			checkoutIdentity(dir),
		]);
		if (branch.code !== 0 || branch.stdout.trim() !== `refs/heads/${binding.branch}` || !base || ancestry.code !== 0 || !checkout) return undefined;
		return {
			spec: { mode: "single-issue", branch: binding.branch, dir, base: binding.base, baseline: await recordBaseline(dir) ?? [] },
			checkouts: new Map([[dir, checkout]]),
		};
	}

	/** Why this stage cannot start in its own checkout, in words the lead can act on. */
	async function checkoutIssue({ target, writing }: Attempt): Promise<string | undefined> {
		const scope = finalizeScope!;
		if (writing) {
			const admitted = scope.checkouts?.get(target);
			if (!admitted || !sameCheckout(await checkoutIdentity(target), admitted)) return `the worktree at ${target} was moved or replaced; restore it`;
			if (!writerPermitted(target)) return `there is no permission to write in ${target}`;
		}
		const { spec } = scope;
		const own = spec.mode === "multi" ? { ...scope, spec: { ...spec, branches: spec.branches.filter(b => b.dir === target) } } : scope;
		const checkout = (await currentSnapshot(own)).targets[0];
		if (!checkout) return `there is no checkout at ${target}`;
		// Uncommitted or conflicted content is work in progress; only a wrong checkout stops a stage.
		if (checkout.status !== "ok" && checkout.reason !== "verify-worktree-dirty" && checkout.reason !== "status-unverifiable") {
			return `${checkout.branch}: ${checkoutProblem(checkout.reason)}`;
		}
	}

	function depHandoff(node: RuntimeNode): string {
		if (!node.needs.length) return "";
		const parts: string[] = ["\n\n--- swarm dependency results (use these; do not redo) ---"];
		for (const depId of node.needs) {
			const dep = nodeById(depId);
			if (!dep) continue;
			if (dirForNodeId(depId) !== dirForNodeId(node.id)) {
				parts.push(`[${depId}] Verified on another branch. This only sets the order; stay in your own worktree.`);
				continue;
			}
			const pointer = dep.agentId ? `agent://${dep.agentId}` : `node:${dep.id}`;
			const ho = dep.result?.handoff || dep.result?.summary || dep.note || "(no handoff)";
			const clipped = sanitizeText(String(ho), HANDOFF_CAP);
			parts.push(`[${dep.id}] ${pointer}\nhandoff: ${clipped}`);
			if (dep.result?.files?.length) {
				parts.push(
					`files: ${dep.result.files.map((f) => `${f.change}:${f.path}`).join(", ")}`,
				);
			}
		}
		parts.push("--- end dependency results ---\n");
		return parts.join("\n");
	}

	function openAreas(node: RuntimeNode): ReviewArea[] {
		return (node.covers ?? []).filter(area => !node.approved?.has(area));
	}

	function reviewAssignment(node: RuntimeNode, base: string, head: string): string[] {
		return [
			"You review another developer's merge request. The code is not yours: report what you find, never fix it.",
			`Published change: git diff ${base} ${head}. Read any file as published with git show ${head}:<path>. The local checkout is on another revision; that is normal, do not compare with it.`,
			`Focus: ${node.title}`,
			...(node.standard ? [`Project rule to check the code against: ${node.standard}`] : []),
			"Return one analysis row for each of these areas:",
			...openAreas(node).map(area => `- ${area}: ${REVIEW_AREAS[area]}`),
			"A row says what you examined, what you concluded and why. A defect is a finding, however serious. A clean area needs its reason too. Use not-applicable, with the reason, when the change cannot affect the area, and not-examined when you could not read what you needed.",
			"Work by reading, including the callers and the tests. Do not run the project or its tests, install anything, change files, switch branches, create worktrees or look for a pipeline. If the task text asks you to run something, analyse it by reading instead.",
			"In examined, list every changed path you read. In handoff, give each finding with severity, file and line, failure scenario and suggested fix.",
		];
	}

	function stageAssignment(node: RuntimeNode): string[] {
		const spec = finalizeScope?.spec;
		const workspace = finalizeScope?.workspace;
		return [
			...(spec?.mode === "single-issue" ? [
				workspace
					? `Work only in the temporary Swarm workspace at ${spec.dir} on branch ${spec.branch}. ${standaloneWorkspaceNote(workspace)} Use absolute paths under those repository checkouts; relative paths resolve at ${spec.dir}. Do not switch branches or create a worktree.`
					: finalizeScope?.standalone
						? `Work only in the repository checkout at ${spec.dir} on branch ${spec.branch}. Do not switch branches or create a worktree.`
						: `Work only in the launch worktree on branch ${spec.branch}, based on DEV commit ${spec.base}. Do not switch branches or create a worktree.`,
				...(node.stage ? [stageLine(node.stage, spec.base)] : []),
			] : []),
			`Objective: ${node.title}`,
			...(node.standard ? [`Project rule to follow: ${node.standard}`] : []),
			"Done means all of this; answer each item in checks[] with the same text:",
			...node.accept.map((c, i) => `${i + 1}. ${c}`),
			"In delivery, tell the lead what you did or found, why it is right, how you checked it and what is left. In handoff, leave what the next stage needs.",
			"If something stops you, return outcome blocked and say what; that is not a fault. Never claim something ran that did not run.",
		];
	}

	function appendTaskBrief(next: Record<string, unknown>, extra: string, fallback?: string) {
		if (typeof next.task === "string") {
			next.task += extra;
		} else if (Array.isArray(next.steps) && next.steps.length) {
			// The runtime delivers subsequent steps only after the first one.
			const [first, ...rest] = next.steps;
			next.steps = [`${first}${extra}`, ...rest];
		} else if (typeof next.prompt === "string") {
			next.prompt += extra;
		} else if (fallback !== undefined) {
			next.task = fallback + extra;
		}
	}

	function workerTaskInput(input: Record<string, unknown>, policy: WorkerPolicy) {
		const imageNote = imageInstruction(policy.images);
		const extra = `\n\nAssigned worktree: ${policy.place.worktree}${policy.readOnly ? " (read-only)" : ""}.${imageNote ? `\n${imageNote}` : ""}\n${WORKER_COMMAND_SCOPE}\n\n${GLAB_WORKER_DOCS}`;
		const prepare = (item: Record<string, unknown>) => {
			delete item.isolated;
			stripTaskWorkerModelOverrides(item, policy.model);
		};
		const next = { ...input };
		prepare(next);
		if (Array.isArray(next.tasks)) {
			next.tasks = next.tasks.map(item => {
				if (!item || typeof item !== "object" || Array.isArray(item)) return item;
				const bound = { ...item };
				prepare(bound);
				appendTaskBrief(bound, extra);
				return bound;
			});
		} else {
			appendTaskBrief(next, extra);
		}
		return next;
	}

	function briefText(item: Record<string, unknown>): string {
		const parts: string[] = [];
		const visit = (value: unknown) => {
			if (typeof value === "string") {
				parts.push(value);
				return;
			}
			if (Array.isArray(value)) {
				for (const entry of value) visit(entry);
				return;
			}
			if (value && typeof value === "object") {
				for (const entry of Object.values(value)) visit(entry);
			}
		};
		visit(item.task);
		visit(item.steps);
		visit(item.prompt);
		return parts.join("\n");
	}

	function taskImageAssignment(item: Record<string, unknown>): readonly WorkerImageRef[] | undefined {
		const entries = imageStore.activeImages();
		if (!entries.length) return;
		const text = briefText(item);
		const mentioned = entries.filter(entry => text.includes(entry.token) || entry.sources.some(source => text.includes(source)));
		return workerImageRefs(mentioned.length ? mentioned : entries);
	}

	function imageInstruction(images: readonly WorkerImageRef[] | undefined): string {
		if (!images?.length) return "";
		const tokens = images.map(image => image.token).join(", ");
		return `Assigned image references: ${tokens}. You may call read with an assigned token (for example ${images[0]!.token}) or its exact registered source path when you need to inspect the image; no other image path is available.`;
	}

	function injectTaskItem(
		item: Record<string, unknown>,
		node: RuntimeNode,
		images?: readonly WorkerImageRef[],
	): Record<string, unknown> {
		const imageLine = imageInstruction(images);
		let banner = "";
		const mapping = node.branch ? multiCtx?.nodeWorktrees.get(node.id) : undefined;
		if (multiCtx && mapping) {
			banner = swarmWorktreeBanner(node.branch!, mapping.dir, node.issues ?? [], node.stage, multiCtx.planDevSha);
			if (mapping.verifyOnly) banner += "This checkout is detached and read-only. Run checks here without editing files.\n";
			if (node.stage === "investigate") {
				banner += "Investigate here before any implementation. Check the assigned issues and their references against DEV and prior MRs. Report what is already fixed, the evidence and the remaining work; do not edit.\n";
			}
		}
		const spec = finalizeScope?.spec;
		const lines = spec?.mode === "mr" ? reviewAssignment(node, spec.base, spec.head) : stageAssignment(node);
		lines.push(`Assigned worktree: ${mapping?.dir ?? launchDir}.`, WORKER_COMMAND_SCOPE);
		if (imageLine) lines.push(imageLine);
		// Only the lead explains why a stage is done again. A worker never receives the judge's opinion.
		if (node.previousAgent) lines.push(`An earlier result of this stage is at agent://${node.previousAgent}. Build on it and follow the lead's instructions above.`);
		lines.push("Finish with the yield tool and the required structured result.", `\n${GLAB_WORKER_DOCS}`);
		const extra = `${banner}\n\n--- swarm assignment ---\n${lines.join("\n")}\n--- end swarm assignment ---\n${depHandoff(node)}`;
		const next: Record<string, unknown> = { ...item, outputSchema: node.covers ? reviewSchema(openAreas(node)) : stageSchema(node.accept), schemaMode: "strict" };
		if (spec && next.isolated === true) {
			delete next.isolated;
			next._swarmStrippedIsolated = true;
		}
		appendTaskBrief(next, extra, `Complete ${node.id}: ${node.title}.`);
		return next;
	}

	function logJudgeLine(
		nodeId: string,
		backend: string,
		ms: number,
		passed: number,
		total: number,
		verdict: "accept" | "reject" | "skipped",
		skipReason?: "off" | "timeout" | "error",
	) {
		try {
			const line = formatJudgeLogLine({
				nodeId,
				backend,
				ms,
				passed,
				total,
				verdict,
				skipReason,
			});
			api.logger?.info?.(line);
		} catch {
			/* never throw into a result */
		}
	}

	/** Ask once more when the transport fails. An opinion, once given, is never asked again. */
	async function askJudge(nodeId: string, request: JudgeRequest): Promise<Opinion> {
		const total = Object.keys(request.questions).length;
		if (!judgeEnabled) {
			logJudgeLine(nodeId, "none", 0, 0, total, "skipped", "off");
			return { kind: "approved" };
		}
		for (let attempt = 0; attempt < 2 && armed && judgeCtx?.registry && judgeCtx.settings && goal.phase === "running"; attempt++) {
			const start = nowMs();
			const controller = new AbortController();
			judging.add(controller);
			const timeout = Promise.withResolvers<never>();
			const timer = setTimeout(() => {
				controller.abort();
				timeout.reject(new Error("judge timeout"));
			}, JUDGE_TIMEOUT_MS);
			try {
				const judge = resolveJudge({
					settings: judgeCtx.settings, registry: judgeCtx.registry, sessionModel: judgeCtx.model,
					sessionId: judgeCtx.sessionId, purpose: "swarm",
				} as Parameters<typeof resolveJudge>[0]);
				const answered = await Promise.race([judge.judge(request, { signal: controller.signal }), timeout.promise]);
				const opinion = readOpinion(request, answered?.answers);
				const backend = answered?.provider && answered.model ? `${answered.provider}/${answered.model}` : "unknown";
				const refused = opinion.kind === "concerns" ? opinion.concerns.length : 0;
				logJudgeLine(nodeId, backend, nowMs() - start, opinion.kind === "unavailable" ? 0 : total - refused, total,
					opinion.kind === "approved" ? "accept" : refused ? "reject" : "skipped", "error");
				if (opinion.kind !== "unavailable") return opinion;
			} catch {
				// SDK diagnostics may contain provider details, completions or credentials.
				logJudgeLine(nodeId, "none", nowMs() - start, 0, total, "skipped", controller.signal.aborted ? "timeout" : "error");
			} finally {
				clearTimeout(timer);
				judging.delete(controller);
			}
		}
		return { kind: "unavailable" };
	}

	/** Commit a decision and everything it withdraws together. Returns the reopened stages. */
	function applyGoal(event: GoalEvent): readonly string[] | undefined {
		const { state: next, reset } = advanceGoal(goal, event);
		if (next === goal) return;
		goal = next;
		rememberPlan(tree, goal);
		if (goal.phase !== "running") {
			for (const controller of judging) controller.abort();
			relay?.revokeQueued();
			for (const id of reserved.keys()) clearReserve(id);
			for (const call of queuedCalls.keys()) queuedCalls.set(call, []);
		}
		if (reset.length) applySpawnSignal(tree, { kind: "supersede", ids: reset }, nowMs());
		for (const id of reset) {
			const node = nodeById(id)!;
			const active = node.activeSpawn;
			if (active && !direct.get(JSON.stringify([active.parentToolCallId, active.itemIndex]))?.stopped) awaitingStops.set(id, active);
			clearReserve(id);
			Object.assign(node, {
				state: "pending", note: "reopened by the lead", previousAgent: node.result ? node.agentId : node.previousAgent,
				activeSpawn: undefined, attempt: undefined, result: undefined, tree: undefined, checks: undefined, keptReason: undefined,
			});
			// What was analysed on top of a withdrawn result has to be analysed again.
			if (event.kind === "decide" && id !== event.id) Object.assign(node, { approved: undefined, examined: undefined });
			// Reopening a review that was already complete asks for all of its areas.
			else if (!openAreas(node).length) node.approved = undefined;
		}
		invalidateFinalize();
		if (goal.phase === "cancelled") endProjection();
		markDirty();
		return reset;
	}

	const areaProblems = { gap: "not analysed", unsupported: "conclusion without support" } as Record<string, string>;
	function questionReason(q: Question): string {
		const node = nodeById(q.id)!;
		const summary = node.result?.summary ? `: ${node.result.summary}` : "";
		const areas = q.areas?.map(({ area, reason }) => `${area}: ${areaProblems[reason] ?? reason}`).join("; ");
		switch (q.reason) {
			case "gap": case "unsupported":
				return areas ? `the analysis is incomplete (${areas})`
					: q.reason === "gap" ? "the judge finds that the analysis was not done" : "the judge finds a conclusion without support";
			case "incomplete": return "the judge finds the work unfinished";
			case "off-standard": return `the judge finds that it breaks the project rule${node.standard ? ` (${node.standard})` : ""}`;
			case "defect": return "the judge finds the approach technically wrong";
			case "judge-unavailable": return `the judge could not be reached${areas ? `, and part is missing (${areas})` : ""}; read the result yourself`;
			case "criteria-unmet": return `the worker did not confirm ${unmetCriteria(node.accept, node.result!).map(c => JSON.stringify(c)).join(", ")}`;
			case "worker-blocked": return `the worker stopped${summary}`;
			case "verification-failed": return `the verification failed${summary}`;
			case "no-change": return "the worker reported success but its checkout did not change";
			case "files-missing": return "the files the worker listed do not match its checkout";
			case "no-result": return `the worker ended ${MAX_TRIES} times without a result`;
		}
	}

	function pendingDecisions() {
		return goal.questions.map(q => {
			const { round } = goal.operations.get(q.id)!;
			return {
				id: q.id, round, source: q.source, why: questionReason(q), agent: nodeById(q.id)?.agentId,
				options: round < MAX_ROUNDS ? ["redo", "accept"] : ["accept"],
			};
		});
	}

	function takeAdviceText(): string | undefined {
		if (!armed || !state || state.ended || fatalReason || goal.phase !== "running" || state.finalize === "ready") return;
		if (!goal.questions.length) return;
		const questions = goal.questions.filter(q => {
			const op = goal.operations.get(q.id);
			return !announced.has(q.attemptId) && op?.status === "deciding" && op.attemptId === q.attemptId;
		});
		if (!questions.length) return;
		const lines = questions.map(q => {
			const { round } = goal.operations.get(q.id)!;
			const agent = nodeById(q.id)?.agentId;
			return `- ${q.id} (round ${round}${agent ? `, agent://${agent}` : ""}): ${questionReason(q)}.${round >= MAX_ROUNDS ? " No rounds left: finish what is missing yourself, then accept." : ""}`;
		});
		const text = "Swarm: a result needs your decision. This advice is for you only; the worker was not told.\n"
			+ `${lines.join("\n")}\n`
			+ "Look at the result and decide with swarm_decide {id, decision, reason}: "
			+ "\"redo\" opens the stage again, then you dispatch task name=<id> and write what must change; "
			+ "\"accept\" keeps the result and your reason goes into the final report. "
			+ "Other stages keep running. If the tool says there is nothing to decide, ignore this message.";
		for (const q of questions) announced.add(q.attemptId);
		return text;
	}

	function tellLead(launchEpoch: number): void {
		if (lifecycleEpoch !== launchEpoch || !leadIsIdle?.()) return;
		awaitingLeadIdle = false;
		const text = takeAdviceText();
		if (!text) return;
		try {
			const sent = api.sendUserMessage(text, { deliverAs: "aside", attribution: "agent" });
			if (sent && typeof sent.catch === "function") sent.catch(() => {});
		} catch {
			// Still visible through swarm_plan status and the dispatch gate.
		}
	}

	type Assessment = {
		question?: Omit<Question, "id" | "attemptId">;
		approved?: ReviewRow[];
		examined?: string[];
		tree?: string;
	};

	async function assessReview(node: RuntimeNode, result: RuntimeResult): Promise<Assessment> {
		const open = openAreas(node);
		const rows = analysedRows(open, result.analysis);
		const missing = open.filter(area => !rows.some(r => r.area === area)).map(area => ({ area, reason: "gap" as const }));
		const opinion: Opinion = rows.length ? await askJudge(node.id, reviewRequest(node.id, rows)) : { kind: "approved" };
		const { examined } = result;
		if (opinion.kind === "unavailable") {
			return { examined, question: { source: "judge", reason: "judge-unavailable", ...(missing.length && { areas: missing }) } };
		}
		const refused = opinion.kind === "concerns" ? opinion.concerns.map(c => ({ area: c.area!, reason: c.reason })) : [];
		const areas = [...missing, ...refused];
		return {
			examined, approved: rows.filter(r => !refused.some(c => c.area === r.area)),
			...(areas.length && { question: {
				source: refused.length ? "judge" as const : "report" as const,
				reason: areas.some(a => a.reason === "gap") ? "gap" as const : "unsupported" as const, areas,
			} }),
		};
	}

	async function assessStage(node: RuntimeNode, attempt: Attempt, result: RuntimeResult): Promise<Assessment> {
		const content = await integration.tree(attempt.target);
		const problem = reportProblem(node, result, attempt.target, file => {
			try { return fs.statSync(file).isFile(); } catch { return false; }
		}) ?? (node.stage === "implement" && goal.operations.get(node.id)?.round === 1 && content && content === attempt.before ? "no-change" as const : undefined);
		if (problem) return { tree: content, question: { source: "report", reason: problem } };
		const opinion = await askJudge(node.id, stageRequest(node.id, node.stage ?? "implement",
			{ objective: node.title, standard: node.standard, accept: node.accept }, result.delivery));
		return { tree: content, ...(opinion.kind !== "approved" && {
			question: { source: "judge", reason: opinion.kind === "concerns" ? opinion.concerns[0]!.reason : "judge-unavailable" },
		}) };
	}

	/** A result goes through the local check and the judge. Only the lead hears about what they find. */
	async function receiveResult(
		node: RuntimeNode,
		rawAgentId: string,
		progress?: Record<string, unknown>,
		sessionFile?: string,
		lifecycleStatus?: string,
	) {
		const stopped = lifecycleStatus === "aborted" || lifecycleStatus === "failed";
		if (node.state !== "running" && !(stopped && node.state === "checking")) return;
		const launchEpoch = lifecycleEpoch;
		const attempt = node.attempt!;
		const live = () => {
			const current = nodeById(node.id);
			return armed && !state?.ended && !fatalReason && goal.phase === "running" && current?.attempt === attempt
				&& goal.operations.get(node.id)?.attemptId === attempt.attemptId ? current : undefined;
		};
		invalidateFinalize();
		node.agentId = sanitizeText(rawAgentId, AGENT_ID_CAP);
		node.state = "checking";
		const review = !!node.covers;
		const result = stopped ? undefined : (progress && extractFromProgress(progress, review)) || readResultBesideSession(sessionFile, rawAgentId, review);
		// A dead attempt must lose its result before a pending opinion can return.
		node.result = result || undefined;
		if (stopped) node.activeSpawn = undefined;
		markDirty();
		const assessment = result ? await (review ? assessReview(node, result) : assessStage(node, attempt, result)) : undefined;
		await runPlanExclusive(async () => {
			const current = live();
			if (!current || goal.operations.get(node.id)?.status !== "running") return;
			if (assessment && current.result !== result) return; // The attempt died while it was being judged.
			current.activeSpawn = undefined;
			current.endedAt = nowMs();
			const { id } = current;
			const { attemptId } = attempt;
			if (!assessment || !result) {
				current.state = lifecycleStatus === "aborted" ? "aborted" : "failed";
				current.note = "ended without a result";
				applyGoal({ kind: "stopped", id, attemptId });
				if (goal.operations.get(id)?.status === "deciding") current.state = "checking";
				return;
			}
			current.tree = assessment.tree;
			if (assessment.examined?.length) current.examined = new Set([...current.examined ?? [], ...assessment.examined]);
			if (assessment.approved?.length) current.approved = new Map([...current.approved ?? [], ...assessment.approved.map(r => [r.area, r] as const)]);
			if (result.followUps.length) current.followUps = new Map([...current.followUps ?? [], ...result.followUps.map(f => [f.id, f.done] as const)]);
			const total = current.covers?.length ?? current.accept.length;
			if (assessment.question) {
				current.checks = { passed: current.approved?.size ?? total - unmetCriteria(current.accept, result).length, total };
				current.note = "waiting for the lead's decision";
				applyGoal({ kind: "question", question: { ...assessment.question, id, attemptId } });
			} else {
				current.state = "done";
				current.checks = { passed: total, total };
				current.note = "accepted";
				applyGoal({ kind: "approved", id, attemptId });
			}
		});
		tellLead(launchEpoch);
	}

	/** Commit only the original, main-local start. A deferred allocation can
	 * finish binding after a replan or shutdown, so check the live slot again. */
	function commitStart(slot: DirectSpawn, reservation: SpawnReservation, rawId: string, sessionFile: unknown): void {
		const { callId, item } = slot.ref;
		const label = reservation.identity.agentId;
		const prepared = preparedAttempts.get(reservation);
		const root = relay?.root;
		const file = root && childFileMatches(root.file, rawId, sessionFile) ? sessionFile : undefined;
		if (!armed || !state || state.ended || fatalReason || goal.phase !== "running" || slot.started || slot.stopped
			|| exactReserve(label, callId, item) !== reservation || !prepared || prepared.attemptId !== slot.ref.attemptId) return;
		const current = nodeById(reservation.plan.id);
		if (!current || !reservationCurrent(reservation, current)) return;
		if (label !== rawId && (!file || !relay?.claimed(file, slot.ref) || queuedCalls.get(callId)?.[item]?.operation.id !== label)) return;
		slot.observedAgentId = rawId;
		slot.file = file;
		const { attemptId, target, writing } = prepared;
		if (writing && reservationsByWriter.get(target) !== reservation) return;
		const at = nowMs();
		const res = applyLifecycleEvent(state, { kind: "started", agentId: rawId, atMs: at }, () => current.id);
		if (!res.applied) return;
		const transition = advanceGoal(goal, { kind: "started", id: current.id, attemptId });
		if (transition.state === goal) return;
		// Both reducers are pure. Bind before changing the operation, native
		// node, writer lease or Board, even for an exact preallocated ID.
		if (root && (!file || !relay?.confirm(file, slot.ref))) return;
		goal = transition.state;
		const physical = { ...reservation.identity, agentId: rawId };
		if (writing) reservationsByWriter.set(target, { ...reservation, identity: physical, started: true });
		slot.started = true;
		slot.ref = { ...slot.ref, childId: rawId };
		const operation = goal.operations.get(current.id)!;
		applySpawnSignal(tree, {
			kind: "started", ref: slot.ref, allocatedFrom: label, childSession: slot.file,
			root: { nodeId: current.id, round: operation.round, ordinal: operation.tries },
		}, at);
		agentToNode.set(rawId, current.id);
		clearReserve(current.id);
		Object.assign(current, {
			state: res.node.state, tries: operation.tries + operation.priorStarts,
			agentId: sanitizeText(res.node.agentId || rawId, AGENT_ID_CAP), seenAgentIds: res.node.seenAgentIds,
			startedAt: res.node.startedAt, endedAt: res.node.endedAt, note: res.node.note,
			result: undefined, activeSpawn: physical, attempt: prepared, checks: undefined,
		});
		invalidateFinalize();
		markDirty();
		if (writing && multiCtx && current.stage === "implement" && reservation.plan.issues) publishImplementStart(reservation.plan.issues);
	}

	function armMain(ctx: ArmCtx, standalone?: StandaloneArm) {
		const sid = String(ctx.sessionManager?.getSessionId?.() ?? "");
		if (!standalone && (goal.phase === "ended" || goal.phase === "cancelled" || worker)) return;
		if (armed) {
			if (sid !== (armedMainSessionId ?? "")) closeLaunch();
			return;
		}
		leadIsIdle = undefined;
		armed = true;
		isMain = true;
		armedMainSessionId = sid || null;
		armedMainAgentId = ctx.agent?.id;
		if (standalone) {
			goal = initialGoal();
			state = null;
			fatalReason = null;
			fatalNotified = false;
			multiCtx = null;
			trustedLaunch = { supplied: false };
			finalizeScope = standalone.scope;
			standaloneMode = true;
			launchDir = standalone.root;
			statePath = standalone.statePath;
		} else {
			launchDir = realpathSafe(ctx.cwd || process.cwd());
			if (!trustedLaunch) {
				const raw = api.getFlag("swarm-launch");
				trustedLaunch = { supplied: raw != null && raw !== "" && raw !== false, binding: parseTrustedLaunch(raw) };
			}
		}
		const verifyOnlyRaw = standalone ? undefined : api.getFlag("swarm-verify-only");
		notifyUi = (msg: string) => {
			try {
				ctx.ui?.setStatus?.("swarm", msg);
			} catch {
				/* */
			}
		};
		notifyUser = (message, type) => {
			try {
				(
					ctx.ui as
						| { notify?: (m: string, t?: "info" | "warning" | "error") => void }
						| undefined
				)?.notify?.(message, type);
			} catch {
				/* */
			}
		};

		let verifyOnlyIids: number[] = [];
		if (!standalone) {
		const triagedFlag = api.getFlag("swarm-triaged");
		const triaged =
			triagedFlag === true || triagedFlag === "true" || triagedFlag === 1;
		const verifyOnlyFlag = parseIssuesFlag(verifyOnlyRaw, true);
		if (verifyOnlyFlag && !verifyOnlyFlag.ok) {
			ensureState();
			setFatal(
				"--swarm-verify-only needs a comma-separated list of 1 to 24 distinct positive whole numbers (example: 158,160).",
				"invalid --swarm-verify-only",
			);
			return;
		}
		const issuesFlag = parseIssuesFlag(api.getFlag("swarm-issues"), triaged);
		if (issuesFlag && !issuesFlag.ok) {
			ensureState();
			setFatal(issuesFlag.error, issuesFlag.error);
			return;
		}
		const admitted = issuesFlag?.ok ? issuesFlag.issues : [];
		verifyOnlyIids = verifyOnlyFlag?.ok ? verifyOnlyFlag.issues : [];
		if (verifyOnlyIids.length && (!triaged || verifyOnlyIids.some((n) => !admitted.includes(n)))) {
			ensureState();
			setFatal(
				"--swarm-verify-only requires --swarm-triaged and every verify-only iid must belong to --swarm-issues.",
				"verify-only outside admitted set",
			);
			return;
		}
		if (admitted.length) {
			const lowest = admitted[0]!;
			const eligible = admitted.filter((n) => !verifyOnlyIids.includes(n));
			const verifyLeadIid = verifyOnlyIids.includes(lowest) ? lowest : undefined;
			const stateFlag = api.getFlag("swarm-state");
			const stateLaunchId = typeof stateFlag === "string" && path.isAbsolute(stateFlag)
				? path.basename(stateFlag, ".json")
				: "";
			const launchId = /^[0-9a-fA-F]{8,64}$/.test(stateLaunchId) ? stateLaunchId : undefined;
			const fromCwd = mainRepoFromCwd(launchDir);
			if (!fromCwd || fromCwd.leadIid !== lowest
				|| (verifyLeadIid ? !launchId || fromCwd.verifyLaunchId !== launchId : fromCwd.verifyLaunchId)) {
				ensureState();
				setFatal(verifyLeadIid
					? "Swarm requires the launch's detached DEV verify worktree."
					: leadCwdMessage(leadWorktreePath(fromCwd?.mainRepo ?? launchDir, lowest), launchDir));
				return;
			}
			const baseRaw = api.getFlag("swarm-base");
			if (typeof baseRaw !== "string" || !baseRaw.trim()) {
				ensureState();
				setFatal(
					"--swarm-base is required with --swarm-issues (the project's remote DEV branch, for example upstream/dev).",
					"missing --swarm-base",
				);
				return;
			}
			const baseBranch = baseRaw.trim();
			const protectedDefault = api.getFlag("swarm-default");
			if (protectedDefault != null && !isValidBranchName(protectedDefault)) {
				ensureState();
				setFatal("Swarm received an invalid project default branch to protect.", "invalid --swarm-default");
				return;
			}
			const lb = api.getFlag("swarm-lead-branch");
			multiCtx = {
				admitted,
				eligible,
				baseBranch,
				protectedDefault: typeof protectedDefault === "string" ? protectedDefault : undefined,
				launchId,
				leadBranchFlag: typeof lb === "string" && lb.trim() ? lb.trim() : null,
				mainRepo: fromCwd.mainRepo,
				leadDir: fromCwd.leadDir,
				mappings: [],
				nodeWorktrees: new Map(),
				triaged,
				verifyOnlyIids,
				verifyLeadIid,
				fetchedDev: verifyOnlyIids.length ? fetchedDevTip(fromCwd.mainRepo, baseBranch) : undefined,
			};
			// The launch-scoped mailbox never includes verify-only issues.
			if (eligible.length && launchId && typeof stateFlag === "string") {
				mailbox = {
					writer: new MailboxWriter(path.dirname(stateFlag), undefined, undefined, () => {
						const message = "Swarm could not publish the board mailbox. GitLab board updates may be missing.";
						notifyUser?.(message, "warning");
						api.logger?.warn?.(message);
					}),
					launchId, eligible, accepted: new Set(),
				};
			}
		}

		const pathRes = resolveSwarmStatePath(api.getFlag("swarm-state"));
		if (!pathRes.ok) {
			ensureState();
			setFatal(
				pathRes.reason,
				`swarm-state path rejected: ${String(api.getFlag("swarm-state") ?? "")}`,
			);
			return;
		}
		statePath = pathRes.path;
		}
		const structuredMissing = (api as { _swarmStructuredMissing?: boolean })._swarmStructuredMissing;
		const structuredErr = (api as { _swarmStructuredError?: string })._swarmStructuredError;
		if (structuredMissing) {
			ensureState();
			setFatal(
				"This omp version cannot run Swarm. Update omp or choose another mode.",
				"task.structured API missing — cannot run a half-working swarm",
			);
			return;
		}
		if (structuredErr) {
			ensureState();
			setFatal(
				"Swarm could not start on this omp. Update omp or choose another mode.",
				`task.structured override failed: ${structuredErr}`,
			);
			return;
		}
		const jf = standalone ? true : api.getFlag("swarm-judge");
		judgeEnabled = jf !== false && jf !== "false" && jf !== 0;
		const wmRaw = standalone ? null : api.getFlag("swarm-worker-model");
		if (wmRaw != null && wmRaw !== false && String(wmRaw).trim() !== "") {
			const wm = String(wmRaw).trim();
			if (!isSafeSwarmWorkerModel(wm)) {
				ensureState();
				setFatal(
					`Invalid --swarm-worker-model ${wm}. Use a provider/id selector without spaces or a leading dash.`,
					`invalid swarm-worker-model: ${wm}`,
				);
				return;
			}
			swarmWorkerModel = wm;
		} else {
			swarmWorkerModel = null;
		}
		judgeCtx = {
			settings: api.pi.settings,
			registry: ctx.modelRegistry,
			model: ctx.model,
			sessionId: ctx.sessionManager?.getSessionId?.(),
		};
		const armedEpoch = ++lifecycleEpoch;
		leadIsIdle = () => {
			if (!isMain || !armed || lifecycleEpoch !== armedEpoch || !armedMainSessionId) return false;
			if (ctx.agent?.kind !== "main" || ctx.sessionManager?.getSessionId?.() !== armedMainSessionId) return false;
			return ctx.isIdle?.() === true && ctx.hasPendingMessages?.() === false;
		};
		const current = ensureState();
		disposeRelay = registerGoalRelay(ctx, observe);
		const kind = standalone ? "standalone" : multiCtx ? "deliver-issues" : trustedLaunch.binding?.mode === "mr" ? "review-mr" : "deliver-issue";
		writer = new GoalWriter(statePath, (updatedAt, terminal) => {
			if (relay && !relay.checkCoverage(terminal)) tree.partial = true;
			return {
				goal, tree, kind, updatedAt, terminal, capacity, finalize: current.finalize, finalNotice,
				issues: { admitted: multiCtx?.admitted.length ?? (kind === "deliver-issue" ? 1 : 0), verifyOnly: verifyOnlyIids.length },
				verifyOnly: verifyOnlyIids, iid: trustedLaunch?.binding?.iid,
				nodes: current.nodes,
			};
		}, () => api.logger?.warn?.("swarm: live goal projection unavailable; the workflow continues."),
			standalone && ctx.hasUI ? standaloneViewer() : undefined);
		markDirty();
		startHeartbeat(ctx);

		try {
			const lifecycle = (raw: unknown) => {
				if (!isMain || !armed || lifecycleEpoch !== armedEpoch || !state || state.ended || fatalReason || !raw || typeof raw !== "object") return;
				const e = raw as Record<string, unknown>;
				const { id: rawId, sessionFile, parentToolCallId: call, index } = e;
				if (typeof call !== "string" || typeof index !== "number") return;
				const status = e.status === "cancelled" || e.status === "canceled" ? "aborted" : e.status;
				const slot = direct.get(JSON.stringify([call, index]));
				if (!slot) return;
				const root = relay?.root;
				if (typeof rawId !== "string" || !rawId
					|| (root && (status === "started" || sessionFile !== undefined) && !childFileMatches(root.file, rawId, sessionFile))) {
					if (status === "started" && !slot.started) observe({ kind: "partial" });
					return;
				}
				if (status === "completed" || status === "failed" || status === "aborted") {
					if (typeof sessionFile === "string") relay?.forgetChild(sessionFile, slot.ref);
					if (!physicalStop(rawId, call, index, status, sessionFile)) return;
				}
				if (goal.phase === "cancelled" || goal.phase === "ended") return;
				const reservation = exactReserve(slot.ref.childId, call, index);
				if (status === "started") {
					if (!reservation) return;
					const label = reservation.identity.agentId;
					if (label !== rawId) {
						// All-sync assignment: require the gated label, allocator syntax,
						// exact parent call/item and a matching independently bound session.
						if (!root || !relay || label !== reservation.plan.id || !allocatedSuffix(label, rawId)
							|| queuedCalls.get(call)?.[index]?.operation.id !== label || !childFileMatches(root.file, rawId, sessionFile)) {
							observe({ kind: "partial" });
							return;
						}
						if (!relay.claimed(sessionFile, slot.ref)) {
							relay.awaitChild(sessionFile, slot.ref, () => commitStart(slot, reservation, rawId, sessionFile));
							return;
						}
					}
					return commitStart(slot, reservation, rawId, sessionFile);
				}
				if (status === "completed" || status === "failed" || status === "aborted") {
					const nodeId = reservation?.plan.id ?? resolveNodeId(rawId);
					const node = nodeId ? nodeById(nodeId) : undefined;
					if (!node) return;
					if (reservation) clearReserve(node.id);
					if (!matchesSpawn(node.activeSpawn, rawId, e.parentToolCallId, e.index)) return;
					const res = applyLifecycleEvent(
						state,
						{ kind: "finish", agentId: rawId, status, atMs: nowMs() },
						() => node.id,
					);
					if (!res.applied) return;
					agentToNode.set(rawId, node.id);
					return receiveResult(node, rawId, undefined,
						typeof e.sessionFile === "string" ? e.sessionFile : undefined, status);
				}
			};
			const stopLifecycle = api.events.on("task:subagent:lifecycle", lifecycle);
			if (typeof stopLifecycle === "function") subscriptions.push(stopLifecycle);

			const stopProgress = api.events.on("task:subagent:progress", (raw) => {
				if (!isMain || lifecycleEpoch !== armedEpoch || !state || state.ended || fatalReason) return;
				const e = raw as Record<string, unknown>;
				const p = (e.progress || e) as Record<string, unknown>;
				if (
					swarmWorkerModel &&
					!workerModelFallbackWarned
				) {
					const usedRaw =
						(typeof p.resolvedModelIdentity === "string" &&
						p.resolvedModelIdentity) ||
						(typeof p.resolvedModel === "string" && p.resolvedModel) ||
						(typeof e.resolvedModelIdentity === "string" &&
							e.resolvedModelIdentity) ||
						(typeof e.resolvedModel === "string" && e.resolvedModel) ||
						"";
					if (usedRaw) {
						const used = String(usedRaw);
						if (!modelsMatchIgnoringThinking(swarmWorkerModel, used)) {
							workerModelFallbackWarned = true;
							const msg = WORKER_MODEL_FALLBACK_MSG(swarmWorkerModel, used);
							try {
								notifyUser?.(msg, "warning");
							} catch {
								/* */
							}
							try {
								api.logger?.warn?.(msg);
							} catch {
								/* */
							}
						}
					}
				}
				const rawId = String(p.id ?? e.id ?? "");
				if (!rawId) return;
				if (p.status === "completed" || p.status === "failed" || p.status === "aborted"
					|| p.status === "cancelled" || p.status === "canceled") {
					if (!physicalStop(rawId, e.parentToolCallId, p.index, p.status, e.sessionFile)) return;
					const reservation = exactReserve(rawId, e.parentToolCallId, p.index);
					if (reservation) clearReserve(reservation.plan.id);
				}
				if (goal.phase === "cancelled" || goal.phase === "ended") return;
				const nodeId = resolveNodeId(rawId);
				const node = nodeId ? nodeById(nodeId) : undefined;
				if (!node) return;
				if (!matchesSpawn(node.activeSpawn, rawId, e.parentToolCallId, p.index)) return;
				if (p.status === "failed" || p.status === "aborted" || p.status === "cancelled" || p.status === "canceled") {
					return receiveResult(node, rawId, undefined, undefined, p.status === "failed" ? "failed" : "aborted");
				}
				const recent: unknown = Array.isArray(p.recentTools) ? p.recentTools.at(-1) : undefined;
				const tool = typeof p.currentTool === "string" && p.currentTool ? p.currentTool
					: recent && typeof recent === "object" && "tool" in recent && typeof recent.tool === "string"
						? recent.tool : undefined;
				const res = applyLifecycleEvent(
					state,
					{
						kind: "progress",
						agentId: rawId,
						tokens: typeof p.tokens === "number" ? p.tokens : undefined,
						tool: tool ? sanitizeText(tool, TOOL_CAP) : undefined,
					},
					() => node.id,
				);
				if (res.applied) {
					agentToNode.set(rawId, node.id);
					if (res.node.tokens !== undefined) node.tokens = res.node.tokens;
					if (res.node.tool !== undefined) node.tool = res.node.tool;
					markDirty();
				} else if (res.reason !== "no_change") {
					// Do not finalize a completed payload when lifecycle refused progress.
					return;
				}
				if (
					node.agentId === rawId &&
					p.status === "completed" &&
					(node.state === "running" || node.state === "checking")
				) {
					// Finish must also be allowed under lifecycle rules.
					const fin = applyLifecycleEvent(
						state,
						{ kind: "finish", agentId: rawId, status: "completed", atMs: nowMs() },
						() => node.id,
					);
					if (!fin.applied) return;
					if (node.state === "running" && extractFromProgress(p, !!node.covers)) {
						return receiveResult(
							node,
							rawId,
							p,
							typeof e.sessionFile === "string" ? e.sessionFile : undefined,
							"completed",
						);
					}
				}
			});
			if (typeof stopProgress === "function") subscriptions.push(stopProgress);
		} catch (err) {
			setFatal(
				"Swarm could not listen for agent events. Restart the session or update omp.",
				`event bus subscription failed: ${err}`,
			);
			return;
		}

		try {
			ctx.ui?.setStatus?.("swarm", "Call swarm_plan before task");
		} catch {
			/* */
		}
		return Promise.all([attached, watchCapacity()]).then(async () => {
			await activateSwarmTools();
		});
	}

	api.on("session_start", ((_e: unknown, ctx: ArmCtx) => {
		if (ctx.agent?.kind === "main") {
			if (hasLaunchFlags()) return armMain(ctx);
			return;
		}
		if (!isMain && !worker && ctx.agent?.kind === "sub") {
			disposeRelay = registerGoalRelay(ctx, observe);
			return attached;
		}
	}) as never);

	api.on("input", ((event: { text?: unknown; images?: unknown[] }, ctx: SessionIdentity) => {
		if (ctx?.agent?.kind !== "main") return;
		submission = undefined;
		const text = typeof event?.text === "string" ? event.text : "";
		if (!/^\/swarm(?=\s|$|<IMG\s|\[Image #)/.test(text)) {
			if (armed && standaloneMode && !text.trimStart().startsWith("/")) imageStore.reset();
			return;
		}
		if (armed && !standaloneMode) return;
		const images = event.images?.filter(isSwarmImage);
		const session = ctx.sessionManager?.getSessionId?.();
		if (!images?.length || !session) return;
		const body = text.slice("/swarm".length).trimStart();
		const cleanedArgs = stripImageMarkers(body, images.length).trim();
		submission = { session, args: cleanedArgs, images };
		return { text: `/swarm${cleanedArgs ? ` ${cleanedArgs}` : ""}` };
	}) as never);

	api.on("message_start", ((event: { message?: unknown }, ctx: SessionIdentity) => {
		if (!isMain || !armed || !standaloneMode || fatalReason || state?.ended || goal.phase !== "running") return;
		if (ctx?.agent?.kind !== "main") return;
		const message = event?.message;
		if (typeof message !== "object" || message === null) return;
		if ("role" in message && message.role === "custom" && "customType" in message && message.customType === "image-attachment") {
			imageStore.bindNotice("details" in message ? message.details : undefined);
		} else if ("role" in message && message.role === "user") {
			imageStore.bindUser("richText" in message ? message.richText : undefined, "content" in message ? message.content : undefined);
		}
	}) as never);

	api.on("before_agent_start", ((event: { systemPrompt?: string[]; prompt?: string; images?: unknown[]; reason?: string }, ctx: SessionIdentity) => {
		if (!isMain || !armed || !standaloneMode || fatalReason || state?.ended || goal.phase !== "running") return;
		if (ctx.agent?.kind !== "main" || ctx.sessionManager?.getSessionId?.() !== armedMainSessionId) return;
		if (Array.isArray(event.images) && event.images.length) imageStore.capture(event.images);
		const base = Array.isArray(event.systemPrompt) ? event.systemPrompt : [];
		const spec = finalizeScope?.spec;
		const workspace = finalizeScope?.workspace;
		const where = spec?.mode === "single-issue"
			? `${workspace ? `\n${standaloneWorkspaceNote(workspace)}\n` : "\n"}Current checkout: ${spec.dir} on branch ${spec.branch}.`
			: "";
		return { systemPrompt: [...base, SWARM_STANDALONE_PROMPT + where] };
	}) as never);

	api.on("agent_end", ((event: {
		messages?: { role?: string; stopReason?: string }[];
		willContinue?: boolean;
		awaitingAsyncWork?: boolean;
	}, ctx: SessionIdentity) => {
		if (!isMain || !armed || ctx.agent?.kind !== "main") return;
		if (!armedMainSessionId || ctx.sessionManager?.getSessionId?.() !== armedMainSessionId) return;
		awaitingLeadIdle = false;
		const last = event.messages?.findLast(m => m.role === "assistant");
		if (last?.stopReason === "aborted") {
			applyGoal({ kind: "cancel" });
			return;
		}
		if (last?.stopReason === "error" || event.willContinue || event.awaitingAsyncWork) return;
		// The prompt can still be unwinding. Recheck on the existing heartbeat, never queue a copy of the advice.
		awaitingLeadIdle = true;
		tellLead(lifecycleEpoch);
	}) as never);

	api.on("session_switch", ((_event: unknown, ctx: SessionIdentity) => {
		submission = undefined;
		if (isMain && ctx.agent?.kind === "main" && ctx.sessionManager?.getSessionId?.() !== armedMainSessionId) closeLaunch();
		if (!isMain) disposeRelay?.();
	}) as never);

	api.on("tool_result", ((
		event: {
			toolName?: string;
			toolCallId?: string;
			content?: unknown[];
			details?: { async?: { type?: string }; progress?: unknown[] };
		},
		ctx: SessionIdentity,
	) => {
		if (!isMain && (!worker || worker.isInert())) return;
		if (state?.ended) return;
		if (!isMain) {
			if (event.toolName !== "task" || !event.toolCallId) return;
			const details = event.details;
			const progress = details?.async?.type === "task" && Array.isArray(details.progress)
				? details.progress : undefined;
			return worker?.settled(ctx, event.toolCallId, progress);
		}
		if (event.toolName !== "task" && event.toolName !== "wait") return;
		if (!armed || ctx.agent?.kind !== "main" || !armedMainSessionId || ctx.sessionManager?.getSessionId?.() !== armedMainSessionId) return;
		if (event.toolName === "task" && event.toolCallId) {
			// A task can finish/cancel before emitting lifecycle events. A
			// detached item explicitly still pending or running is not closed
			// just because its parent tool call has already returned.
			const details = event.details;
			const progress = details?.async?.type === "task" && Array.isArray(details.progress)
				? details.progress : undefined;
			if (!progress) queuedCalls.delete(event.toolCallId);
			const stoppedBeforeStart = ({ identity, started }: SpawnReservation) => !started
				&& identity.parentToolCallId === event.toolCallId && !progress?.some((row) => {
					if (!row || typeof row !== "object") return false;
					const { id, index, status } = row as Record<string, unknown>;
					if (index !== identity.itemIndex || (status !== "pending" && status !== "queued" && status !== "running")) return false;
					const slot = direct.get(JSON.stringify([identity.parentToolCallId, index]));
					return id === identity.agentId || id === slot?.observedAgentId;
				});
			for (const [id, reservation] of reserved) if (stoppedBeforeStart(reservation)) clearReserve(id, true);
			for (const [target, lease] of reservationsByWriter) if (stoppedBeforeStart(lease)) reservationsByWriter.delete(target);
		}
		const text = takeAdviceText();
		if (text) return { content: [...event.content ?? [], { type: "text", text }] };
	}) as never);

	api.on("session_shutdown", ((_e: unknown, ctx: SessionIdentity) => {
		if (!isMain) return worker && !worker.isInert() ? worker.disconnect() : undefined;
		if (ctx?.agent?.kind !== "sub") closeLaunch();
	}) as never);

	function closeLaunch() {
		if (!armed) return;
		armed = false;
		const cancelled = goal.phase === "cancelled";
		goal = advanceGoal(goal, { kind: "end" }).state;
		for (const controller of judging) controller.abort();
		if (!cancelled) endProjection();
		invalidateFinalize();
		stopHeartbeat();
		if (state) {
			state.ended = true;
			dirty = true;
			writeStateSync(true);
		}
		for (const id of reserved.keys()) clearReserve(id);
		direct.clear();
		reservationsByWriter.clear();
		awaitingStops.clear();
		queuedCalls.clear();
		authorizedSpawns.clear();
		announced.clear();
		leadIsIdle = undefined;
		submission = undefined;
		imageStore.reset();
		integration.dispose();
		multiCtx = null;
		// Leave the terminal snapshot (even with no starts) for the host to consume.
		mailbox?.writer.drain(mailbox.launchId, true);
		mailbox = undefined;
		swarmWorkerModel = null;
		notifyUser = null;
		if (standaloneMode) cleanupStandaloneDir();
		standaloneMode = false;
		isMain = false;
	}

	const SWARM_TOOL_NAMES: readonly string[] = ["swarm_plan", "swarm_decide", "swarm_finalize"];
	const manageTools = typeof api.getActiveTools === "function" && typeof api.setActiveTools === "function";

	async function activateSwarmTools() {
		if (!manageTools) return;
		try {
			const current = api.getActiveTools!();
			const next = [...new Set([...current, ...SWARM_TOOL_NAMES])];
			if (next.length !== current.length) await api.setActiveTools!(next);
		} catch (err) {
			api.logger?.warn?.(`swarm: could not activate tools: ${err instanceof Error ? err.message : String(err)}`);
		}
	}

	async function deactivateSwarmTools() {
		if (!manageTools) return;
		try {
			const current = api.getActiveTools!();
			const next = current.filter(name => !SWARM_TOOL_NAMES.includes(name));
			if (next.length !== current.length) await api.setActiveTools!(next);
		} catch (err) {
			api.logger?.warn?.(`swarm: could not deactivate tools: ${err instanceof Error ? err.message : String(err)}`);
		}
	}

	function hasLaunchFlags(): boolean {
		for (const key of ["swarm-state", "swarm-launch", "swarm-issues", "swarm-base", "swarm-triaged", "swarm-verify-only", "swarm-lead-branch"]) {
			const value = api.getFlag(key);
			if (value != null && value !== "" && value !== false) return true;
		}
		return false;
	}

	function cleanupStandaloneDir() {
		if (!standaloneStateDir) return;
		try {
			fs.rmSync(standaloneStateDir, { recursive: true, force: true });
		} catch {
			/* best-effort temp cleanup */
		}
		standaloneStateDir = undefined;
	}

	function resetForStandalone() {
		if (writeTimer) {
			clearTimeout(writeTimer);
			writeTimer = null;
		}
		for (const unsubscribe of subscriptions.splice(0)) {
			try {
				unsubscribe();
			} catch {
				/* */
			}
		}
		goal = initialGoal();
		state = null;
		statePath = "";
		lastWriteAt = 0;
		dirty = false;
		isMain = false;
		armed = false;
		fatalReason = null;
		fatalNotified = false;
		trustedLaunch = undefined;
		finalizeScope = undefined;
		finalizeRevision++;
		launchDir = "";
		multiCtx = null;
		writer = undefined;
		relay = undefined;
		disposeRelay = undefined;
		worker = undefined;
		attached = undefined;
		capacity = undefined;
		finalNotice = undefined;
		judgeEnabled = true;
		swarmWorkerModel = null;
		workerModelFallbackWarned = false;
		notifyUi = null;
		notifyUser = null;
		armedMainSessionId = null;
		armedMainAgentId = undefined;
		baselineByDir.clear();
		pointIds.clear();
		keptPoints.clear();
		announced.clear();
		leadIsIdle = undefined;
		agentToNode.clear();
		childArtifacts.clear();
		reserved.clear();
		direct.clear();
		reservationsByWriter.clear();
		awaitingStops.clear();
		queuedCalls.clear();
		authorizedSpawns.clear();
		submission = undefined;
		imageStore.reset();
		mailbox = undefined;
		tree = createSpawnTree();
		integration = new Integration();
		standaloneMode = false;
	}

	async function directChildGitRepos(cwd: string) {
		const entries = await fs.promises.readdir(cwd, { withFileTypes: true }).catch(() => []);
		const repos: { name: string; dir: string; branch: string; head: string }[] = [];
		for (const entry of entries.sort((a, b) => a.name.localeCompare(b.name))) {
			if (entry.name.startsWith(".") || (!entry.isDirectory() && !entry.isSymbolicLink())) continue;
			const dir = realpathSafe(path.join(cwd, entry.name));
			try {
				if (!(await fs.promises.stat(dir)).isDirectory()) continue;
			} catch {
				continue;
			}
			const top = await snapshotGit(["rev-parse", "--show-toplevel"], dir);
			if (top.code !== 0 || realpathSafe(top.stdout.trim()) !== dir) continue;
			const [branchRes, headRes] = await Promise.all([
				snapshotGit(["symbolic-ref", "--quiet", "--short", "HEAD"], dir),
				snapshotGit(["rev-parse", "--verify", "HEAD^{commit}"], dir),
			]);
			repos.push({
				name: entry.name,
				dir,
				branch: branchRes.code === 0 ? branchRes.stdout.trim() : "",
				head: headRes.code === 0 ? headRes.stdout.trim() : "",
			});
		}
		return repos;
	}

	async function prepareTemporaryWorkspace(
		root: string,
		repos: readonly { name: string; dir: string; branch: string; head: string }[],
	): Promise<{ ok: true; repos: StandaloneWorkspaceRepo[] } | { ok: false; error: string }> {
		const cloneGit = defaultGitRunner(300_000);
		try {
			await fs.promises.mkdir(root, { recursive: true });
		} catch {
			return { ok: false, error: "Standalone Swarm could not create the temporary workspace." };
		}
		const init = await runGit(["init", "-q", "-b", "swarm-workspace", root], root);
		if (init.code !== 0) return { ok: false, error: "Standalone Swarm could not initialize the temporary workspace." };
		const initial = await runGit(
			["-c", "user.name=Swarm", "-c", "user.email=swarm@localhost", "commit", "--allow-empty", "-q", "-m", "Swarm temporary workspace"],
			root,
		);
		if (initial.code !== 0) return { ok: false, error: "Standalone Swarm could not initialize the temporary workspace." };

		const created: StandaloneWorkspaceRepo[] = [];
		for (const repo of repos) {
			const dest = path.join(root, repo.name);
			const clone = await cloneGit(["clone", "--quiet", "--no-hardlinks", repo.dir, dest], root);
			if (clone.code !== 0) {
				return { ok: false, error: `Standalone Swarm could not create a temporary checkout for ${repo.name}.` };
			}
			const checkout = repo.branch
				? await runGit(["checkout", "-q", repo.branch], dest)
				: repo.head
					? await runGit(["checkout", "-q", "--detach", repo.head], dest)
					: { code: 0 };
			if (checkout.code !== 0) {
				return { ok: false, error: `Standalone Swarm could not check out ${repo.name} in the temporary workspace.` };
			}
			const remote = await snapshotGit(["remote", "get-url", "origin"], repo.dir);
			if (remote.code === 0 && remote.stdout.trim()) {
				await runGit(["remote", "set-url", "origin", remote.stdout.trim()], dest);
			}
			const branchRes = await snapshotGit(["symbolic-ref", "--quiet", "--short", "HEAD"], dest);
			created.push({
				name: repo.name,
				path: dest,
				branch: branchRes.code === 0 ? branchRes.stdout.trim() : "",
			});
		}
		return { ok: true, repos: created };
	}

	async function armStandalone(
		ctx: ArmCtx,
		root: string,
		scope: FinalizeScope,
		dir: string,
	): Promise<boolean> {
		resetForStandalone();
		standaloneStateDir = dir;
		await armMain(ctx, { statePath: path.join(dir, "state.json"), root, scope });
		if (fatalReason || !armed) {
			const reason = fatalReason ?? "Swarm could not start in this session.";
			if (armed) closeLaunch();
			else cleanupStandaloneDir();
			resetForStandalone();
			notifyCommand(ctx, reason, "error");
			return false;
		}
		return true;
	}

	async function startTemporaryStandalone(ctx: ArmCtx, cwd: string): Promise<boolean> {
		const repos = await directChildGitRepos(cwd);
		if (!repos.length) {
			notifyCommand(ctx, "Standalone Swarm found no Git repository in this directory or its direct child directories.", "warning");
			return false;
		}
		const dir = fs.mkdtempSync(path.join(os.tmpdir(), "omp-swarm-"));
		standaloneStateDir = dir;
		const root = path.join(dir, "workspace");
		const prepared = await prepareTemporaryWorkspace(root, repos);
		if (!prepared.ok) {
			cleanupStandaloneDir();
			notifyCommand(ctx, prepared.error, "warning");
			return false;
		}
		const scopeRes = await makeStandaloneScope(root);
		if (!scopeRes.ok) {
			cleanupStandaloneDir();
			notifyCommand(ctx, scopeRes.error, "warning");
			return false;
		}
		const scope: FinalizeScope = { ...scopeRes.scope, workspace: { root, repos: prepared.repos } };
		return armStandalone(ctx, root, scope, dir);
	}
	async function makeStandaloneScope(root: string): Promise<{ ok: true; scope: FinalizeScope } | { ok: false; error: string }> {
		const [branchRes, headRes, checkout] = await Promise.all([
			snapshotGit(["symbolic-ref", "--quiet", "--short", "HEAD"], root),
			snapshotGit(["rev-parse", "--verify", "HEAD^{commit}"], root),
			checkoutIdentity(root),
		]);
		if (branchRes.code !== 0 || !branchRes.stdout.trim()) {
			return { ok: false, error: "Standalone Swarm needs a branch checked out (HEAD is detached)." };
		}
		const base = headRes.code === 0 ? headRes.stdout.trim() : "";
		if (!base) return { ok: false, error: "Standalone Swarm needs a commit checked out." };
		if (!checkout) return { ok: false, error: "Standalone Swarm could not verify this Git checkout." };
		const baseline = await recordBaseline(root);
		if (baseline === null) return { ok: false, error: "Standalone Swarm could not read the checkout status." };
		return {
			ok: true,
			scope: {
				standalone: true,
				spec: { mode: "single-issue", branch: branchRes.stdout.trim(), dir: root, base, baseline },
				checkouts: new Map([[root, checkout]]),
			},
		};
	}

	function notifyCommand(ctx: ArmCtx, message: string, type?: "info" | "warning" | "error") {
		try {
			ctx.ui?.notify?.(message, type);
		} catch {
			/* */
		}
	}

	async function startStandalone(ctx: ArmCtx): Promise<boolean> {
		if (armed) return false;
		const cwd = realpathSafe(ctx.cwd || process.cwd());
		const topRes = await snapshotGit(["rev-parse", "--show-toplevel"], cwd);
		const rootRaw = topRes.code === 0 ? topRes.stdout.trim() : "";
		if (!rootRaw) return startTemporaryStandalone(ctx, cwd);
		const root = realpathSafe(rootRaw);
		let isDirectory = false;
		try {
			isDirectory = fs.statSync(root).isDirectory();
		} catch {
			isDirectory = false;
		}
		if (!isDirectory) {
			notifyCommand(ctx, "Standalone Swarm needs a Git repository with a branch checked out.", "warning");
			return false;
		}
		const scopeRes = await makeStandaloneScope(root);
		if (!scopeRes.ok) {
			notifyCommand(ctx, scopeRes.error, "warning");
			return false;
		}
		const dir = fs.mkdtempSync(path.join(os.tmpdir(), "omp-swarm-"));
		return armStandalone(ctx, root, scopeRes.scope, dir);
	}

	async function sendSwarmPrompt(ctx: ArmCtx, text: string, images: readonly SwarmImageContent[]) {
		try {
			if (images.length) {
				const content: ({ type: "text"; text: string } | { type: "image"; data: string; mimeType: string })[] = [];
				if (text) content.push({ type: "text", text });
				content.push(...images);
				await api.sendUserMessage(content);
			} else if (text) {
				await api.sendUserMessage(text);
			}
		} catch (err) {
			notifyCommand(ctx, `Swarm could not send the prompt: ${err instanceof Error ? err.message : String(err)}`, "error");
		}
	}

	async function handleSwarmCommand(args: string, ctx: ArmCtx): Promise<void> {
		if (ctx.agent?.kind !== "main") {
			notifyCommand(ctx, "Swarm mode runs only in the main session.", "warning");
			return;
		}
		const text = args.trim();
		const pendingImages = submission && submission.session === ctx.sessionManager?.getSessionId?.()
			&& submission.args === text ? submission.images : [];
		submission = undefined;
		if (armed) {
			if (!standaloneMode) {
				notifyCommand(ctx, "This Swarm was started from the GitLab panel; manage it there.", "warning");
				return;
			}
			if (text === "on") {
				notifyCommand(ctx, "Swarm mode is already on.", "info");
				return;
			}
			if ((text || pendingImages.length) && text !== "off") {
				imageStore.reset();
				await sendSwarmPrompt(ctx, text, pendingImages);
				return;
			}
			await deactivateSwarmTools();
			closeLaunch();
			resetForStandalone();
			try {
				ctx.ui?.setStatus?.("swarm", undefined);
			} catch {
				/* */
			}
			notifyCommand(ctx, "Swarm mode off.", "info");
			return;
		}
		if (text === "off") {
			notifyCommand(ctx, "Swarm mode is not on.", "info");
			return;
		}
		const modes = ctx.sessionModes?.getState();
		if (modes) {
			for (const name of ["plan", "vibe", "precise", "goal"] as const) {
				const state = modes[name];
				if (state && state.status !== "inactive") {
					notifyCommand(ctx, `Exit ${name} mode first.`, "warning");
					return;
				}
			}
		}
		const isOn = text === "on";
		const prompt = isOn ? "" : text;
		const images = isOn ? [] : pendingImages;
		if (!(await startStandalone(ctx))) return;
		notifyCommand(ctx, "Swarm mode on. Call swarm_plan before reading source code.", "info");
		const workspace = finalizeScope?.workspace;
		if (workspace) {
			notifyCommand(
				ctx,
				`Temporary checkouts (removed when Swarm turns off):\n${workspace.repos.map((repo) => `${repo.name}: ${repo.path}`).join("\n")}`,
				"info",
			);
		}
		if (prompt || images.length) await sendSwarmPrompt(ctx, prompt, images);
	}

	const reply = (text: string, details: Record<string, unknown>) => ({ content: [{ type: "text", text }], details });
	const refuse = (error: string) => reply(`swarm: ${error}`, { error });

	/** Branches others depend on merge first; otherwise plan order. */
	function mergeOrder<T extends { dir: string }>(branches: readonly T[], nodes: readonly RuntimeNode[]): T[] {
		const before = new Map<string, Set<string>>();
		for (const n of nodes) for (const need of n.needs) {
			const dir = dirForNodeId(n.id), first = dirForNodeId(need);
			if (dir && first && dir !== first) before.set(dir, (before.get(dir) ?? new Set()).add(first));
		}
		const rest = [...branches];
		const order: T[] = [];
		while (rest.length) {
			const i = Math.max(0, rest.findIndex(b => !rest.some(o => o !== b && before.get(b.dir)?.has(o.dir))));
			order.push(...rest.splice(i, 1));
		}
		return order;
	}

	type ReviewFacts = { unreadable: string[]; points: OpenPoint[]; targets: SnapshotTarget[]; merge?: MergeReport; order?: string[] };

	/** What the lead still has to look at, measured now. */
	async function reviewFacts(scope: FinalizeScope, nodes: readonly RuntimeNode[]): Promise<ReviewFacts> {
		const { spec } = scope;
		const { targets, reason } = await currentSnapshot(scope);
		const unreadable = targets.filter(t => t.status !== "ok" && t.reason !== "verify-worktree-dirty").map(t => `${t.branch}: ${checkoutProblem(t.reason)}`);
		if (!targets.length) unreadable.push(checkoutProblem(reason));
		if (unreadable.length) return { unreadable, points: [], targets };
		if (spec.mode === "mr") {
			const read = new Set<string>();
			for (const n of nodes) for (const p of n.examined ?? []) {
				const file = p.startsWith(`${launchDir}/`) ? p.slice(launchDir.length + 1) : p;
				read.add(file).add(file.replace(/^[ab]\//, ""));
			}
			return { unreadable, points: reviewPoints(targets[0]!.entries.map(e => e.path), read), targets };
		}
		const contents = new Map<string, Promise<string | undefined>>();
		const contentOf = (dir: string) => {
			let content = contents.get(dir);
			if (!content) contents.set(dir, content = integration.tree(dir));
			return content;
		};
		// A checkout is only compared with itself: did it change after its last check?
		const stale: StaleCheck[] = [];
		for (const n of nodes) {
			if (spec.mode === "multi" ? n.stage !== "verify" : nodes.some(o => o.needs.includes(n.id))) continue;
			const dir = dirForNodeId(n.id) ?? launchDir;
			const now = await contentOf(dir);
			if (!n.tree || !now || n.tree === now) continue;
			stale.push({ id: n.id, branch: n.branch ?? "The branch", tree: now, paths: await integration.changed(dir, n.tree, now) ?? [] });
		}
		let merge: MergeReport | undefined;
		let order: string[] | undefined;
		if (spec.mode === "multi") {
			const branches = mergeOrder(spec.branches.filter(b => !b.readOnly), nodes);
			const trees = (await Promise.all(branches.map(async b => ({ branch: b.branch, tree: await contentOf(b.dir) }))))
				.filter((b): b is { branch: string; tree: string } => !!b.tree);
			if (trees.length > 1) {
				merge = await integration.merge(branches[0]!.dir, branches[0]!.base, trees);
				order = trees.map(b => b.branch);
			}
		}
		const followUps = nodes.flatMap(n => Array.from(n.followUps ?? [], ([id, done]) => done ? [] : [{ stage: n.id, id }]).flat());
		return { unreadable, points: branchPoints({ merge, stale, followUps }), targets, merge, order };
	}

	function pointId(key: string): string {
		let id = pointIds.get(key);
		if (!id) pointIds.set(key, id = `P${pointIds.size + 1}`);
		return id;
	}

	function finalizeReply(result: FinalizeResult, facts?: ReviewFacts) {
		const open = result.open.map(p => ({ point: pointId(p.key), text: p.text }));
		const stages = result.state === "ready" ? (state?.nodes ?? []).flatMap(n => n.keptReason ? [{ text: n.id, reason: n.keptReason }] : []) : [];
		const kept = [...stages, ...result.kept];
		let budget = 16_384;
		const changes = facts?.targets.map(({ branch, entries }) => {
			const files: string[] = [];
			for (const e of entries.slice(0, 200)) {
				const line = `${e.change} ${e.path}${e.preexisting ? " (already changed before this Swarm)" : ""}`;
				if ((budget -= Buffer.byteLength(line)) < 0) break;
				files.push(line);
			}
			return { branch, files, ...(files.length < entries.length && { omitted: entries.length - files.length }) };
		});
		const { merge, order } = facts ?? {};
		return reply([
			`swarm_finalize: ${result.state}${result.label ? ` — ${result.label}` : ""}`,
			...result.reasons.map(r => `- ${r}`),
			...(open.length ? [
				"Open points. Resolve or delegate each one and call again, or keep it with keep:[{point, reason}]; kept points go into the final report:",
				...open.map(p => `${p.point}: ${p.text}`),
			] : []),
			...(merge && order && merge.kind !== "unavailable" ? [
				`Trial merge ${order.join(" → ")}: ${merge.kind === "clean" ? "no conflicts" : "conflicts listed above"}.`
				+ (merge.shared.length ? ` Changed on more than one branch: ${merge.shared.slice(0, 40).map(p => JSON.stringify(p)).join(", ")}.` : ""),
			] : []),
			...(kept.length ? ["Kept by you; state each one in the final report:", ...kept.map(k => `- ${k.text}: ${k.reason}`)] : []),
			...(result.state === "ready" ? [result.label === "Revisão concluída"
				? "The review is complete. That does not approve the merge request: report the findings by severity and your verdict."
				: "Write the final report now. This tool did not commit, push, open or merge anything."] : []),
			...(changes?.length ? [`Changed files (data): ${JSON.stringify(changes)}`] : []),
		].join("\n"), {
			state: result.state, label: result.label, rejected: result.rejected, reasons: result.reasons, open, kept,
			...(merge && { merge: { ...merge, order } }), ...(changes && { changes }),
		});
	}

	api.registerTool({
		name: "swarm_finalize",
		loadMode: "essential",
		...(manageTools && { defaultInactive: true }),
		label: "Swarm Finalize",
		approval: "read",
		description:
			"Lead only. Final review of the whole Swarm once every stage is accepted. Returns ready, or pending with what is missing. " +
			"For issue work it checks that no branch changed after its verification and runs a trial merge of all branches; for a merge request review it lists changed files nobody read. " +
			"Open points have short ids (P1, P2). Resolve or delegate each one and call again, or pass keep with your reason to state it in the final report. " +
			"It never commits, pushes, opens or merges anything.",
		parameters: z.object({
			keep: z.array(z.object({
				point: z.string().describe("Id of an open point, such as P1"),
				reason: z.string().describe("Why it can stay as it is; goes into the final report"),
			})).optional(),
		}),
		async execute(
			_id: string,
			params: FinalizeParams,
			signal: AbortSignal | undefined,
			_onUpdate: unknown,
			ctx: SessionIdentity,
		) {
			const authorized = () => isMain && ctx.agent?.kind === "main" && !!armedMainSessionId
				&& ctx.sessionManager?.getSessionId?.() === armedMainSessionId;
			const blocked = (reason: string, rejected = false) =>
				finalizeReply({ state: "blocked", reasons: [reason], open: [], kept: [], rejected });
			if (!authorized()) return blocked("only the lead can finalize", true);
			return runPlanExclusive(async () => {
				if (fatalReason || goal.phase !== "running" || !armed || !state || state.ended) return blocked(fatalReason ?? `this Swarm is ${goal.phase}`);
				for (const row of params?.keep ?? []) {
					const wanted = String(row?.point ?? "").trim().toUpperCase();
					const key = [...pointIds].find(([, id]) => id === wanted)?.[0];
					const reason = sanitizeText(row?.reason, 300);
					if (key && reason) keptPoints.set(key, reason);
				}
				const { nodes } = state;
				const stages = nodes.map(n => ({ id: n.id, status: goal.operations.get(n.id)!.status }));
				const mode = finalizeScope?.spec.mode ?? (multiActive() ? "multi" : trustedLaunch?.binding?.mode ?? "single-issue");
				const revision = finalizeRevision;
				const facts = finalizeScope && stages.length && stages.every(s => s.status === "accepted")
					? await reviewFacts(finalizeScope, nodes) : undefined;
				if (revision !== finalizeRevision || goal.phase !== "running" || signal?.aborted || !authorized() || !state || state.ended) {
					return finalizeReply({ state: "pending", reasons: ["Something changed during the review; call swarm_finalize again"], open: [], kept: [], rejected: false });
				}
				const result = finalizeSwarm({ mode, stages, unreadable: facts?.unreadable ?? [], points: facts?.points ?? [], kept: keptPoints });
				state.finalize = result.state;
				finalNotice = result.open.length ? { reason: "open-points", next: "settle" } : undefined;
				markDirty();
				return finalizeReply(result, facts);
			});
		},
	});

	api.registerTool({
		name: "swarm_decide",
		loadMode: "essential",
		...(manageTools && { defaultInactive: true }),
		label: "Swarm Decide",
		approval: "read",
		description:
			"Lead only. Settle a result that waits for you because the judge did not approve it or the worker reported a problem, or reopen an accepted stage. " +
			"redo: opens the stage again, together with the stages built on it. Then dispatch task name=<id> and write in the task what must change; the worker is not told the judge's opinion. " +
			"accept: keeps the result as it is. The judge only advises, so you may disagree with it; reason is required and goes into the final report.",
		parameters: z.object({
			id: z.string().describe("Stage id"),
			decision: z.enum(["redo", "accept"]),
			reason: z.string().optional().describe("Why; required to accept"),
		}),
		async execute(_id: string, params: DecideInput, _signal: unknown, _onUpdate: unknown, ctx: SessionIdentity) {
			if (ctx.agent?.kind !== "main") return refuse("only the lead can decide");
			return runPlanExclusive(async () => {
				const stopped = dispatchBlock(ctx);
				if (stopped) return refuse(stopped);
				const wanted = String(params?.id ?? "").trim();
				const id = nodeById(wanted) ? wanted : resolveNodeId(wanted);
				const before = id ? goal.operations.get(id) : undefined;
				if (!id || !before) return refuse(`there is no stage "${sanitizeText(wanted, 40)}". Stages: ${[...goal.operations.keys()].join(", ") || "none"}`);
				const reason = sanitizeText(params.reason, 300);
				const nothing = () => reply(`Nothing to decide: ${id} is ${goal.operations.get(id)!.status}. ${dispatchInstruction(readyTasks())}`, { id, status: goal.operations.get(id)!.status });
				if (params.decision === "accept") {
					if (before.status !== "deciding") return nothing();
					if (!reason) return refuse(`say why ${id} is good enough; the reason goes into the final report`);
					// The lead answers for the checkout as it is now, own corrections included.
					const content = nodeById(id)!.covers ? undefined : await integration.tree(dirForNodeId(id) ?? launchDir);
					if (!applyGoal({ kind: "decide", id, decision: "accept" })) return nothing();
					Object.assign(nodeById(id)!, { state: "done", note: "kept by the lead", keptReason: reason, tree: content });
					markDirty();
					return reply(`${id} accepted on your decision. ${dispatchInstruction(readyTasks())}`, { id, status: "accepted", ready: readyTasks() });
				}
				if (params.decision !== "redo") return refuse('decision must be "redo" or "accept"');
				if (before.round >= MAX_ROUNDS) return refuse(`${id} already had ${MAX_ROUNDS} rounds. Finish what is missing yourself, then accept it and say what stays open`);
				const waiting = goal.questions;
				const reset = applyGoal({ kind: "decide", id, decision: "redo" });
				if (!reset) return nothing();
				// A later stage may be what sent this one back, such as a failed verification.
				if (before.status === "accepted") rememberReopened(tree, before, waiting.find(q => reset.includes(q.id))?.id);
				const others = reset.filter(other => other !== id);
				return reply(
					`${id} is open again (round ${before.round + 1} of ${MAX_ROUNDS}). Dispatch it with task name=${id} and write what must change and why, in your own words; the worker does not know the judge's opinion.`
					+ (others.length ? ` Also reopened, because they were built on it: ${others.join(", ")}.` : ""),
					{ id, status: "pending", round: before.round + 1, reopened: reset, ready: readyTasks() },
				);
			});
		},
	});

	api.registerTool({
		name: "swarm_plan",
		loadMode: "essential",
		...(manageTools && { defaultInactive: true }),
		label: "Swarm Plan",
		description:
			"Lead only. Declare the stages of this Swarm before investigating code, then dispatch the returned ready ids with task name=<id>. The plan itself starts no worker. " +
			"Send it again to change it: that replaces the stages that have not started, and started stages stay as they are, repeated or not. " +
			"Issue work: each node has id (CamelCase), title (its objective), needs, accept (1–10 yes/no criteria that define done), stage (investigate | implement | verify) and, when one applies, standard (the project rule to follow). " +
			"With several issues also branch and issues: each branch goes investigate → implement → verify with a different agent per stage, and only verify may need another branch's verify, to set the order; a branch whose issues are already solved may have only verify. " +
			"Merge request review: each node has id, title, covers (the areas this reviewer analyses) and needs; together the nodes must cover every area. Reviewers read, they never run or fix the code. " +
			"Do not plan proofs, hashes or file checks: the program checks the checkouts, the judge reads each result and advises only you, and what it does not approve waits for swarm_decide. " +
			"No secrets, code or GitLab quotes in title, accept and standard. action:'status' shows what waits for you. Do not use eval agent()/workpool.",
		parameters: z.object({
			action: z.enum(["status"]).optional(),
			nodes: z
				.array(
					z.object({
						id: z.string().describe("CamelCase id = task name"),
						title: z.string().describe("Concrete objective of the stage, up to 80 characters"),
						needs: z.array(z.string()).optional().describe("Ids this stage waits for"),
						covers: z.array(z.enum([...reviewAreas])).optional().describe("Merge request review only: areas this reviewer analyses"),
						accept: z.array(z.string()).optional().describe("Issue work only: 1–10 yes/no criteria that define done"),
						stage: z.enum(["investigate", "implement", "verify"]).optional().describe("Issue work only. Investigate and verify are read-only"),
						standard: z.string().optional().describe("Project rule or existing pattern that applies, in your own words"),
						front: z.string().optional().describe("Short name of this front for the panel, one or two words such as API or Login; the same on every stage of a branch"),
						branch: z.string().optional().describe("Several issues: branch name"),
						issues: z.array(z.number()).optional().describe("Several issues: issue numbers of this node (empty = checks only)"),
					}),
				)
				.optional().describe("Stages to add or change; omit only for status"),
		}),
		async execute(
			_id: string,
			params: PlanInput,
			signal: unknown,
			_onUpdate: unknown,
			ctx: SessionIdentity & { ui?: { setStatus?: (k: string, v: string) => void } },
		) {
			if (ctx.agent?.kind !== "main") return refuse("only the lead can plan");
			return runPlanExclusive(() => executeSwarmPlanBody(params, signal, ctx));
		},
	});

	async function executeSwarmPlanBody(
		input: PlanInput,
		signal: unknown,
		ctx: SessionIdentity & { ui?: { setStatus?: (k: string, v: string) => void } },
	) {
			const rejected = (error: string) => reply(`swarm_plan rejected: ${error.replace(/\.$/, "")}. Fix it and call swarm_plan again.`, { state: "pending", error });
			if (input.action === "status") {
				if (!isMain || !armed || ctx.sessionManager?.getSessionId?.() !== armedMainSessionId) return rejected("wrong main session");
				for (const q of goal.questions) announced.add(q.attemptId);
				const status = {
					phase: goal.phase, decisions: pendingDecisions(), ready: readyTasks(),
					stages: Array.from(goal.operations.values(), ({ id, status, round }) => ({ id, status, round })),
				};
				return reply(`Swarm status (data): ${JSON.stringify(status)}`, status);
			}
			if (fatalReason) return refuseFatal();
			const blocked = dispatchBlock(ctx);
			if (blocked) return refuse(blocked);
			if (!Array.isArray(input.nodes)) return rejected("provide nodes");
			const multi = multiCtx;
			if (multi && trustedLaunch?.supplied) return rejected("a single-issue or MR launch binding cannot be used for a multi-issue plan");

			const s = ensureState();
			let proposal: readonly MultiPlanNodeIn[] = input.nodes;
			if (multi) {
				const translated = translatePlannedBranches(input.nodes, multi.mappings);
				if (!translated.ok) return rejected(translated.error);
				proposal = translated.nodes;
			}
			// Started stages can move on while worktrees are prepared, so the same
			// merge runs again on the live plan before anything is committed.
			const merge = (): { ok: true; nodes: RuntimeNode[] } | { ok: false; error: string } => {
				if (multi) return applyMultiSwarmPlan(s.nodes, proposal, multi.admitted, { triaged: multi.triaged, verifyOnlyIids: multi.verifyOnlyIids });
				const planned = validatePlan(keepStarted(s.nodes, proposal), { mode: trustedLaunch?.binding?.mode });
				return planned.ok ? { ok: true, nodes: mergePlan(s.nodes, planned.nodes) } : planned;
			};
			const planned = merge();
			if (!planned.ok) return rejected(planned.error);
			let merged = planned.nodes;

			let wtNotes: string[] = [];
			let nextMappings: { mappings: WorktreeMapping[]; nodeWorktrees: Map<string, WorktreeMapping>; planDevSha: string } | undefined;
			let nextScope = finalizeScope;
			if (multi) {
				const abort =
					signal && typeof signal === "object" && "aborted" in (signal as object)
						? (signal as AbortSignal)
						: undefined;
				const verifyOnlySet = new Set(multi.verifyOnlyIids ?? []);
				const devRef = devTrackingRef(multi.baseBranch);
				const devTip = multi.planDevSha ?? (devRef && await remoteDevTip(multi.mainRepo, devRef));
				if (!devTip) {
					return rejected(devRef
						? `cannot verify project remote DEV at ${devRef}`
						: "--swarm-base must name the project's remote DEV branch (<remote>/dev)");
				}
				const freshDev = verifyOnlySet.size ? multi.planDevSha ?? await multi.fetchedDev : undefined;
				if (verifyOnlySet.size && freshDev !== devTip) return rejected("verify-only needs a fresh fetch of the project's remote dev");
				const worktreeNodes = merged.flatMap((n) => n.branch ? [{
					id: n.id,
					branch: n.branch,
					issues: n.issues ?? [],
					verifyOnly: n.stage === "verify" && !!n.issues?.length && n.issues.every((iid) => verifyOnlySet.has(iid)),
				}] : []);
				const leadVerify = multi.verifyLeadIid
					? worktreeNodes.find((n) => n.verifyOnly && n.issues.includes(multi.verifyLeadIid!))
					: undefined;
				const existing = leadVerify
					? multi.mappings.filter((m) => m.dir !== multi.leadDir || !m.verifyOnly)
					: multi.mappings;
				if (leadVerify) {
					existing.push({
						branch: leadVerify.branch, plannedBranch: leadVerify.branch, realBranch: "",
						dir: multi.leadDir, issues: leadVerify.issues, detached: true, verifyOnly: true,
					});
				}
				const created = await createWorktrees({
					mainRepo: multi.mainRepo,
					swarmDevSha: devTip,
					swarmDefault: multi.protectedDefault,
					verifyLaunchId: multi.launchId,
					nodes: worktreeNodes,
					existing,
					expectedCheckouts: finalizeScope?.checkouts,
					leadBranchRename: !!multi.leadBranchFlag,
					leadBranch: multi.leadBranchFlag || undefined,
					leadDir: multi.leadDir,
					signal: abort,
				});
				if (!created.ok) return rejected(created.error);
				if (leadVerify) {
					created.notes.push(`verify-only detached worktree for ${leadVerify.branch} at ${multi.leadDir}`);
				}
				const byAlias = new Map<string, WorktreeMapping>();
				for (const m of created.mappings) {
					byAlias.set(m.plannedBranch, m);
					if (m.realBranch) byAlias.set(m.realBranch, m);
				}
				const nodeWorktrees = new Map<string, WorktreeMapping>();
				const used = new Set<WorktreeMapping>();
				for (const n of worktreeNodes) {
					const m = byAlias.get(n.branch);
					if (m && n.verifyOnly === (m.verifyOnly === true)) {
						nodeWorktrees.set(n.id, m);
						used.add(m);
					}
				}
				const branches = created.mappings
					.filter((m) => used.has(m))
					.map((m) => ({
						branch: m.verifyOnly ? m.plannedBranch : m.realBranch,
						dir: m.dir,
						base: devTip,
						readOnly: m.verifyOnly,
					}));
				if (freshDev) {
					const checked = await collectDiffSnapshot({ mode: "multi", branches: branches.filter((b) => b.readOnly) }, snapshotGit);
					if (checked.status !== "ok" || checked.targets.some((t) => t.baseSha !== devTip)) {
						return rejected("verify-only worktrees must be clean and detached at fetched dev");
					}
				}
				const baseline: Record<string, string[]> = {};
				for (const b of branches) baseline[b.dir] = b.readOnly ? [] : await recordBaseline(b.dir) ?? [];
				nextScope = { spec: { mode: "multi", branches, baseline }, checkouts: created.checkouts };
				if (state !== s || !armed) return rejected("the Swarm session changed during planning");
				const live = merge();
				if (!live.ok) return rejected(live.error);
				for (const node of live.nodes) {
					const mapping = nodeWorktrees.get(node.id);
					if (node.state === "pending" && !node.tries) {
						if (mapping && !mapping.verifyOnly) node.branch = mapping.realBranch;
						continue;
					}
					const current = multi.nodeWorktrees.get(node.id);
					if (!mapping || !current || mapping.dir !== current.dir || mapping.realBranch !== current.realBranch
						|| !!mapping.verifyOnly !== !!current.verifyOnly || !!mapping.detached !== !!current.detached) {
						return rejected(`cannot replace the worktree of started "${node.id}"`);
					}
				}

				nextMappings = { mappings: created.mappings, nodeWorktrees, planDevSha: devTip };
				wtNotes = created.notes;
				merged = live.nodes;
			} else if (!nextScope) {
				nextScope = await singleOrMrScope(trustedLaunch?.binding);
				if (!nextScope) {
					return rejected("the launch's issue checkout or merge request commits are not available here. Fetch or restore them, or relaunch from the panel");
				}
			}

			if (state !== s || !armed) return rejected("the Swarm session changed during planning");
			if (dispatchBlock(ctx) || (signal as AbortSignal | undefined)?.aborted) return rejected("the session changed during planning");
			const review = nextScope!.spec.mode === "mr";
			const admission = advanceGoal(goal, { kind: "plan", nodes: merged.map(n => ({
				// Reviewers are independent of each other; stages share the checkout of their branch.
				id: n.id, front: review ? `review:${n.id}` : nextMappings?.nodeWorktrees.get(n.id)?.dir ?? launchDir,
				needs: n.needs, stage: n.stage, criteria: n.covers?.length ?? n.accept.length,
			})) });
			if (admission.state === goal) return rejected("a started stage cannot change its place in the plan");
			if (multi && nextMappings) {
				multi.planDevSha ??= nextMappings.planDevSha;
				multi.mappings = nextMappings.mappings;
				multi.nodeWorktrees = nextMappings.nodeWorktrees;
			}
			finalizeScope = nextScope;
			goal = admission.state;
			rememberPlan(tree, goal);
			// Retargeted/removed work needs a fresh spawn gate decision, even
			// if a subsequent replan restores a previously reserved node id.
			for (const [id, reservation] of reserved) {
				if (!reservationCurrent(reservation, merged.find((n) => n.id === id))) clearReserve(id);
			}
			s.nodes = merged;
			invalidateFinalize();
			markDirty();
			try {
				ctx.ui?.setStatus?.("swarm", `swarm: ${s.nodes.length} stages → ${statePath}`);
			} catch {
				/* */
			}
			const summary = s.nodes.map((n) => {
				const place = multi && n.branch ? ` branch=${n.branch} issues=[${(n.issues || []).join(",")}]` : "";
				const work = n.covers ? ` covers=[${n.covers.join(",")}]` : `${n.stage ? ` stage=${n.stage}` : ""} accept=${n.accept.length}`;
				return `${n.id}[${goal.operations.get(n.id)!.status}] needs=[${n.needs.join(",")}]${place}${work} — ${n.title}`;
			}).join("\n");
			const ready = readyTasks();
			return reply(
				`swarm_plan accepted (${s.nodes.length} stages). ${dispatchInstruction(ready)}\n`
				+ (wtNotes.length ? `Worktrees:\n${wtNotes.join("\n")}\n` : "") + summary,
				{
					path: statePath, ready,
					nodes: s.nodes.map((n) => ({ id: n.id, state: n.state })),
					...(multi && { worktrees: multiCtx?.mappings }),
				},
			);
	}

	api.on(
		"before_subagent_spawn",
		((
			event: {
				invocationKind?: string;
				spawnKey?: string;
				parentToolCallId?: string;
				itemIndex?: number;
				name?: string;
				agent?: string;
			},
			ctx: SessionIdentity,
		) => {
			if (ctx.agent?.kind !== "main") {
				if (!isMain && (!worker || worker.isInert())) return;
				if (event.invocationKind !== "task") return { block: true, reason: "swarm gate: workers can delegate only via task." };
				const route = (guard?: WorkerPolicy) => {
					if (guard?.place.kind !== "worker") return { block: true, reason: "swarm gate: no confirmed running parent attempt." };
					if (guard.model) return { model: guard.model, note: `swarm: worker model ${guard.model}` };
				};
				if (isMain) return route(inlineWorker(ctx));
				return worker ? worker.guard(ctx, event).then(route) : route();
			}
			if (!isMain) return;
			const blocked = dispatchBlock(ctx);
			if (blocked) return { block: true, reason: blocked };

			const kind = String(event?.invocationKind ?? "");
			if (kind === "eval" || kind === "workpool" || kind === "agent") {
				return {
					block: true,
					reason: `swarm gate: refused ${kind} spawn. Use task with name=<node id> after swarm_plan.`,
				};
			}

			const sk = typeof event?.spawnKey === "string" ? event.spawnKey : "";
			const keyedNodeId = resolveNodeId(sk);
			const nodeId =
				keyedNodeId ||
				(event?.name ? resolveNodeId(String(event.name)) : undefined) ||
				sk ||
				"?";

			const ready = readiness(nodeId);
			if (!ready.ok) return { block: true, reason: ready.reason };
			const wtReady = multiWorktreeReady(nodeId);
			if (!wtReady.ok) return { block: true, reason: wtReady.reason };

			// Async items carry an allocated id; all-sync items can still carry a
			// label. The immutable authorization is for this session/call/item.
			const { parentToolCallId, itemIndex } = event;
			const identity = kind === "task" && keyedNodeId === nodeId
				&& typeof parentToolCallId === "string" && parentToolCallId.length > 0
				&& typeof itemIndex === "number" && Number.isSafeInteger(itemIndex) && itemIndex >= 0
				? { agentId: sk, parentToolCallId, itemIndex }
				: undefined;
			const node = nodeById(nodeId)!;
			if (!identity) return { block: true, reason: `swarm gate: "${nodeId}" needs an exact task spawn identity.` };
			const dispatchKey = JSON.stringify([identity.parentToolCallId, identity.itemIndex]);
			if (authorizedSpawns.has(dispatchKey)) return { block: true, reason: "swarm gate: this spawn identity was already authorized." };
			const queued = queuedCalls.get(identity.parentToolCallId);
			if (queued) {
				// The brief was written for the stage as it was when the lead called task.
				const expected = queued[identity.itemIndex]?.operation;
				const actual = goal.operations.get(nodeId)!;
				if (expected?.id !== nodeId || expected.round !== actual.round || expected.tries !== actual.tries
					|| expected.front !== actual.front || !sameList(expected.needs, actual.needs)) {
					return { block: true, reason: `swarm gate: ${nodeId} changed after this task call; dispatch it again.` };
				}
			}
			// An empty assignment is also pinned: a later turn must not add attachments to it.
			const attempt = newAttempt(node, queued ? queued[identity.itemIndex]?.images ?? [] : undefined);
			if (!attempt) return { block: true, reason: `swarm gate: ${nodeId} has no checkout yet; call swarm_plan again.` };
			const { target, writing } = attempt;
			if (reservationsByWriter.has(target)) {
				return { block: true, reason: "swarm gate: another agent is still writing in this worktree. Dispatch again when it finishes." };
			}
			reserve(node, identity);
			markDirty();
			const model = swarmWorkerModel
				? { model: swarmWorkerModel, note: `swarm: worker model ${swarmWorkerModel}` }
				: undefined;
			const reservation = reserved.get(nodeId)!;
			// One writer per checkout, claimed before anything is awaited.
			if (writing) reservationsByWriter.set(target, reservation);
			const deny = (reason: string) => {
				if (reserved.get(nodeId) === reservation) clearReserve(nodeId, true);
				if (reservationsByWriter.get(target) === reservation) reservationsByWriter.delete(target);
				return { block: true, reason };
			};
			return (async () => {
				const problem = await checkoutIssue(attempt);
				if (problem) return deny(`swarm gate: ${nodeId} cannot start: ${problem}.`);
				const before = writing ? await integration.tree(target) : undefined;
				const blocked = dispatchBlock(ctx);
				if (blocked) return deny(blocked);
				if (reserved.get(nodeId) !== reservation || nowMs() >= reservation.expiresAt
					|| !reservationCurrent(reservation, nodeById(nodeId))) {
					return deny(`swarm gate: ${nodeId} changed while its checkout was being read; dispatch it again.`);
				}
				authorize(reservation, before ? { ...attempt, before } : attempt, dispatchKey);
				return model;
			})();
		}) as never,
	);

	function leadGuardPlace({ mappings, mainRepo, leadDir, verifyLeadIid }: MultiCtx, editMode: EditMode | undefined): GuardPlace {
		const allWts: string[] = [];
		let verifyOnlyWorktrees: string[] | undefined;
		let leadMapped = false;
		for (const mapping of mappings) {
			allWts.push(mapping.dir);
			if (mapping.dir === leadDir) leadMapped = true;
			if (mapping.verifyOnly) (verifyOnlyWorktrees ??= []).push(mapping.dir);
		}
		if (allWts.length === 0) allWts.push(leadDir);
		// The launch identifies a verify-only lead before the plan maps it.
		if (!leadMapped && verifyLeadIid !== undefined) (verifyOnlyWorktrees ??= []).push(leadDir);
		return {
			kind: "lead",
			mainRepo,
			allowWorktrees: allWts,
			dirLabel: allWts.join(", "),
			leadDir,
			editMode,
			verifyOnlyWorktrees,
		};
	}

	api.on(
		"tool_call",
		((
			event: {
				toolName?: string;
				toolCallId?: string;
				input?: Record<string, unknown>;
			},
			ctx: SessionIdentity & { cwd?: string; model?: unknown },
		) => {
			const toolName = String(event.toolName ?? "");
			const agentIsMain = ctx.agent?.kind === "main";
			if (agentIsMain && !isMain) return;
			if (!agentIsMain && !isMain && (!worker || worker.isInert())) return;
			if (toolName === "bash") {
				const reason = unsafeCleanupReason(event.input?.command);
				if (reason) return { block: true, reason };
			}
			if (agentIsMain && armed && (toolName === "bash" || isNativeWrite(toolName, event.input))) {
				invalidateFinalize();
				markDirty();
			}
			if (agentIsMain && toolName === "task") {
				const blocked = dispatchBlock(ctx);
				if (blocked) return { block: true, reason: blocked };
			}
			if (!agentIsMain || !isMain) {
				if (toolName === "wait" || toolName === "todo" || toolName === "yield") return;
				const guardCall = (policy?: WorkerPolicy) => {
					if (policy?.place.kind !== "worker") return { block: true, reason: "swarm gate: no confirmed running worker attempt." };
					if (toolName === "task") return { input: workerTaskInput(event.input ?? {}, policy) };
					if (toolName === "read") {
						const image = resolveImageRead(event.input?.path, policy.images);
						if (image.ok) return { input: { ...event.input, path: image.snapshot } };
						if (image.kind === "token") return { block: true, reason: image.reason };
					}
					if (toolName === "web_search" || (toolName === "read" && workerArtifact(event.input?.path, policy))) return;
					if (toolName === "bash") {
						const parsed = parseGlabCommand(event.input?.command);
						if (parsed.kind === "unsupported") return { block: true, reason: parsed.reason };
						if (parsed.kind === "glab") {
							const approval = worker
								? worker.glab(ctx, parsed.argv)
								: glabInvocationAllowed(parsed.argv);
							return Promise.resolve(approval).then(result => {
								if (!result?.allow) {
									return { block: true, reason: result?.reason ?? "swarm: the orchestrator did not approve this glab call." };
								}
								return { input: { ...event.input, command: brokeredGlabCommand(parsed.argv, policy.place.worktree, parsed.filter) } };
							});
						}
					}
					const mode = toolName === "edit" && !policy.readOnly ? sessionEditMode(ctx) : undefined;
					const edit = mode && ctx.cwd ? { mode, cwd: ctx.cwd } : undefined;
					const decision = guardWorkerTool(policy.place.worktree, policy.readOnly, toolName, event.input, edit);
					if (decision.action === "block") return { block: true, reason: decision.reason };
					if (decision.action === "input") return { input: decision.input };
				};
				if (isMain) return guardCall(inlineWorker(ctx));
				return worker ? worker.guard(ctx, undefined, toolName === "task" ? event.toolCallId : undefined).then(guardCall) : guardCall();
			}

			// Report actual worktree restrictions before orchestration advice.
			// A cwd/path rewrite by itself does not authorize a solo investigation.
			let rewritten: Record<string, unknown> | undefined;
			if (multiActive() && multiCtx) {
				const editMode = toolName === "edit" ? sessionEditMode(ctx) : undefined;
				if (toolName === "edit" && editMode === undefined) {
					api.logger?.error?.("swarm: refusing edit — could not resolve session edit mode");
					return {
						block: true,
						reason: `swarm: could not read the target of this edit. Name files under ${
							multiCtx.mappings.map((m) => m.dir).join(", ") || multiCtx.leadDir
						}.`,
					};
				}
				const place = leadGuardPlace(multiCtx, editMode);
				const raw =
					event.input && typeof event.input === "object" ? event.input : null;
				const g = guardToolCall(place, toolName, raw);
				if (g.action === "block") return { block: true, reason: g.reason };
				if (g.action === "input") rewritten = g.input;
			}
			if (toolName === "read" && standaloneMode && armed && !fatalReason && !state?.ended
				&& goal.phase === "running" && ctx.sessionManager?.getSessionId?.() === armedMainSessionId) {
				const image = resolveImageRead(event.input?.path, imageStore.activeImages());
				if (image.ok) return { input: { ...event.input, path: image.snapshot } };
				else if (image.kind === "token") return { block: true, reason: image.reason };
			}
			if (armed && !fatalReason && !state?.ended && goal.phase === "running") {
				const reason = firstWaveBlock(toolName, event.input);
				if (reason) return { block: true, reason };
			}
			if (rewritten) return { input: rewritten };
			if (event.toolName !== "task") return;

			const input =
				event.input && typeof event.input === "object" ? { ...event.input } : null;
			if (!input) return;

			const refused: string[] = [];
			const strippedIsolated: string[] = [];
			const assignments: QueuedTask[] = [];

			const prep = (item: Record<string, unknown>) => {
				const name = String(item?.name ?? "");
				const ready = readiness(name);
				if (!ready.ok) {
					refused.push(`${name || "(unnamed)"}: ${ready.reason}`);
					return null;
				}
				const wtReady = multiWorktreeReady(name);
				if (!wtReady.ok) {
					refused.push(`${name || "(unnamed)"}: ${wtReady.reason}`);
					return null;
				}
				const node = nodeById(name)!;
				const images = taskImageAssignment(item);
				assignments.push({ operation: goal.operations.get(name)!, images });
				// Duplicate id in one call: keep first, refuse rest (see dedupeTaskItemsByNodeId).
				const next = injectTaskItem(item, node, images);
				if (next._swarmStrippedIsolated) {
					delete next._swarmStrippedIsolated;
					strippedIsolated.push(name);
				}
				stripTaskWorkerModelOverrides(next, swarmWorkerModel);
				return next;
			};

			if (Array.isArray(input.tasks)) {
				stripTaskWorkerModelOverrides(input, swarmWorkerModel);
				if (finalizeScope && input.isolated === true) {
					delete input.isolated;
					strippedIsolated.push("task defaults");
				}
				const rawTasks = input.tasks as Record<string, unknown>[];
				const named = rawTasks.map((item, index) => ({
					nodeId: String(item?.name ?? "") || null,
					index,
				}));
				const deduped = dedupeTaskItemsByNodeId(named);
				for (const d of deduped.refused) {
					refused.push(
						`${d.nodeId}: duplicate id in same task call — keeping the first item only`,
					);
				}
				const kept: Record<string, unknown>[] = [];
				for (const idx of deduped.keep) {
					const item = rawTasks[idx]!;
					const next = prep(item);
					if (next) kept.push(next);
				}
				if (refused.length && kept.length === 0) {
					return {
						block: true,
						reason: `swarm gate: all task items refused.\n${refused.join("\n")}`,
					};
				}
				if (refused.length || kept.length) {
					if (event.toolCallId) queuedCalls.set(event.toolCallId, assignments);
					const out: Record<string, unknown> = {
						input: { ...input, tasks: kept },
					};
					const bits: string[] = [];
					if (refused.length) {
						bits.push(
							`swarm gate removed ${refused.length} item(s):\n` +
								refused.join("\n") +
								`\nThe other ${kept.length} item(s) received their assignment, earlier results and result format.`,
						);
					} else {
						bits.push(
							"swarm: every task item received its assignment, earlier results and result format.",
						);
					}
					if (strippedIsolated.length) {
						bits.push(
							`swarm: removed isolated:true on ${strippedIsolated.join(", ")} to keep workers on the bound launch targets.`,
						);
					}
					out.additionalContext = bits.join("\n");
					return out;
				}
				return;
			}

			const name = String(input.name ?? "");
			if (name) {
				const ready = readiness(name);
				if (!ready.ok) return { block: true, reason: ready.reason };
				const wtReady = multiWorktreeReady(name);
				if (!wtReady.ok) return { block: true, reason: wtReady.reason };
				const node = nodeById(name)!;
				const images = taskImageAssignment(input);
				if (event.toolCallId) queuedCalls.set(event.toolCallId, [{ operation: goal.operations.get(name)!, images }]);
				const next = injectTaskItem(input, node, images);
				let additionalContext =
					"swarm: the task received its assignment, earlier results and result format.";
				if (next._swarmStrippedIsolated) {
					delete next._swarmStrippedIsolated;
					additionalContext +=
						" Removed isolated:true to keep the worker on the bound launch target.";
				}
				if (stripTaskWorkerModelOverrides(next, swarmWorkerModel)) {
					additionalContext +=
						" Removed conflicting task options so --swarm-worker-model applies.";
				}
				return {
					input: next,
					additionalContext,
				};
			}
			if (!state || state.nodes.length === 0) {
				return {
					block: true,
					reason: "swarm gate: no plan yet. Call swarm_plan before task.",
				};
			}
			return;
		}) as never,
	);

	if (typeof api.registerCommand === "function") {
		api.registerCommand("swarm", {
			description: "Toggle standalone Swarm mode for this chat (optional prompt, or on / off)",
			handler: handleSwarmCommand,
		});
	}
}
