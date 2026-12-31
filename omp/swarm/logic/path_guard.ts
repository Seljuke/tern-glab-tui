/**
 * Path rewrite and write/edit guards for multi-issue swarm.
 */
import * as fs from "fs";
import * as os from "os";
import * as path from "path";
import { editApprovalTargets, type EditMode } from "./edit_targets";

/**
 * Write places (multi-issue). Order by realpath:
 * 1. under any allowWorktrees → allow
 * 2. under mainRepo or anywhere under mainRepo.worktrees/ → refuse
 * 3. under os.tmpdir() → allow
 * 4. else refuse
 */
export type Places = {
	allowWorktrees: string[];
	mainRepo: string;
	dirLabel: string;
};

const ZWSP = /[\u200B-\u200D\uFEFF]/g;

export function stripZeroWidth(s: string): string {
	return s.replace(ZWSP, "");
}

export function outsideWriteError(targetPath: string, dirLabel: string): string {
	return `swarm: ${targetPath} is outside your worktree. Write only under ${dirLabel}.`;
}

export function expandHome(p: string): string {
	if (p === "~") return os.homedir();
	if (p.startsWith("~/") || p.startsWith("~" + path.sep)) {
		return path.join(os.homedir(), p.slice(2));
	}
	return p;
}

/** Longest existing prefix realpath + missing tail. */
export function tryRealpath(p: string): string {
	const abs = path.resolve(expandHome(p));
	try {
		return fs.realpathSync(abs);
	} catch {
		/* walk */
	}
	const parts = abs.split(path.sep);
	let lastReal = "";
	let failAt = parts.length;
	for (let j = 1; j <= parts.length; j++) {
		const c = parts.slice(0, j).join(path.sep) || path.sep;
		try {
			lastReal = fs.realpathSync(c);
		} catch {
			failAt = j;
			break;
		}
	}
	if (!lastReal) return abs;
	const missing = parts.slice(failAt - 1).join(path.sep);
	return missing ? path.join(lastReal, missing) : lastReal;
}

function underDir(absFile: string, absDir: string): boolean {
	const f = tryRealpath(absFile);
	const d = tryRealpath(absDir);
	const prefix = d.endsWith(path.sep) ? d : d + path.sep;
	return f === d || f.startsWith(prefix);
}

function isSchemePath(p: string): boolean {
	return /^[a-zA-Z][a-zA-Z0-9+.-]*:\/\//.test(p);
}

function isAllowedOmpScheme(p: string): boolean {
	const m = p.match(/^([a-zA-Z][a-zA-Z0-9+.-]*):\/\//);
	if (!m) return false;
	const s = m[1]!.toLowerCase();
	return s === "local" || s === "agent" || s === "proc";
}

export function rewriteReadPath(
	pathInput: string | undefined,
	worktree: string,
): string {
	if (pathInput === undefined || pathInput === null || pathInput === "") {
		return worktree;
	}
	const p = pathInput;
	if (p.startsWith("/") || isSchemePath(p) || p === "~" || p.startsWith("~/")) {
		return p;
	}
	if (p.includes(";")) {
		return p
			.split(";")
			.map((part) => rewriteReadPath(part, worktree))
			.join(";");
	}
	// local:x / agent:x / proc:x without :// are ordinary relative names (same as write rule).
	if (/^(local|agent|proc):(?!\/)/i.test(p)) {
		return path.join(worktree, p);
	}
	const m = p.match(/^([^:]+)(:.*)?$/);
	if (m) {
		const base = m[1]!;
		const suffix = m[2] ?? "";
		if (base.startsWith("/") || isSchemePath(base)) return p;
		return path.join(worktree, base) + suffix;
	}
	return path.join(worktree, p);
}

/** True only for omp schemes with :// (local://, agent://, proc://). */
export function isAllowedOmpUri(p: string): boolean {
	return isAllowedOmpScheme(p);
}

function resolveWriteAbs(raw: string, baseDir: string): string {
	const expanded = expandHome(stripZeroWidth(raw));
	if (path.isAbsolute(expanded)) return expanded;
	return path.resolve(baseDir, expanded);
}

function displayPath(raw: string, abs: string): string {
	const exp = expandHome(raw);
	return path.isAbsolute(exp) ? exp : abs;
}

export function guardWritePath(
	pathInput: string,
	places: Places,
): { ok: true; abs: string } | { ok: false; error: string } {
	const label = places.dirLabel;
	const raw = stripZeroWidth(String(pathInput ?? ""));
	if (!raw) {
		return { ok: false, error: outsideWriteError("(empty)", label) };
	}
	if (isSchemePath(raw)) {
		if (isAllowedOmpScheme(raw)) return { ok: true, abs: raw };
		return { ok: false, error: outsideWriteError(raw, label) };
	}

	const base = places.allowWorktrees[0] || places.mainRepo;
	const abs = resolveWriteAbs(raw, base);
	const shown = displayPath(raw, abs);

	for (const wt of places.allowWorktrees) {
		if (underDir(abs, wt)) {
			return { ok: true, abs: tryRealpath(abs) };
		}
	}

	const wtsRoot = `${places.mainRepo.replace(/\/$/, "")}.worktrees`;
	if (underDir(abs, places.mainRepo) || underDir(abs, wtsRoot)) {
		return { ok: false, error: outsideWriteError(shown, label) };
	}

	if (underDir(abs, os.tmpdir())) {
		return { ok: true, abs: tryRealpath(abs) };
	}

	return { ok: false, error: outsideWriteError(shown, label) };
}

export function guardEditArgs(
	args: Record<string, unknown>,
	places: Places,
	mode: EditMode,
): { ok: true; paths: string[] } | { ok: false; error: string } {
	const label = places.dirLabel;
	const cwd = places.allowWorktrees[0] || places.mainRepo;
	let targets: string[];
	try {
		targets = editApprovalTargets(args, cwd, mode);
	} catch {
		return {
			ok: false,
			error: `swarm: could not read the target of this edit. Name files under ${label}.`,
		};
	}
	if (targets.length === 0) {
		return {
			ok: false,
			error: `swarm: could not read the target of this edit. Name files under ${label}.`,
		};
	}
	for (const t of targets) {
		const expanded = expandHome(stripZeroWidth(t));
		const abs = path.isAbsolute(expanded)
			? expanded
			: path.resolve(cwd, expanded);
		const g = guardWritePath(abs, places);
		if (!g.ok) {
			return { ok: false, error: outsideWriteError(abs, label) };
		}
	}
	return { ok: true, paths: targets };
}

export function isPathInsideWorktree(filePath: string, worktree: string): boolean {
	return underDir(filePath, worktree);
}

export type { EditMode };
