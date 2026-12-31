/**
 * Pure: collapse task items that share a node id — keep first, refuse rest.
 */

export type TaskItemRef = {
	/** Resolved planned node id, or null if not a swarm item. */
	nodeId: string | null;
	/** Original index in the items array. */
	index: number;
};

export type DedupeResult = {
	/** Indices to keep (first occurrence of each node id, plus non-swarm items). */
	keep: number[];
	/** nodeId → indices that were refused as duplicates. */
	refused: { nodeId: string; index: number }[];
};

export function dedupeTaskItemsByNodeId(items: TaskItemRef[]): DedupeResult {
	const seen = new Set<string>();
	const keep: number[] = [];
	const refused: { nodeId: string; index: number }[] = [];
	for (const it of items) {
		if (it.nodeId == null || it.nodeId === "") {
			keep.push(it.index);
			continue;
		}
		if (seen.has(it.nodeId)) {
			refused.push({ nodeId: it.nodeId, index: it.index });
			continue;
		}
		seen.add(it.nodeId);
		keep.push(it.index);
	}
	return { keep, refused };
}
