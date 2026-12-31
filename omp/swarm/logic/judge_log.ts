/**
 * Pure: one info log line per judged node (numbers + fixed tokens only).
 * Never include evidence, summary, check text, or free-form errors.
 */

const NODE_ID_RE = /^[A-Z][A-Za-z0-9]{0,31}$/;
const BACKEND_RE = /^[A-Za-z0-9._+/:-]{1,80}$/;

export type JudgeLogVerdict = "accept" | "reject" | "skipped";
export type JudgeSkipReason = "off" | "timeout" | "error";

export type JudgeLogInput = {
	nodeId: string;
	/** provider/model or a fixed token when skipped (e.g. none). */
	backend: string;
	ms: number;
	passed: number;
	total: number;
	verdict: JudgeLogVerdict;
	/** Required when verdict is skipped; ignored otherwise. */
	skipReason?: JudgeSkipReason;
};

function safeNodeId(id: string): string {
	const s = typeof id === "string" ? id.trim() : "";
	return NODE_ID_RE.test(s) ? s : "Unknown";
}

function safeBackend(b: string): string {
	const s = typeof b === "string" ? b.trim() : "";
	if (BACKEND_RE.test(s)) return s;
	return "unknown";
}

function nonNegInt(n: number): number {
	if (typeof n !== "number" || !Number.isFinite(n) || n < 0) return 0;
	return Math.floor(n);
}

/**
 * Build the single swarm judge info line.
 * skipped → always appends `reason=off|timeout|error` (default error if missing).
 */
export function formatJudgeLogLine(input: JudgeLogInput): string {
	const node = safeNodeId(input.nodeId);
	const backend = safeBackend(input.backend);
	const ms = nonNegInt(input.ms);
	const passed = nonNegInt(input.passed);
	const total = nonNegInt(input.total);
	const verdict: JudgeLogVerdict =
		input.verdict === "accept" || input.verdict === "reject" || input.verdict === "skipped"
			? input.verdict
			: "skipped";
	let line =
		`swarm judge node=${node} backend=${backend} ms=${ms} ` +
		`passed=${passed}/${total} verdict=${verdict}`;
	if (verdict === "skipped") {
		const reason: JudgeSkipReason =
			input.skipReason === "off" || input.skipReason === "timeout" || input.skipReason === "error"
				? input.skipReason
				: "error";
		line += ` reason=${reason}`;
	}
	return line;
}
