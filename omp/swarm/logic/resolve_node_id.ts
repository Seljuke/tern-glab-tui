/**
 * Lifecycle agent id → plan node (848e64c). Retries Name-2 → Name.
 * A nested agent id does not implicitly map to its parent's node.
 */
export function resolveLifecycleNodeId(
	agentId: string,
	opts: {
		agentToNode: ReadonlyMap<string, string>;
		nodeIds: ReadonlySet<string> | Iterable<string>;
		agentIdOnNode?: (id: string) => string | undefined;
	},
): string | undefined {
	if (!agentId) return undefined;
	if (opts.agentToNode.has(agentId)) return opts.agentToNode.get(agentId);
	const known =
		opts.nodeIds instanceof Set ? opts.nodeIds : new Set(opts.nodeIds);
	if (known.has(agentId)) return agentId;
	const m = /^(.*)-(\d+)$/.exec(agentId);
	if (m && known.has(m[1]!)) return m[1];
	const byAgent = opts.agentIdOnNode?.(agentId);
	return byAgent;
}
