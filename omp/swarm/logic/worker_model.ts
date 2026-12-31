/**
 * Swarm --swarm-worker-model validation and identity compare (ignore thinking).
 */

/** Empty, leading dash, whitespace, or control characters → invalid. */
export function isSafeSwarmWorkerModel(selector: string | null | undefined): boolean {
	if (selector == null || typeof selector !== "string" || selector === "") {
		return false;
	}
	if (selector.startsWith("-")) return false;
	if (/[\s\0-\x1f\x7f]/.test(selector)) return false;
	return true;
}

/**
 * Compare models without thinking-level suffixes (`:low`, `:high`, …).
 * Trailing `:level` is stripped only when the suffix is a known thinking token
 * so provider/id with further colons still compares as identity.
 */
const THINKING_SUFFIX =
	/:(?:(minimal|low|medium|high|xhigh|max|persistent)|off|none|extra_high|extra-high)$/i;

export function modelIdentityForCompare(selector: string): string {
	const s = selector.trim();
	return s.replace(THINKING_SUFFIX, "");
}

export function modelsMatchIgnoringThinking(a: string, b: string): boolean {
	return modelIdentityForCompare(a) === modelIdentityForCompare(b);
}

/**
 * Keep the selected worker model and effort authoritative over task options.
 * The capture identifies picker levels rather than legacy comparison aliases.
 */
export function stripTaskWorkerModelOverrides(
	input: Record<string, unknown>,
	selector: string | null | undefined,
): boolean {
	if (!selector) return false;
	let stripped = "model" in input;
	if (stripped) delete input.model;
	if ("effort" in input && THINKING_SUFFIX.exec(selector)?.[1]) {
		delete input.effort;
		stripped = true;
	}
	return stripped;
}

export const WORKER_MODEL_FALLBACK_MSG = (
	chosen: string,
	used: string,
): string =>
	`Worker model ${chosen} could not be used. The agents run on ${used}.`;
