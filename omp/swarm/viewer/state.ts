import {
	GOAL_SNAPSHOT_MAX_BYTES, parseGoalSnapshot, type EffectiveCapacity, type GoalAction, type GoalArea,
	type GoalNotice, type GoalPlanCard, type GoalReason, type GoalResolvedReturn, type GoalReturnEdge, type GoalSnapshotV1,
} from "../logic/goal_snapshot";

export type Viewport = { x: number; y: number; zoom: number };
export type ViewerState = {
	feed: "connecting" | "live" | "delayed" | "terminal" | "disconnected";
	snapshot?: GoalSnapshotV1;
	focus?: string;
	pane: { width: number; height: number };
	/** Set once the user moves or zooms; until then the whole flow is framed. */
	viewport?: Viewport;
};
export type ViewerEvent =
	| { type: "snapshot" | "terminal"; snapshot: GoalSnapshotV1 }
	| { type: "disconnect" | "delayed" }
	| { type: "focus"; id: string }
	| { type: "resize"; width: number; height: number }
	| { type: "viewport"; viewport?: Viewport };

export const initialViewer: ViewerState = { feed: "connecting", pane: { width: 0, height: 0 } };

export function reduceViewer(state: ViewerState, event: ViewerEvent): ViewerState {
	const { pane } = state;
	switch (event.type) {
		case "snapshot": case "terminal":
			if (state.feed === "terminal" || state.feed === "disconnected" || event.snapshot.seq <= (state.snapshot?.seq ?? -1)) return state;
			return { ...state, snapshot: event.snapshot, feed: event.snapshot.terminal ? "terminal" : "live" };
		case "delayed":
			return state.feed === "live" ? { ...state, feed: "delayed" } : state;
		case "disconnect":
			return state.feed === "terminal" ? state : { ...state, feed: "disconnected" };
		case "focus": return state.focus === event.id ? state : { ...state, focus: event.id };
		case "resize":
			if (pane.width === event.width && pane.height === event.height) return state;
			return { ...state, pane: { width: event.width, height: event.height } };
		case "viewport": return { ...state, viewport: event.viewport };
	}
}

export function presentedFeed(state: ViewerState, snapshot: GoalSnapshotV1 | undefined, failed: boolean): ViewerState["feed"] | "layout-error" {
	if (state.feed === "disconnected" || state.feed === "delayed") return state.feed;
	if (failed) return "layout-error";
	if (snapshot?.terminal) return "terminal";
	return snapshot ? "live" : "connecting";
}

/** A result waits for the orchestrator to send it back or accept it. */
export function awaitsDecision(back: Pick<GoalReturnEdge, "state">): boolean {
	return back.state === "requested";
}

/** Beads travel only over confirmed work, or towards a decision that is still open. */
export function isMoving({ feed, snapshot }: ViewerState): boolean {
	return feed === "live" && snapshot?.phase === "running"
		&& (snapshot.cards.some(c => c.state === "active" && (c.kind === "plan" ? c.starts > 0 : !c.superseded))
			|| snapshot.edges.some(e => e.kind === "return" && awaitsDecision(e)));
}

const reasons: Record<GoalReason, string> = {
	gap: "Análise incompleta", unsupported: "Conclusão sem justificativa", incomplete: "Trabalho incompleto",
	"off-standard": "Fora da regra do projeto", defect: "Abordagem com erro técnico", "judge-unavailable": "Juiz sem resposta",
	"criteria-unmet": "Critério não confirmado pelo agente", "worker-blocked": "Agente parou e explicou o motivo",
	"verification-failed": "A verificação encontrou um problema", "no-change": "A branch não mudou",
	"files-missing": "Arquivos citados não conferem", "no-result": "Agente terminou sem resultado",
	"lead-review": "Reaberta na revisão final", "open-points": "Pontos em aberto na revisão final",
};
const actions: Record<GoalAction, string> = {
	decide: "O orquestrador decide: refazer ou aceitar", dispatch: "Iniciar a nova rodada",
	watch: "Nova rodada em andamento", settle: "O orquestrador resolve cada ponto",
};
export const areaNames: Record<GoalArea, string> = {
	behavior: "Comportamento", callers: "Quem chama", contracts: "Contratos", errors: "Erros",
	security: "Segurança", concurrency: "Concorrência", tests: "Testes", conventions: "Padrões",
};

export function countText(count: number, singular: string, plural = `${singular}s`) {
	return `${count} ${count === 1 ? singular : plural}`;
}

/** The goal card title; a standalone chat has no issue scope. */
export function goalText({ summary, fronts }: GoalSnapshotV1): { title: string; detail: string } {
	const { goal, issues, iid } = summary;
	const detail = !fronts.length ? "Montando o plano" : goal === "review-mr" ? countText(fronts.length, "revisor", "revisores") : countText(fronts.length, "swarm");
	if (goal === "review-mr") return { title: `Revisar o MR${iid ? ` !${iid}` : ""}`, detail };
	if (goal === "standalone") return { title: "Swarm", detail };
	const title = goal === "deliver-issues" && issues.admitted > 1 ? `Entregar ${countText(issues.admitted, "issue")}` : `Entregar a issue${iid ? ` #${iid}` : ""}`;
	return { title, detail };
}

/** Issue counts belong only to issue-delivery goals, never to a review or standalone chat. */
export function showsIssueSummary({ summary }: Pick<GoalSnapshotV1, "summary">): boolean {
	return summary.goal !== "review-mr" && summary.goal !== "standalone";
}

/** The state of a stage in two or three words; a second round is always said. */
export function stageText({ state, round, starts, kept }: Pick<GoalPlanCard, "state" | "round" | "starts" | "kept">): string {
	switch (state) {
		case "accepted": return kept ? "Aceito com ressalva" : round > 1 ? `Aprovado na R${round}` : "Concluído";
		case "active": return round > 1 ? `Rodada ${round}` : "Em curso";
		case "checking": return "Em avaliação";
		case "deciding": return "Aguarda decisão";
		case "failed": return "Reiniciando";
		case "cancelled": return "Cancelado";
		default: return round > 1 ? `Rodada ${round}` : starts ? "Reiniciando" : "Pendente";
	}
}

/** A review counts areas; issue work counts the criteria that define done. */
export function criteriaText({ criteria, covers }: Pick<GoalPlanCard, "criteria" | "covers">) {
	if (!criteria) return;
	const { verified, total } = criteria;
	return covers ? `${verified}/${total} ${total === 1 ? "área analisada" : "áreas analisadas"}`
		: `${verified}/${total} ${total === 1 ? "critério confirmado" : "critérios confirmados"}`;
}

export function sameNotice(a: GoalNotice, b: GoalNotice) {
	return a.reason === b.reason && a.next === b.next && a.card === b.card && a.judge === b.judge && a.areas?.join() === b.areas?.join();
}

function reasonText({ areas, reason }: Pick<GoalNotice, "areas" | "reason">) {
	return `${reasons[reason]}${areas?.length ? `: ${areas.map(a => areaNames[a]).join(", ")}` : ""}`;
}

export function decisionText(notice: GoalNotice) {
	return { judge: notice.judge === "rejected" ? "Parecer do juiz" : undefined, reason: reasonText(notice), action: actions[notice.next] };
}

export function resolvedReturnText(record: GoalResolvedReturn) {
	return `R${record.round} · ${reasonText(record)} · ${record.kept ? "aceita pelo orquestrador" : "refeita"}`;
}

export function capacityLabels(capacity?: EffectiveCapacity): string[] {
	const labels: string[] = [];
	const { depth, concurrency } = capacity ?? {};
	if (depth !== undefined) labels.push(depth === 0 ? "Subagentes desativados" : `Profundidade ${depth === "unbounded" ? "sem limite" : depth}`);
	if (concurrency !== undefined) labels.push(`Concorrência ${concurrency || "sem limite"} por sessão`);
	return labels;
}

export async function consumeFrames(stream: ReadableStream<Uint8Array>, dispatch: (event: ViewerEvent) => void, onFirstByte?: () => void) {
	const reader = stream.getReader();
	let buffer: Uint8Array | undefined;
	let used = 0, seq = -1;
	let terminal = false;
	try {
		for (;;) {
			const { value, done } = await reader.read();
			if (done) return;
			if (onFirstByte) {
				onFirstByte();
				onFirstByte = undefined;
			}
			let latest: GoalSnapshotV1 | undefined;
			let start = 0, invalid = false;
			while (start < value.length) {
				const newline = value.indexOf(10, start);
				if (seq < 0 && !used && newline === start) {
					start++;
					continue; // Transport keepalive only until the first projection.
				}
				const part = value.subarray(start, newline < 0 ? value.length : newline);
				if (used + part.length > GOAL_SNAPSHOT_MAX_BYTES) {
					invalid = true;
					break;
				}
				// Most reads contain whole lines. Only fragmented lines need a copy.
				if (used || newline < 0) {
					buffer ??= new Uint8Array(GOAL_SNAPSHOT_MAX_BYTES);
					buffer.set(part, used);
					used += part.length;
				}
				if (newline < 0) break;
				const frame = parseGoalSnapshot(used ? buffer!.subarray(0, used) : part);
				if (!frame || frame.seq <= seq) {
					invalid = true;
					break;
				}
				if (frame.terminal) {
					terminal = true;
					dispatch({ type: "terminal", snapshot: frame });
					return;
				}
				seq = frame.seq;
				latest = frame;
				start = newline + 1;
				used = 0;
			}
			if (latest) dispatch({ type: "snapshot", snapshot: latest });
			if (invalid) return;
		}
	} finally {
		if (!terminal) dispatch({ type: "disconnect" });
		reader.cancel().catch(() => { /* The transport may already have failed. */ });
	}
}
