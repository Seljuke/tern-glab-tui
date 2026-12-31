/** Canonical draw-only swarm state + shared caps (Tasks 1–6). */
export const MAX_NODES = 24;
/** Multi-issue only (--swarm-issues): 24 issues × 3 stages. */
export const MAX_NODES_MULTI = 72;
export const MAX_TRIES = 3;
/** Fits 72 multi nodes at field caps (was 64 KiB / 24 nodes). */
export const STATE_MAX_BYTES = 196608;
export const MIN_WRITE_GAP_MS = 100;
export const TITLE_CAP = 80;
export const NOTE_CAP = 160;
export const ERROR_CAP = 200;
export const TOOL_CAP = 40;
export const AGENT_ID_CAP = 48;
export const ID_CAP = 32;
export const CHECK_CAP = 200;
export const EVIDENCE_CAP = 500;
export const SUMMARY_CAP = 500;
export const HANDOFF_CAP = 1200;
export const STANDARD_CAP = 320;
export const FRONT_CAP = 24;
export const MAX_ACCEPT = 10;
export const MIN_ACCEPT = 1;
export const MAX_NEEDS = 23;

/** CamelCase id: starts with A-Z, alphanumeric, ≤32. */
export const ID_RE = /^[A-Z][A-Za-z0-9]{0,31}$/;

export type SwarmNodeState =
	| "pending"
	| "running"
	| "checking"
	| "done"
	| "failed"
	| "aborted";

export type FileChange = "added" | "modified" | "deleted";

export type SwarmNodeDraw = {
	id: string;
	title: string;
	needs: string[];
	state: SwarmNodeState;
	startedAt?: number;
	endedAt?: number;
	tokens?: number;
	tool?: string;
	agentId?: string;
	tries: number;
	note?: string;
	checks?: { passed: number; total: number };
	/** Multi-issue only (--swarm-issues); omitted in single-issue draw. */
	branch?: string;
	/** Multi-issue only; empty = check-only node. */
	issues?: number[];
	/** Multi-issue workflow stage. */
	stage?: NodeStage;
};

export type SwarmStateFile = {
	v: 1;
	seq: number;
	startedAt: number;
	updatedAt: number;
	ended: boolean;
	error?: string;
	nodes: SwarmNodeDraw[];
};

export type NodeStage = "investigate" | "implement" | "verify";

/** What a merge request reviewer can be asked to analyse. The wording is the
 * whole assignment: the judge reads it instead of any free text from the plan. */
export const REVIEW_AREAS = {
	behavior: "what the change does compared with what it should do, including edge cases",
	callers: "code that calls, reads or depends on what changed, and what could break there",
	contracts: "compatibility of APIs, schemas, stored data, messages and configuration",
	errors: "failures, missing data, timeouts, fallbacks and recovery",
	security: "authentication, authorization, input handling and data exposure",
	concurrency: "shared state, ordering, races, retries and transactions",
	tests: "what the tests in the change would catch and which relevant failures they would miss, judged by reading them",
	conventions: "fit with the project's own rules and existing patterns",
} as const;
export type ReviewArea = keyof typeof REVIEW_AREAS;
export const reviewAreas = Object.keys(REVIEW_AREAS) as ReviewArea[];
export function isReviewArea(value: unknown): value is ReviewArea {
	return typeof value === "string" && Object.hasOwn(REVIEW_AREAS, value);
}

export const REVIEW_CONCLUSIONS = ["finding", "clean", "not-applicable", "not-examined"] as const;
export type ReviewRow = { area: ReviewArea; conclusion: typeof REVIEW_CONCLUSIONS[number]; reasoning: string };
export const REASONING_CAP = 900;

export type PlanNodeIn = {
	id?: unknown;
	title?: unknown;
	needs?: unknown;
	accept?: unknown;
	covers?: unknown;
	standard?: unknown;
	stage?: unknown;
	front?: unknown;
};

export type PlanNode = {
	id: string;
	title: string;
	needs: string[];
	/** Issue work: the definition of done. Empty for a merge request review. */
	accept: string[];
	/** Merge request review: the areas this reviewer must analyse. */
	covers?: ReviewArea[];
	/** Project rule that applies to the stage, in the lead's own words. */
	standard?: string;
	branch?: string;
	issues?: number[];
	/** Workflow step; required with several issues, optional with one. */
	stage?: NodeStage;
	/** Short name of the front, only for the panel. */
	front?: string;
};

export type SwarmCheckResult = {
	check: string;
	passed: boolean;
	evidence: string;
};

export type SwarmFileEntry = {
	path: string;
	change: FileChange;
};

export type StructuredResult = {
	outcome: "done" | "failed" | "blocked";
	summary: string;
	checks: SwarmCheckResult[];
	files: SwarmFileEntry[];
	handoff: string;
	/** Merge request review: one conclusion per assigned area. */
	analysis?: ReviewRow[];
	/** Merge request review: changed paths the reviewer actually read. */
	examined?: string[];
};

/** In-memory node (extension); result stays out of the draw file. */
export type SwarmNodeRuntime = SwarmNodeDraw & {
	accept?: string[];
	result?: StructuredResult;
	/** Agent ids that have started this node (lifecycle; not drawn). */
	seenAgentIds?: string[];
};
