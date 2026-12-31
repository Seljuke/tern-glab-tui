/**
 * Native mutation classification and lead multi-issue path isolation.
 */
import * as path from "path";
import {
	expandHome,
	guardEditArgs,
	guardWritePath,
	isAllowedOmpUri,
	isPathInsideWorktree,
	outsideWriteError,
	rewriteReadPath,
	stripZeroWidth,
	type Places,
} from "./path_guard";
import type { EditMode } from "./edit_targets";

export type GuardPlace = {
	kind: "lead";
	mainRepo: string;
	allowWorktrees: string[];
	dirLabel: string;
	/** Lead's own worktree (default bash cwd). */
	leadDir: string;
	editMode?: EditMode;
	/** Detached read-only worktrees in the launch, including the lead if applicable. */
	verifyOnlyWorktrees?: readonly string[];
};

export type GuardResult =
	| { action: "none" }
	| { action: "block"; reason: string }
	| { action: "input"; input: Record<string, unknown> };

const NATIVE_WRITE_TOOLS: Readonly<Record<string, true>> = {
	write: true, edit: true, ast_edit: true, eval: true,
};
const VERIFY_ONLY_BLOCK = {
	action: "block",
	reason: "swarm: verify-only worktrees are read-only; do not write, edit, or run commands that change files.",
} as const;

function placesOf(place: GuardPlace): Places {
	let allowWorktrees = place.allowWorktrees;
	// Keep mixed launch paths rooted at the mapped lead without widening the allowed set.
	const leadIndex = place.verifyOnlyWorktrees?.length ? allowWorktrees.indexOf(place.leadDir) : -1;
	if (leadIndex > 0) {
		allowWorktrees = allowWorktrees.slice();
		allowWorktrees[leadIndex] = allowWorktrees[0]!;
		allowWorktrees[0] = place.leadDir;
	}
	return { allowWorktrees, mainRepo: place.mainRepo, dirLabel: place.dirLabel };
}

function isAbsoluteOrScheme(p: string): boolean {
	const s = stripZeroWidth(p);
	if (!s) return false;
	if (s.startsWith("/") || s === "~" || s.startsWith("~/")) return true;
	return /^[a-zA-Z][a-zA-Z0-9+.-]*:\/\//.test(s);
}

function rewriteAstPaths(
	paths: unknown,
	worktree: string,
): { ok: true; paths: string[] } | { ok: false } {
	if (paths === undefined || paths === null) return { ok: false };
	if (Array.isArray(paths)) {
		if (paths.length === 0) return { ok: false };
		return {
			ok: true,
			paths: paths.map((p) => {
				const s = String(p);
				if (isAbsoluteOrScheme(s)) return s;
				return path.join(worktree, s);
			}),
		};
	}
	if (typeof paths === "string" && paths) {
		const s = paths;
		return {
			ok: true,
			paths: [isAbsoluteOrScheme(s) ? s : path.join(worktree, s)],
		};
	}
	return { ok: false };
}

function lspIsWriting(input: Record<string, unknown>): boolean {
	const action = String(input.action ?? input.operation ?? "").toLowerCase();
	const apply = input.apply;
	if (action === "request") return true;
	if (action === "rename" || action === "rename_file") {
		// apply false → preview only
		if (apply === false || apply === "false") return false;
		return true;
	}
	if (action === "code_actions" || action === "codeaction" || action === "code_action") {
		return apply === true || apply === "true";
	}
	return false;
}

/** One mutation policy for detached mappings and lease-exempt attempts in any mode. */
export function isNativeWrite(name: string, input?: Record<string, unknown> | null): boolean {
	return NATIVE_WRITE_TOOLS[name] === true || (name === "lsp" && !!input && lspIsWriting(input));
}

const LSP_SENTENCE =
	"swarm: lsp renames are off in a swarm of several issues; use edit.";

function isVerifyOnlyTarget(target: string, cwd: string, worktrees: readonly string[]): boolean {
	const expanded = expandHome(stripZeroWidth(target));
	const absolute = path.isAbsolute(expanded) ? expanded : path.resolve(cwd, expanded);
	return worktrees.some((worktree) => isPathInsideWorktree(absolute, worktree));
}

/** Guard one lead tool call for multi-issue isolation. */
export function guardToolCall(
	place: GuardPlace,
	toolName: string,
	input: Record<string, unknown> | null | undefined,
): GuardResult {
	const name = String(toolName || "");
	const { leadDir, verifyOnlyWorktrees } = place;
	const args = input && typeof input === "object" ? input : null;

	if (name === "write") {
		if (!args) return { action: "none" };
		const next = { ...args };
		const places = placesOf(place);
		const raw = next.path ?? next.file ?? next.filePath;
		if (raw == null || !String(raw)) {
			return {
				action: "block",
				reason: outsideWriteError("(empty)", places.dirLabel),
			};
		}
		const pathArg = String(raw);
		const g = guardWritePath(pathArg, places);
		if (!g.ok) return { action: "block", reason: g.error };
		if (
			verifyOnlyWorktrees && path.isAbsolute(g.abs) &&
			isVerifyOnlyTarget(g.abs, leadDir, verifyOnlyWorktrees)
		) {
			return VERIFY_ONLY_BLOCK;
		}
		// Only leave omp URIs with :// untouched; local:x is a relative path under the wt.
		if (!isAllowedOmpUri(pathArg)) next.path = g.abs;
		return { action: "input", input: next };
	}

	if (name === "edit") {
		const { editMode } = place;
		if (!args || !editMode) {
			return {
				action: "block",
				reason: `swarm: could not read the target of this edit. Name files under ${place.dirLabel}.`,
			};
		}
		const ge = guardEditArgs({ ...args }, placesOf(place), editMode);
		if (!ge.ok) return { action: "block", reason: ge.error };
		if (verifyOnlyWorktrees && ge.paths.some((target) => isVerifyOnlyTarget(target, leadDir, verifyOnlyWorktrees))) {
			return VERIFY_ONLY_BLOCK;
		}
		return { action: "none" };
	}

	if (name === "ast_edit") {
		const places = placesOf(place);
		if (!args) {
			return {
				action: "block",
				reason: outsideWriteError("(empty)", places.dirLabel),
			};
		}
		const next = { ...args };
		const rw = rewriteAstPaths(next.paths, leadDir);
		if (!rw.ok) {
			return {
				action: "block",
				reason: outsideWriteError("(empty paths)", places.dirLabel),
			};
		}
		for (const p of rw.paths) {
			const g = guardWritePath(p, places);
			if (!g.ok) return { action: "block", reason: g.error };
			if (
				verifyOnlyWorktrees && path.isAbsolute(g.abs) &&
				isVerifyOnlyTarget(g.abs, leadDir, verifyOnlyWorktrees)
			) {
				return VERIFY_ONLY_BLOCK;
			}
		}
		next.paths = rw.paths;
		return { action: "input", input: next };
	}

	if (name === "bash") {
		const next = { ...args };
		const cwd = next.cwd != null ? String(next.cwd) : undefined;
		if (!cwd) {
			next.cwd = leadDir;
			return { action: "input", input: next };
		}
		const expanded = expandHome(cwd);
		const abs = path.isAbsolute(expanded) ? expanded : path.resolve(leadDir, expanded);
		if (!place.allowWorktrees.some((d) => isPathInsideWorktree(abs, d))) {
			return {
				action: "block",
				reason: `swarm: run commands in ${place.dirLabel}.`,
			};
		}
		next.cwd = abs;
		return { action: "input", input: next };
	}

	if (name === "read" || name === "grep" || name === "glob" || name === "find") {
		if (!args && name === "read") return { action: "none" };
		const scope = args && Object.prototype.propertyIsEnumerable.call(args, "path") ? args.path : undefined;
		if (scope == null || scope === "") return { action: "input", input: { ...args, path: leadDir } };
		if (typeof scope === "string") {
			return { action: "input", input: { ...args, path: rewriteReadPath(scope, leadDir) } };
		}
		return { action: "none" };
	}

	if (name === "lsp") {
		if (!args) return { action: "none" };
		const next = { ...args };
		const file = next.file;
		if (lspIsWriting(next)) {
			const target = typeof file === "string" ? file : leadDir;
			if (verifyOnlyWorktrees && isVerifyOnlyTarget(target, leadDir, verifyOnlyWorktrees)) {
				return VERIFY_ONLY_BLOCK;
			}
			return { action: "block", reason: LSP_SENTENCE };
		}
		if (typeof file === "string" && file !== "*" && !isAbsoluteOrScheme(file)) {
			next.file = path.join(leadDir, file);
			return { action: "input", input: next };
		}
	}

	return { action: "none" };
}
