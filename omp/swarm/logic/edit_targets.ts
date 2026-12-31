/**
 * Edit write targets via omp EditTool.approvalTargets for the session's real mode.
 * Magic mode uses splitMagicSections (EditTool.approvalTargets is empty for magic).
 * Hashline/apply_patch/patch move destinations are always included (omp hashline
 * omits `MV dest` after section body lines in some payloads).
 */
import * as path from "path";

export type EditMode =
	| "sloppy"
	| "hashline"
	| "apply_patch"
	| "patch"
	| "replace"
	| "magic";

export type EditToolLike = {
	new (
		session: { cwd: string },
		mode?: EditMode,
	): {
		approvalTargets: (args: unknown) => readonly string[];
		touchedFiles?: (args: unknown) => readonly string[] | undefined;
	};
};

export type MagicSplitFn = (input: string) => {
	runs: { path: string; text?: string }[];
	outside?: string;
};

let EditToolCtor: EditToolLike | null = null;
let magicSplit: MagicSplitFn | null = null;

export function bindEditTool(ctor: EditToolLike): void {
	EditToolCtor = ctor;
}

export function bindMagicSplit(fn: MagicSplitFn): void {
	magicSplit = fn;
}

function resolveTarget(p: string, cwd: string): string {
	const t = p.trim();
	if (!t) return t;
	if (path.isAbsolute(t)) return t;
	return path.resolve(cwd, t);
}

/** Hashline `MV DEST` lines (section-local rename/move). */
export function hashlineMoveDestinations(input: string, cwd: string): string[] {
	const out: string[] = [];
	for (const line of input.split(/\r?\n/)) {
		const m = /^\s*MV\s+(.+?)\s*$/.exec(line);
		if (!m) continue;
		const dest = m[1]!.trim();
		if (dest) out.push(resolveTarget(dest, cwd));
	}
	return out;
}

/** apply_patch `*** Move to: path` lines. */
export function applyPatchMoveDestinations(input: string, cwd: string): string[] {
	const out: string[] = [];
	for (const line of input.split(/\r?\n/)) {
		const m = /^\*\*\*\s+Move to:\s*(.+?)\s*$/i.exec(line);
		if (!m) continue;
		const dest = m[1]!.trim();
		if (dest) out.push(resolveTarget(dest, cwd));
	}
	return out;
}

/** patch-mode `rename` fields on edits. */
export function patchRenameDestinations(
	args: Record<string, unknown>,
	cwd: string,
): string[] {
	const out: string[] = [];
	const edits = args.edits;
	if (!Array.isArray(edits)) return out;
	for (const e of edits) {
		if (!e || typeof e !== "object") continue;
		const ren = (e as { rename?: unknown }).rename;
		if (typeof ren === "string" && ren.trim()) {
			out.push(resolveTarget(ren.trim(), cwd));
		}
	}
	return out;
}

function uniqKeep(paths: string[]): string[] {
	const seen = new Set<string>();
	const out: string[] = [];
	for (const p of paths) {
		if (!p || seen.has(p)) continue;
		seen.add(p);
		out.push(p);
	}
	return out;
}

/**
 * Paths the edit tool would write for this mode only (not a union of all modes).
 * Callers must pass the session's resolveEditToolMode result.
 * Includes move/rename destinations even when omp's approvalTargets omits them.
 */
export function editApprovalTargets(
	args: Record<string, unknown>,
	cwd: string,
	mode: EditMode,
): string[] {
	if (!mode) {
		throw new Error("swarm: edit mode is required for approvalTargets");
	}
	if (mode === "magic") {
		if (!magicSplit) {
			throw new Error(
				"swarm: magic split is not bound; call bindMagicSplit(splitMagicSections) at load",
			);
		}
		const input = String(
			args.input ?? args.content ?? args.script ?? args.source ?? "",
		);
		const { runs } = magicSplit(input);
		return runs.map((r) => r.path).filter(Boolean);
	}
	if (!EditToolCtor) {
		throw new Error(
			"swarm: EditTool is not bound; the extension must call bindEditTool(EditTool) at load",
		);
	}
	const tool = new EditToolCtor({ cwd }, mode);
	const base = [...tool.approvalTargets(args)].filter(Boolean);
	// Prefer touchedFiles when it adds move destinations omp already resolved.
	let touched: string[] = [];
	try {
		const tf = tool.touchedFiles?.(args);
		if (Array.isArray(tf)) touched = [...tf].filter(Boolean);
	} catch {
		/* */
	}

	const input = String(
		args.input ?? args.content ?? args.script ?? args.source ?? "",
	);
	let moves: string[] = [];
	if (mode === "hashline") {
		moves = hashlineMoveDestinations(input, cwd);
	} else if (mode === "apply_patch") {
		moves = applyPatchMoveDestinations(input, cwd);
	} else if (mode === "patch") {
		moves = patchRenameDestinations(args, cwd);
	}

	return uniqKeep([...base, ...touched, ...moves]);
}
