import type { SwarmNodeState } from "./types";

export type ReadinessNode = {
	id: string;
	needs: string[];
	state: SwarmNodeState;
	agentId?: string;
};

export type ReadinessInput = {
	nodes: ReadinessNode[];
	nodeId: string;
	reserved?: Set<string> | ReadonlyArray<string>;
};

function isReserved(reserved: ReadinessInput["reserved"], id: string): boolean {
	if (!reserved) return false;
	if (reserved instanceof Set) return reserved.has(id);
	return reserved.includes(id);
}

export function readiness(
	input: ReadinessInput,
): { ok: true } | { ok: false; reason: string } {
	const { nodes, nodeId } = input;
	if (!nodes || nodes.length === 0) {
		return {
			ok: false,
			reason:
				"swarm gate: no plan yet. Call swarm_plan({ nodes: [...] }) before spawning subagents.",
		};
	}

	const byId = new Map(nodes.map((n) => [n.id, n]));
	const node = byId.get(nodeId);
	if (!node) {
		const known = nodes.map((n) => n.id).join(", ");
		return {
			ok: false,
			reason: `swarm gate: spawn name/id "${nodeId}" is not a planned node. Planned: ${known}.`,
		};
	}

	const missing = node.needs.filter((d) => byId.get(d)?.state !== "done");
	if (missing.length) {
		const detail = missing
			.map((d) => `${d}(${byId.get(d)?.state ?? "missing"})`)
			.join(", ");
		return {
			ok: false,
			reason: `swarm gate: node "${nodeId}" blocked — needs not done: ${detail}`,
		};
	}

	if (node.state === "done") {
		return {
			ok: false,
			reason: `swarm gate: node "${nodeId}" is already accepted. To run it again, call swarm_decide with decision redo first.`,
		};
	}

	if (node.state === "running" || node.state === "checking") {
		return {
			ok: false,
			reason: `swarm gate: node "${nodeId}" is already ${node.state} (agentId=${node.agentId ?? ""}).`,
		};
	}

	if (isReserved(input.reserved, nodeId)) {
		return {
			ok: false,
			reason: `swarm gate: node "${nodeId}" spawn already reserved (awaiting start).`,
		};
	}

	return { ok: true };
}
