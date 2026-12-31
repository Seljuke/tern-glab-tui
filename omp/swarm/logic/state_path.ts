/**
 * Pure: resolve and validate --swarm-state path (absolute only; no cwd fallback).
 */

export type StatePathResult =
	| { ok: true; path: string }
	| { ok: false; reason: string };

/**
 * Flag value must be a non-empty absolute path. No relative / cwd fallback.
 */
export function resolveSwarmStatePath(flag: unknown): StatePathResult {
	if (typeof flag !== "string" || !flag.trim()) {
		return {
			ok: false,
			// Panel/UI copy only — technical flag name stays in the log via setFatal.
			reason: "Swarm needs a saved state file path. Relaunch Swarm from the plugin.",
		};
	}
	const p = flag.trim();
	if (!p.startsWith("/")) {
		// Also allow Windows absolute later if needed; Linux/mac absolute only for now.
		if (!/^[A-Za-z]:[\\/]/.test(p)) {
			return {
				ok: false,
				reason: "Swarm state path must be absolute. Relaunch Swarm from the plugin.",
			};
		}
	}
	return { ok: true, path: p };
}

/** Fixed temp sibling used for atomic replace. */
export function swarmStateTempPath(statePath: string): string {
	return `${statePath}.tmp`;
}
