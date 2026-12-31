import * as fs from "fs";
import * as path from "path";
import { editApprovalTargets, type EditMode } from "./edit_targets";
import type { GuardResult } from "./multi_guard";
import { isolateWorkerShell } from "./worker_shell";

const GLOB = /[*?\[{]/;
const SELECTORS = /^(?::(?:raw|conflicts|[-+\d,]+))+$/;
const AMBIGUOUS_PATH = /[\\"\p{Cc}\p{Cf}]|[^\S ]/u;

function inTree(worktree: string, target: string): boolean {
	return target === worktree || (target.startsWith(`${worktree}${path.sep}`)
		&& !/(?:^|\/)\.git(?:\/|$)/i.test(target.slice(worktree.length + 1)));
}

function plainPath(target: string): boolean {
	return !!target && !target.startsWith("~") && !target.includes(":") && !AMBIGUOUS_PATH.test(target)
		&& !/(?:^|\/)\.\.(?:\/|$)/.test(target);
}

function treeAvailable(worktree: string): boolean {
	try {
		return fs.lstatSync(worktree).isDirectory() && fs.realpathSync(worktree) === worktree;
	} catch {
		return false;
	}
}

/** Check the existing object or the parent of a new file. Never mistake a dangling link for an absent file. */
function checkedPath(worktree: string, target: string, kind?: "directory" | "file"): string | undefined {
	const absolute = path.resolve(worktree, target);
	if (!inTree(worktree, absolute)) return;
	for (let prefix = absolute; ; prefix = path.dirname(prefix)) {
		let entry: fs.Stats;
		try {
			entry = fs.lstatSync(prefix);
		} catch (err) {
			if (kind || (err as NodeJS.ErrnoException).code !== "ENOENT" || prefix === worktree) return;
			continue;
		}
		try {
			const resolved = fs.realpathSync(prefix) + absolute.slice(prefix.length);
			if (!inTree(worktree, resolved)) return;
			if (kind) {
				const stat = entry.isSymbolicLink() ? fs.statSync(resolved) : entry;
				if (kind === "file" ? !stat.isFile() : !stat.isDirectory()) return;
			}
			return resolved;
		} catch {
			return;
		}
	}
}

function checkedLiteral(worktree: string, target: unknown, kind?: "directory" | "file"): string | undefined {
	if (typeof target !== "string" || !plainPath(target)) return;
	const resolved = checkedPath(worktree, target, kind);
	return resolved && plainPath(resolved) && resolved.trimEnd() === resolved ? resolved : undefined;
}

function selectorAliasesSafe(worktree: string, pathname: string, suffix: string): boolean {
	// The SDK prefers a real file at the selector spelling over peeling it.
	if (!checkedPath(worktree, pathname)) return false;
	if (suffix) {
		for (const part of suffix.slice(1).split(":")) {
			pathname += `:${part}`;
			if (!checkedPath(worktree, pathname)) return false;
		}
	}
	return true;
}

function checkedSelection(worktree: string, raw: string, tool: string): string | undefined {
	const index = raw.indexOf(":");
	const pathname = index === -1 ? raw : raw.slice(0, index);
	const suffix = index === -1 ? "" : raw.slice(index);
	if (suffix && ((tool !== "read" && tool !== "grep") || !SELECTORS.test(suffix))) return;
	let resolved = checkedLiteral(worktree, pathname);
	if (!resolved) return;

	if (suffix && !selectorAliasesSafe(worktree, resolved, suffix)) return;
	if (tool === "grep" || tool === "glob" || tool === "ast_grep") {
		const wildcard = resolved.search(GLOB);
		if (wildcard !== -1) {
			if (wildcard <= worktree.length) return;
			const prefix = resolved.slice(0, resolved.lastIndexOf(path.sep, wildcard));
			if (!checkedPath(worktree, prefix)) return;
			if (!pathname.includes("/") && GLOB.test(pathname) && resolved === `${worktree}/${pathname}`) {
				resolved = `${worktree}/**/${pathname}`;
			}
		}
		// OMP can also split paths on commas and spaces. Do not pass fragments it could
		// resolve again in the lead cwd. A known literal and simple brace globs are safe.
		if (resolved.includes(";") || (/[ ,]/.test(resolved.replace(/\{[^{} ]+\}/g, "") + suffix)
			&& (wildcard !== -1 || !fs.existsSync(resolved)))) return;
		if (wildcard !== -1 && tool === "glob" && pathname.endsWith("/")) resolved += "/";
	}
	return resolved + suffix;
}

function searchPath(worktree: string, name: string, raw: unknown): string | undefined {
	if (raw == null || raw === "") return checkedSelection(worktree, worktree, name);
	if (typeof raw !== "string") return;
	if (name === "read" || name === "find") return checkedSelection(worktree, raw.trim(), name);
	const entries: string[] = [];
	for (const part of raw.split(";")) {
		const entry = part.trim();
		if (entry.startsWith("!")) return;
		const checked = checkedSelection(worktree, entry, name);
		if (!checked) return;
		entries.push(checked);
	}
	const joined = entries.join(";");
	if (entries.length === 1) return joined;
	// A delimiter-containing existing file can also take precedence over a list.
	const colon = joined.indexOf(":", joined.lastIndexOf(";") + 1);
	return (colon === -1 ? checkedPath(worktree, joined)
		: selectorAliasesSafe(worktree, joined.slice(0, colon), joined.slice(colon))) ? joined : undefined;
}

export function guardWorkerTool(
	worktree: string,
	readOnly: boolean,
	name: string,
	input: Record<string, unknown> = {},
	edit?: { cwd: string; mode: EditMode },
): GuardResult {
	const writing = name === "write" || name === "edit" || name === "ast_edit";
	if (writing && readOnly) return { action: "block", reason: "swarm: this worker's assigned worktree is read-only." };
	const reading = name === "read" || name === "grep" || name === "glob" || name === "find" || name === "ast_grep";
	if (!reading && !writing && name !== "bash") {
		return { action: "block", reason: "swarm: this tool is not available to workers. Use native checkout tools or scoped bash." };
	}
	if (!treeAvailable(worktree)) return { action: "block", reason: "swarm: the assigned worktree is no longer available at its authorized path." };
	const outside = () => ({ action: "block", reason: `swarm: use plain paths inside the assigned worktree ${worktree} (not .git).` }) as const;

	if (reading) {
		const scope = searchPath(worktree, name, input.path);
		return scope ? { action: "input", input: { ...input, path: scope } } : outside();
	}
	if (name === "bash") {
		if (input.cwd != null && input.cwd !== "" && !checkedLiteral(worktree, input.cwd, "directory")) {
			return { action: "block", reason: `swarm: run commands inside the assigned worktree ${worktree}.` };
		}
		// The shell guard owns the final input and sets the working directory inside the namespace.
		return isolateWorkerShell(input, worktree, readOnly);
	}
	if (name === "write") {
		const target = checkedLiteral(worktree, input.path);
		return target && target !== worktree ? { action: "input", input: { ...input, path: target } } : outside();
	}
	if (name === "ast_edit") {
		const paths = input.paths;
		if (!Array.isArray(paths) || !paths.length) return outside();
		const targets: string[] = [];
		for (const raw of paths) {
			const target = checkedLiteral(worktree, raw, "file");
			if (!target || (GLOB.test(target) || /[,;]/.test(target))) {
				return { action: "block", reason: `swarm: name individual files under ${worktree} with ast_edit.` };
			}
			targets.push(target);
		}
		return { action: "input", input: { ...input, paths: targets } };
	}

	// Edit keeps its mode-specific payload intact. Validate every source and move
	// target using the tool's actual session cwd, not the one assigned to bash.
	if (edit) {
		try {
			const targets = editApprovalTargets(input, edit.cwd, edit.mode);
			if (targets.length && targets.every(target => {
				if (!plainPath(target) || /^@(?:\/|~)/.test(target)) return false;
				const absolute = checkedLiteral(worktree, path.resolve(edit.cwd, target));
				return absolute && absolute !== worktree;
			})) return { action: "none" };
		} catch { /* Unknown edit targets have no write authorization. */ }
	}
	return { action: "block", reason: `swarm: name all edit sources and destinations inside ${worktree} using absolute file paths.` };
}
