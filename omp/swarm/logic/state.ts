import { isValidBranchName } from "./branch_name";
import { sanitizeText } from "./sanitize";
import {
	AGENT_ID_CAP,
	ERROR_CAP,
	NOTE_CAP,
	STATE_MAX_BYTES,
	TITLE_CAP,
	TOOL_CAP,
	type SwarmNodeDraw,
	type SwarmNodeRuntime,
	type SwarmNodeState,
	type SwarmStateFile,
} from "./types";

const DRAW_STATES: ReadonlySet<SwarmNodeState> = new Set([
	"pending",
	"running",
	"checking",
	"done",
	"failed",
	"aborted",
]);

function asEpochMs(v: unknown): number | undefined {
	if (typeof v === "number" && Number.isFinite(v) && v >= 0) return Math.floor(v);
	return undefined;
}

function drawNode(n: SwarmNodeRuntime): SwarmNodeDraw {
	const state: SwarmNodeState = DRAW_STATES.has(n.state) ? n.state : "pending";
	const tries =
		typeof n.tries === "number" && n.tries >= 0
			? Math.min(3, Math.floor(n.tries))
			: 0;
	const out: SwarmNodeDraw = {
		id: sanitizeText(n.id, 32),
		title: sanitizeText(n.title, TITLE_CAP),
		needs: Array.isArray(n.needs)
			? n.needs.map((d) => sanitizeText(d, 32)).filter(Boolean)
			: [],
		state,
		tries,
	};
	const startedAt = asEpochMs(n.startedAt);
	if (startedAt != null) out.startedAt = startedAt;
	const endedAt = asEpochMs(n.endedAt);
	if (endedAt != null) out.endedAt = endedAt;
	if (typeof n.tokens === "number" && n.tokens >= 0) out.tokens = Math.floor(n.tokens);
	const tool = sanitizeText(n.tool, TOOL_CAP);
	if (tool) out.tool = tool;
	const agentId = sanitizeText(n.agentId, AGENT_ID_CAP);
	if (agentId) out.agentId = agentId;
	const note = sanitizeText(n.note, NOTE_CAP);
	if (note) out.note = note;
	if (
		n.checks &&
		typeof n.checks.passed === "number" &&
		typeof n.checks.total === "number"
	) {
		out.checks = {
			passed: Math.max(0, Math.floor(n.checks.passed)),
			total: Math.max(0, Math.floor(n.checks.total)),
		};
	}
	if (typeof n.branch === "string" && isValidBranchName(n.branch)) {
		out.branch = n.branch;
		const rawIssues = Array.isArray(n.issues) ? n.issues : [];
		out.issues = [
			...new Set(
				rawIssues
					.filter((x) => typeof x === "number" && Number.isInteger(x) && x > 0)
					.map((x) => Math.floor(x as number)),
			),
		].sort((a, b) => a - b);
	}
	if (
		n.stage === "investigate" ||
		n.stage === "implement" ||
		n.stage === "verify"
	) {
		out.stage = n.stage;
	}
	// intentionally omit result / handoff / accept bodies
	return out;
}

export type ToDrawInput = {
	seq: number;
	startedAt: number;
	updatedAt: number;
	ended: boolean;
	error?: string;
	nodes: SwarmNodeRuntime[];
};

/** Project runtime nodes to draw-only SwarmStateFile (epoch ms, no result bodies). */
export function toDrawState(input: ToDrawInput): SwarmStateFile {
	const startedAt = asEpochMs(input.startedAt) ?? 0;
	const updatedAt = asEpochMs(input.updatedAt) ?? startedAt;
	const seq =
		typeof input.seq === "number" && input.seq >= 0 ? Math.floor(input.seq) : 0;
	const file: SwarmStateFile = {
		v: 1,
		seq,
		startedAt,
		updatedAt,
		ended: Boolean(input.ended),
		nodes: (input.nodes || []).map(drawNode),
	};
	const err = sanitizeText(input.error, ERROR_CAP);
	if (err) file.error = err;
	return file;
}

export type SerializeOk = { ok: true; json: string };
export type SerializeErr = { ok: false; error: string };

/**
 * Serialize draw state to JSON. Rejects if over STATE_MAX_BYTES after sanitize.
 * Never includes result bodies.
 */
export function serializeState(state: SwarmStateFile): SerializeOk | SerializeErr {
	const draw = toDrawState({
		seq: state.seq,
		startedAt: state.startedAt,
		updatedAt: state.updatedAt,
		ended: state.ended,
		error: state.error,
		nodes: state.nodes,
	});
	let json: string;
	try {
		json = JSON.stringify(draw);
	} catch {
		return { ok: false, error: "serializeState: JSON.stringify failed" };
	}
	if (json.length > STATE_MAX_BYTES) {
		return {
			ok: false,
			error: `serializeState: state exceeds ${STATE_MAX_BYTES} bytes (got ${json.length})`,
		};
	}
	return { ok: true, json };
}
