/**
 * Pure lifecycle rules for swarm nodes (no I/O).
 * Spec: after ended ignore all; started only for an agent id never seen on the node;
 * progress/finish only from node's current agent; startedAt restarts every try.
 */

import { MAX_TRIES, type SwarmNodeState } from "./types";

export type LifecycleNode = {
	id: string;
	state: SwarmNodeState;
	tries: number;
	agentId?: string;
	/** Every agent id that has ever started on this node (incl. failed tries). */
	seenAgentIds?: string[];
	startedAt?: number;
	endedAt?: number;
	note?: string;
	tokens?: number;
	tool?: string;
};

export type LifecycleState = {
	ended: boolean;
	nodes: LifecycleNode[];
};

export type LifecycleEvent =
	| { kind: "started"; agentId: string; atMs: number }
	| {
			kind: "progress";
			agentId: string;
			tokens?: number;
			tool?: string;
	  }
	| {
			kind: "finish";
			agentId: string;
			status: "completed" | "failed" | "aborted";
			atMs: number;
	  };

export type LifecycleResult =
	| { applied: false; reason: string }
	| { applied: true; node: LifecycleNode; effect: "started" | "progress" | "finish_signal" };

function findNode(
	state: LifecycleState,
	agentId: string,
	resolveNodeId: (agentId: string) => string | undefined,
): LifecycleNode | undefined {
	const id = resolveNodeId(agentId);
	if (!id) return undefined;
	return state.nodes.find((n) => n.id === id);
}

function seenList(node: LifecycleNode): string[] {
	if (Array.isArray(node.seenAgentIds) && node.seenAgentIds.length) {
		return [...node.seenAgentIds];
	}
	// Bootstrap from current agentId if history was never recorded.
	return node.agentId ? [node.agentId] : [];
}

/**
 * Apply one lifecycle event. Mutates nothing — returns a patch node when applied.
 */
export function applyLifecycleEvent(
	state: LifecycleState,
	event: LifecycleEvent,
	resolveNodeId: (agentId: string) => string | undefined,
): LifecycleResult {
	if (state.ended) {
		return { applied: false, reason: "ended" };
	}
	const node = findNode(state, event.agentId, resolveNodeId);
	if (!node) {
		return { applied: false, reason: "unknown_node" };
	}

	if (event.kind === "started") {
		if (node.state === "done") {
			return { applied: false, reason: "already_done" };
		}
		const seen = seenList(node);
		// Agent id already seen on this node (dup or late revival after Name-2 failed) → no-op.
		if (seen.includes(event.agentId)) {
			return { applied: false, reason: "duplicate_started" };
		}
		// Late started while a newer agent is current: ignore.
		if (
			node.agentId &&
			node.agentId !== event.agentId &&
			(node.state === "running" || node.state === "checking")
		) {
			return { applied: false, reason: "stale_started" };
		}
		const tries = Math.min(MAX_TRIES, (node.tries || 0) + 1);
		const nextSeen = [...seen, event.agentId];
		const next: LifecycleNode = {
			...node,
			state: "running",
			startedAt: event.atMs,
			endedAt: undefined,
			agentId: event.agentId,
			seenAgentIds: nextSeen,
			tries,
			note: undefined,
		};
		return { applied: true, node: next, effect: "started" };
	}

	if (!node.agentId || node.agentId !== event.agentId) {
		return { applied: false, reason: "not_current_agent" };
	}
	if (node.state === "done" || node.state === "failed" || node.state === "aborted") {
		return { applied: false, reason: "terminal" };
	}

	if (event.kind === "progress") {
		const next: LifecycleNode = { ...node };
		let changed = false;
		if (typeof event.tokens === "number" && event.tokens !== node.tokens) {
			next.tokens = event.tokens;
			changed = true;
		}
		if (event.tool && event.tool !== node.tool) {
			next.tool = event.tool;
			changed = true;
		}
		if (!changed) {
			return { applied: false, reason: "no_change" };
		}
		return { applied: true, node: next, effect: "progress" };
	}

	return { applied: true, node: { ...node }, effect: "finish_signal" };
}
