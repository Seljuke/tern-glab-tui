import "@xyflow/react/dist/style.css";
import "./viewer.css";
import * as React from "react";
import { createRoot } from "react-dom/client";
import { ReactFlow, ViewportPortal, type Node, type NodeProps } from "@xyflow/react";
import type { GoalNotice, GoalPlanCard, GoalReturnEdge, GoalSnapshotV1, GoalSpawnCard } from "../logic/goal_snapshot";
import { indexGoal, layoutGoal, type GoalLayout, type Placed, type Tone, type Wire } from "./layout";
import {
	areaNames, awaitsDecision, capacityLabels, consumeFrames, countText, criteriaText, decisionText, goalText, initialViewer, isMoving,
	presentedFeed, reduceViewer, resolvedReturnText, sameNotice, showsIssueSummary, stageText, type ViewerEvent, type ViewerState,
} from "./state";

let capability = location.hash.slice(1);
history.replaceState(null, "", "/");

type Dispatch = React.Dispatch<ViewerEvent>;
type Scene = { frame: string; snapshot: GoalSnapshotV1; layout: GoalLayout; zoom: number };
type FlowNode = Node<{ box: Placed; scene: Scene; inspect: (id: string) => void }, "card">;

async function subscribe(dispatch: Dispatch, signal: AbortSignal, authenticated: () => void) {
	const navigation = performance.getEntriesByType("navigation")[0] as PerformanceNavigationTiming | undefined;
	const reload = !capability && navigation?.type === "reload";
	if (!reload && !/^[0-9a-f]{64}$/.test(capability)) {
		capability = "";
		dispatch({ type: "disconnect" });
		return;
	}
	const pending = fetch("/events", {
		method: "GET", headers: reload ? { "X-Swarm-Reload": "1" } : { Authorization: `Bearer ${capability}` },
		cache: "no-store", credentials: "omit",
		mode: "same-origin", redirect: "error", referrerPolicy: "no-referrer", signal,
	});
	capability = "";
	const response = await pending;
	if (response.status !== 200 || !response.body) {
		dispatch({ type: "disconnect" });
		return;
	}
	if (!reload) {
		authenticated();
		await consumeFrames(response.body, dispatch);
		return;
	}
	// A reload has no fragment. Identify this pending response to the original
	// dock; only the host can approve it, and only over the child control pipe.
	const tag = response.headers.get("X-Swarm-Reload");
	if (!tag || !/^[a-f0-9]{32}$/.test(tag)) throw new Error("Missing reload request");
	const root = document.getElementById("viewer")!;
	root.dataset.reload = tag;
	try {
		await consumeFrames(response.body, dispatch, () => {
			delete root.dataset.reload;
			authenticated();
		});
	} finally {
		delete root.dataset.reload;
	}
}

const phases = { planning: "Planejando", running: "Em execução", cancelled: "Cancelado", ended: "Encerrado" };
const stages = { investigate: "Investigar", implement: "Implementar", verify: "Verificar", review: "Revisar", step: "Etapa" };
const spawnStates: Record<GoalSpawnCard["state"], string> = {
	active: "em curso", queued: "na fila", succeeded: "concluído", failed: "falhou", stopped: "parado", "stop-unconfirmed": "sem confirmação",
};
const returns = { requested: "Aguarda decisão", accepted: "Será refeita", started: "Nova rodada em curso" };
const titleOf = (card: GoalPlanCard) => card.title ?? `${stages[card.stage]} ${card.id.slice(1)}`;

function finalText({ finalize, summary, cards }: GoalSnapshotV1): string {
	if (finalize === "ready") return summary.goal === "review-mr" ? "Revisão concluída" : "Aprovada pelo orquestrador";
	if (finalize === "blocked") return "Interrompida";
	if (summary.notice?.next === "settle") return "Pontos em aberto";
	const plans = cards.filter(c => c.kind === "plan");
	return !plans.length ? "Aguardando o plano" : plans.some(c => c.state !== "accepted") ? "Aguardando as etapas" : "Pronta para começar";
}

const paths = {
	goal: "M10 1.4 18.6 10 10 18.6 1.4 10z M10 5.2 14.8 10 10 14.8 5.2 10z",
	flow: "M1.5 7.4 10 1.8l8.5 5.6L10 13zM1.5 12.4 10 18l8.5-5.6",
	fork: "M10 17v-6.5M10 10.5C10 7 7.5 6 4 6M10 10.5C10 7 12.5 6 16 6M6.6 3.2 3.6 6l3 2.8M13.4 3.2 16.4 6l-3 2.8",
	judge: "M10 2v15M6 18h8M2 6l8-2 8 2M4 6l-2.7 7h5.4L4 6zm12 0-2.7 7h5.4L16 6zM1.3 13q2.7 3 5.4 0m6.6 0q2.7 3 5.4 0",
	back: "M8 4 3 9l5 5M3 9h10a4 4 0 0 1 4 4v3",
	lock: "M4.5 9h11v8h-11zM7 9V6a3 3 0 0 1 6 0v3M10 12.4v1.8",
	ok: "M4 10.4l4.2 4.2L16.4 6", active: "M10 6.4a3.6 3.6 0 1 0 .01 0", idle: "M10 3.6a6.4 6.4 0 1 0 .01 0M10 6.4V10l2.6 1.8",
	ask: "M7 7.4a3 3 0 1 1 4.4 2.6c-1 .6-1.4 1.1-1.4 2.1M10 15.2v.1", stop: "M5.6 5.6l8.8 8.8m0-8.8-8.8 8.8", warn: "M10 2 2 17h16zM10 8v3m0 3v.1",
	next: "M7 5l5 5-5 5", prev: "M13 5l-5 5 5 5", plus: "M4 10h12M10 4v12", minus: "M4 10h12", list: "M3 5h14M3 10h14M3 15h9",
};
function Icon({ name, size = 15 }: { name: keyof typeof paths; size?: number }) {
	return <svg aria-hidden="true" width={size} height={size} viewBox="0 0 20 20" fill="none" stroke="currentColor" strokeWidth="1.8" strokeLinecap="round" strokeLinejoin="round"><path d={paths[name]} /></svg>;
}

function emblem(card: GoalPlanCard): keyof typeof paths {
	switch (card.state) {
		case "accepted": return card.stage === "verify" ? "fork" : "ok";
		case "active": case "checking": return card.stage === "verify" ? "fork" : "active";
		case "deciding": return "ask";
		case "failed": return "back";
		case "cancelled": return "stop";
		default: return card.stage === "verify" ? "fork" : "idle";
	}
}

function toneClass(tone: Tone | undefined): string {
	return typeof tone === "number" ? `lane-${tone}` : tone ?? "neutral";
}

function Words({ box, scene }: { box: Placed; scene: Scene }) {
	const { snapshot, layout: { index } } = scene;
	if (box.kind === "goal") {
		const { title, detail } = goalText(snapshot);
		return <><strong>{title}</strong><span>{detail}</span></>;
	}
	if (box.kind === "final") return <><strong>Revisão final</strong><span>{finalText(snapshot)}</span></>;
	if (box.kind === "human") {
		const review = snapshot.summary.goal === "review-mr", ready = snapshot.finalize === "ready";
		return <><strong>{review ? "Relatório da revisão" : "Integração humana"}</strong>
			<span>{ready ? (review ? "Entregue na CLI" : "Pronto para você integrar") : review ? "Aguardando a revisão" : "Aguardando aprovação"}</span></>;
	}
	const card = index.cards.get(box.id) as GoalPlanCard;
	const lane = index.laneOf.get(card.id)!;
	return <>
		<strong>{titleOf(card)}</strong>
		<span>{lane.name} · {stageText(card)}</span>
		{box.agents.length > 0 && <span className="agents">
			{box.agents.map(a => <span key={a.id} data-agent={a.id} data-state={a.state} style={{ marginLeft: a.depth * 12 }}><i /><b>{a.name}</b><small>{spawnStates[a.state]}</small></span>)}
			{box.more > 0 && <span className="more">+{countText(box.more, "agente")}</span>}
		</span>}
	</>;
}

function Card({ data }: NodeProps<FlowNode>) {
	const { box, scene, inspect } = data;
	const { snapshot, layout: { index } } = scene;
	const { id, kind } = box;
	if (kind === "lane") {
		const lane = index.lanes.find(l => l.front.id === id)!;
		return <div className={`lane-name ${toneClass(box.tone)}`} data-lane={id}>{snapshot.summary.goal === "review-mr" ? "Revisor" : "Swarm"} {lane.letter} · {lane.name}</div>;
	}
	const card = index.cards.get(id) as GoalPlanCard | undefined;
	const back = index.returns.get(id);
	const state = card?.state ?? (kind === "goal" ? snapshot.phase : snapshot.finalize);
	const icon = kind === "goal" ? "goal" : kind === "final" ? "fork" : kind === "human" ? (snapshot.finalize === "ready" ? "ok" : "lock") : emblem(card!);
	const agents = index.agents.get(id);
	const stacked = (kind === "human" || kind === "goal") && box.cx > box.cy;
	const style = { "--cx": `${box.cx}px`, "--cy": `${box.cy}px` } as React.CSSProperties;
	return <button id={`card-${id}`} className={`card ${kind} ${toneClass(box.tone)} nodrag nopan`} style={style} data-card={id} data-kind={kind} data-state={state}
		data-frame={scene.frame} data-stacked={stacked} data-hot={index.hot.has(id)} data-return={back?.state} data-round={card?.round} data-starts={card?.starts} data-kept={card?.kept}
		data-front={card?.front} data-active={agents?.filter(a => a.state === "active").length} data-total={agents?.length} onClick={() => inspect(id)}>
		<span className="emblem"><Icon name={icon} size={kind === "goal" ? 34 : kind === "human" ? 24 : kind === "stage" ? 24 : 26} /></span>
		<span className="words"><Words box={box} scene={scene} /></span>
	</button>;
}
const nodeTypes = { card: Card };

function Wires({ wires, frame }: { wires: Wire[]; frame: string }) {
	return <svg className="wires" data-frame={frame} aria-hidden="true">
		{wires.map(w => <g key={w.id} className={`wire ${w.kind} ${toneClass(w.tone)}`} data-edge={w.kind} data-id={w.id} data-from={w.from} data-to={w.to}
			data-active={w.active} data-dashed={w.dashed}>
			<path className="glow" d={w.d} /><path className="line" d={w.d} />
			{(w.active || w.dashed) && w.kind !== "deliver" && <path className="bead" d={w.d} />}
		</g>)}
		{/* Bridges, arrows and joints sit above every line, including the ones they cross. */}
		{wires.map(w => <g key={w.id} className={`wire ${w.kind} ${toneClass(w.tone)}`} data-active={w.active} data-dashed={w.dashed}>
			{w.hops.map(d => <React.Fragment key={d}><path className="gap" d={d} /><path className="line" d={d} /></React.Fragment>)}
			{w.arrows.map(d => <path key={d} className="arrow" d={d} />)}
			{w.dots.map(({ x, y }) => <circle key={`${x}:${y}`} className="joint" cx={x} cy={y} r={4.5} />)}
			{w.label && (w.label.pill ? <g className="pill"><rect x={w.label.x - 13} y={w.label.y - 9} width={26} height={18} rx={9} /><text x={w.label.x} y={w.label.y + 4}>{w.label.text}</text></g>
				: <text className={w.kind === "deliver" ? "end" : undefined} x={w.label.x} y={w.label.y}>{w.label.text}</text>)}
		</g>)}
	</svg>;
}

function Decision({ notice, back, name }: { notice: GoalNotice; back?: GoalReturnEdge; name?: string }) {
	const text = decisionText(notice);
	return <div className="decision" data-reason={notice.reason} data-action={notice.next} data-return={back?.state} data-judge={notice.judge}>
		<span className="verdict-icon"><Icon name={text.judge ? "judge" : back ? "back" : "warn"} size={26} /></span>
		<div className="verdict">
			<strong>{name ?? "Revisão final"}{back && ` · R${back.round} · ${returns[back.state]}`}</strong>
			<span>{text.judge && <b>{text.judge} · </b>}{text.reason}</span>
			<span><b>Próximo · </b>{text.action}</span>
		</div>
	</div>;
}

function Summary({ scene, focus, close }: { scene: Scene; focus?: string; close: () => void }) {
	const { snapshot, layout: { index } } = scene;
	const { issues, spawns, notice } = snapshot.summary;
	const card = focus ? index.cards.get(focus) : undefined;
	const chosen = card?.kind === "plan" ? card : undefined;
	const nameOf = (id?: string) => { const c = id ? index.cards.get(id) : undefined; return c?.kind === "plan" ? titleOf(c) : undefined; };
	const agents = chosen && index.agents.get(chosen.id);
	const lane = chosen && index.laneOf.get(chosen.id);
	const later = chosen && index.dependencies.filter(e => e.from === chosen.id).map(e => nameOf(e.to));
	const before = chosen && index.dependencies.filter(e => e.to === chosen.id).map(e => nameOf(e.from));
	const omitted = spawns.overflow.reduce((sum, item) => sum + item.counts.total, 0);
	return <section id="summary" className="summary" role="dialog" aria-label="Detalhes do Swarm">
		<div className="row"><strong>{chosen ? titleOf(chosen) : "Resumo do Swarm"}</strong><button autoFocus onClick={close} aria-label="Fechar detalhes"><Icon name="stop" /></button></div>
		{chosen && <section className="reading" data-detail={chosen.id}>
			<p>{lane!.name} · {stages[chosen.stage]} · {stageText(chosen)}</p>
			{lane?.front.label && lane.front.iids?.length ? <p>Issues: {lane.front.iids.map(n => `#${n}`).join(", ")}</p> : null}
			<p>Rodada {chosen.round} · {countText(chosen.starts, "início")}{chosen.criteria && ` · ${criteriaText(chosen)}`}</p>
			{chosen.covers && <p>Áreas: {chosen.covers.map(a => areaNames[a]).join(", ")}</p>}
			{!!before?.length && <p>Depende de: {before.join(", ")}</p>}
			{!!later?.length && <p>Libera: {later.join(", ")}</p>}
			{agents ? <ul>{agents.map(a => <li key={a.id} data-state={a.state} style={{ marginLeft: ((a.generation ?? 1) - 1) * 14 }}>
				{a.name ?? "Agente"} <small>{spawnStates[a.state]}{a.attempt && ` · R${a.attempt.round}`}{a.superseded && " · rodada anterior"}</small></li>)}</ul>
				: <p>Nenhum agente começou esta etapa.</p>}
		</section>}
		<h3>Revisão final · {finalText(snapshot)}</h3>
		{showsIssueSummary(snapshot) && <p>Issues: {countText(issues.admitted, "admitida")} · {issues.verifyOnly} só para verificação
			{issues.held !== undefined && ` · ${countText(issues.held, "retida")}`}{issues.existing !== undefined && ` · ${issues.existing} em andamento`}</p>}
		<p>Agentes: {countText(spawns.active, "ativo")} · {spawns.queued} na fila · {countText(spawns.total, "observado")}{omitted > 0 && ` · ${omitted} sem detalhe`}</p>
		{spawns.coverage === "partial" && <p>Observação parcial{spawns.unlinked > 0 && ` · ${spawns.unlinked} sem vínculo confirmado`}</p>}
		{spawns.stopUnconfirmed > 0 && <p>Parada não confirmada: {spawns.stopUnconfirmed}</p>}
		{capacityLabels(snapshot.capacity).map(text => <p key={text}>{text}</p>)}
		{notice && ![...index.returns.values()].some(back => sameNotice(notice, back.notice)) && <Decision notice={notice} name={nameOf(notice.card)} />}
		{[...index.returns.values()].map(back => <Decision key={back.to} notice={back.notice} back={back} name={nameOf(back.to)} />)}
		{snapshot.resolvedReturns?.length ? <section aria-label="Histórico de decisões">
			<h3>Histórico de decisões</h3>
			{snapshot.resolvedReturns.map(record => <p key={record.card}>{nameOf(record.card)} · {resolvedReturnText(record)}</p>)}
		</section> : null}
		<small>Setas: etapas e frentes · Enter: detalhes · Esc: fechar</small>
	</section>;
}

/** The real width of a stage title, in the font of the stylesheet. */
const pen = document.createElement("canvas").getContext("2d")!;
pen.font = `680 15px ${getComputedStyle(document.documentElement).getPropertyValue("--sans")}`;
const measure = (text: string) => pen.measureText(text).width;

/**
 * The largest scale that shows the whole flow. Every front side by side comes
 * first; then as many as fit in each band; then the smallest scale that is
 * comfortable to read, scrolling down.
 */
function compose(snapshot: GoalSnapshotV1, { width, height }: ViewerState["pane"]): Scene {
	const index = indexGoal(snapshot);
	const frame = `${snapshot.seq}/${width}/${height}`;
	// Leave room for a decision without moving the map when one arrives.
	const available = height - Math.min(height * .16, width >= 900 ? 84 : 112);
	let wrapped: Scene | undefined, scroll: Scene | undefined;
	for (const zoom of [1.3, 1.2, 1.1, 1, .92, .84, .8]) {
		const layout = layoutGoal(snapshot, { width: width / zoom, height: available / zoom, measure }, index);
		const scene = { frame, snapshot, zoom, layout };
		if (zoom === .84) scroll = scene;
		if (layout.width * zoom > width + 1 || layout.quiet * zoom > available) continue;
		if (layout.bands <= 1 && zoom > .8) return scene;
		if (zoom <= 1) wrapped ??= scene;
	}
	return wrapped ?? scroll!;
}

function useScene(state: ViewerState, dispatch: Dispatch) {
	const [session] = React.useState(() => new AbortController());
	const [subscribed, setSubscribed] = React.useState(false);
	const good = React.useRef<Scene | undefined>(undefined);
	React.useEffect(() => {
		const abort = () => session.abort();
		window.addEventListener("pagehide", abort, { once: true });
		subscribe(dispatch, session.signal, () => setSubscribed(true)).catch(() => dispatch({ type: "disconnect" }));
		return () => { window.removeEventListener("pagehide", abort); abort(); };
	}, [dispatch, session]);
	React.useEffect(() => {
		if (state.feed !== "live" || !state.snapshot) return;
		// Replaying the last real frame after F5 must not restart its lease.
		const age = Math.max(0, Date.now() - state.snapshot.updatedAt);
		const timer = setTimeout(() => dispatch({ type: "delayed" }), Math.max(0, 20_000 - age));
		return () => clearTimeout(timer);
	}, [state.feed, state.snapshot, dispatch]);
	const { snapshot, pane } = state;
	const { scene, failed } = React.useMemo(() => {
		if (!snapshot || !pane.width) return { scene: undefined, failed: false };
		try {
			return { scene: good.current = compose(snapshot, pane), failed: false };
		} catch {
			// Keep the last drawing instead of an empty panel.
			return { scene: good.current, failed: true };
		}
	}, [snapshot, pane]);
	return { scene, failed, subscribed };
}

function Viewer() {
	const [state, dispatch] = React.useReducer(reduceViewer, initialViewer);
	const { scene, failed, subscribed } = useScene(state, dispatch);
	const [summary, showSummary] = React.useState(false);
	const board = React.useRef<HTMLDivElement>(null);
	const { focus, pane } = state;
	const snapshot = scene?.snapshot, layout = scene?.layout, index = layout?.index;
	const inspect = React.useCallback((id: string) => {
		dispatch({ type: "focus", id });
		showSummary(true);
	}, []);
	const nodes = React.useMemo<FlowNode[]>(() => scene ? scene.layout.nodes.map(box => ({
		id: box.id, type: "card", data: { box, scene, inspect }, position: { x: box.x, y: box.y },
		width: box.width, height: box.height, measured: { width: box.width, height: box.height },
	})) : [], [scene, inspect]);
	React.useLayoutEffect(() => {
		const observer = new ResizeObserver(([entry]) => {
			const { width, height } = entry!.contentRect;
			dispatch({ type: "resize", width: Math.floor(width), height: Math.floor(height) });
		});
		observer.observe(board.current!);
		return () => observer.disconnect();
	}, []);
	const viewport = state.viewport ?? { x: 0, y: 0, zoom: scene?.zoom ?? 1 };
	const { x, zoom } = viewport;
	const steps = layout?.nodes.filter(n => n.kind !== "lane" && n.kind !== "human") ?? [];
	// The details cover the lower half; lift the map while they hide the chosen stage.
	const chosen = summary ? steps.find(b => b.id === focus) : undefined;
	const lift = chosen ? Math.max(0, (chosen.y + chosen.height) * zoom + viewport.y - pane.height * .46 + 12) : 0;
	const y = viewport.y - lift;
	const contentHeight = (layout?.height ?? 0) * zoom;
	const scrollRatio = contentHeight > pane.height + 1 ? pane.height / contentHeight : 1;
	const spawns = snapshot?.summary.spawns;
	const alert = snapshot?.summary.notice;
	const back = alert ? [...index?.returns.values() ?? []].find(edge => sameNotice(alert, edge.notice)) : [...index?.returns.values() ?? []].find(awaitsDecision);
	const notice = alert ?? back?.notice;
	const about = notice?.card ? index?.cards.get(back?.to ?? notice.card) : undefined;
	const feed = presentedFeed(state, snapshot, failed);
	const status = feed === "disconnected" ? "Sem atualização" : feed === "delayed" ? "Aguardando dados"
		: feed === "layout-error" ? "Falha no desenho" : !snapshot ? "Iniciando"
		: snapshot.finalize === "ready" ? (snapshot.summary.goal === "review-mr" ? "Revisão concluída" : "Pronto para integrar") : phases[snapshot.phase];
	const warning = feed === "disconnected"
		? `Conexão interrompida. ${subscribed ? "Se a recuperação automática não funcionar, feche este painel" : "Feche este painel"} e use GitLab: Reabrir fluxo do Swarm na paleta da CLI ativa.`
		: feed === "delayed" ? "A CLI demorou a atualizar. O painel retomará assim que receber novos dados."
		: feed === "layout-error" ? "Não foi possível organizar o gráfico. Redimensione o painel ou aguarde a próxima atualização." : undefined;
	const jump = (id?: string) => id && document.getElementById(`card-${id}`)?.focus({ preventScroll: true });
	function onFocus(event: React.FocusEvent) {
		const id = (event.target as HTMLElement).closest<HTMLElement>("[data-card]")?.dataset.card;
		const box = steps.find(b => b.id === id);
		if (!box) return;
		dispatch({ type: "focus", id: box.id });
		const left = box.x * zoom + x, top = box.y * zoom + y;
		const dx = Math.min(pane.width - left - box.width * zoom - 12, 0) || Math.max(12 - left, 0);
		const dy = summary ? 0 : Math.min(pane.height - top - box.height * zoom - 12, 0) || Math.max(12 - top, 0);
		if (dy || (dx && contentHeight > pane.height)) dispatch({ type: "viewport", viewport: { x: x + dx, y: y + dy, zoom } });
	}
	function front(step: number) {
		const lanes = index?.lanes;
		if (!lanes?.length) return;
		const i = lanes.findIndex(l => l.stages.some(s => s.id === focus));
		jump(lanes[i < 0 ? (step > 0 ? 0 : lanes.length - 1) : (lanes.length + i + step) % lanes.length]!.stages[0]!.id);
	}
	function closeSummary() {
		showSummary(false);
		document.getElementById("details-button")?.focus({ preventScroll: true });
	}
	// Tern can focus the browser before any element within the document has focus.
	React.useEffect(() => {
		window.addEventListener("keydown", onKeyDown);
		return () => window.removeEventListener("keydown", onKeyDown);
	});
	function onKeyDown(event: KeyboardEvent) {
		if (event.key === "Escape" && summary) { closeSummary(); return; }
		if (!scene || summary || event.ctrlKey || event.altKey || event.metaKey) return;
		const i = steps.findIndex(b => b.id === focus);
		switch (event.key) {
			case "ArrowUp": jump(steps[Math.max(0, i - 1)]?.id); break;
			case "ArrowDown": jump(steps[Math.min(steps.length - 1, i + 1)]?.id); break;
			case "ArrowLeft": front(-1); break;
			case "ArrowRight": front(1); break;
			case "Home": jump("goal"); break;
			case "End": jump("finalizer"); break;
			case "i": showSummary(true); break;
			default: return;
		}
		event.preventDefault();
	}
	function scale(step: number) {
		const next = Math.max(.5, Math.min(1.6, zoom + step));
		const cx = pane.width / 2, cy = pane.height / 2;
		dispatch({ type: "viewport", viewport: { x: cx - (cx - x) * next / zoom, y: cy - (cy - y) * next / zoom, zoom: next } });
	}
	return <main id="viewer" data-feed={feed} data-subscribed={subscribed} data-seq={snapshot?.seq} data-phase={snapshot?.phase}
		data-terminal={snapshot?.terminal} data-finalize={snapshot?.finalize} data-focus={focus}
		data-motion={feed === "live" && isMoving(state)} data-active={spawns?.active} data-total={spawns?.total} data-queued={spawns?.queued}
		data-coverage={spawns?.coverage} data-unlinked={spawns?.unlinked} data-stop-unconfirmed={spawns?.stopUnconfirmed}>
		<header>
			<div className="mast"><span className="brand"><Icon name="flow" size={26} />Swarm</span>
				<span className="phase" role="status">{warning ? <Icon name="warn" /> : snapshot?.finalize === "ready" ? <Icon name="ok" />
					: snapshot?.phase === "running" ? <i /> : <Icon name={snapshot?.terminal ? "stop" : "idle"} />}{status}</span>
				{!!snapshot?.fronts.length && <span className="front-count">{goalText(snapshot).detail}</span>}
			</div>
			{spawns && <div className="metrics"><b>Agentes</b><span>{countText(spawns.active, "ativo")}</span><span>{spawns.queued} na fila</span><span>{countText(spawns.total, "observado")}</span></div>}
		</header>
		<div id="flow" ref={board} onFocus={onFocus} data-zoom={zoom} data-pan-x={x} data-pan-y={y}>
			{layout ? <ReactFlow nodes={nodes} edges={[]} nodeTypes={nodeTypes} colorMode="dark" aria-label="Fluxo do objetivo"
				viewport={{ x, y, zoom }} onViewportChange={next => {
					if (next.x !== x || next.y !== y || next.zoom !== zoom) dispatch({ type: "viewport", viewport: { ...next, y: next.y + lift } });
				}}
				minZoom={.5} maxZoom={1.6} panOnScroll panOnDrag zoomOnScroll={false} zoomOnDoubleClick={false}
				nodesDraggable={false} nodesConnectable={false} edgesReconnectable={false} elementsSelectable={false}
				nodesFocusable={false} edgesFocusable={false} disableKeyboardA11y autoPanOnNodeFocus={false}
				deleteKeyCode={null} panActivationKeyCode={null} selectionKeyCode={null} proOptions={{ hideAttribution: true }}>
				<ViewportPortal><Wires wires={layout.wires} frame={scene!.frame} /></ViewportPortal>
			</ReactFlow>
				: <div className="empty" role="status"><Icon name="flow" size={36} />
					<strong>{warning ? status : "Aguardando o orquestrador"}</strong>
					<span>{warning ?? "O fluxo aparecerá aqui quando a CLI iniciar."}</span></div>}
			{scrollRatio < 1 && <span aria-hidden="true" className="scroll-position" style={{
				height: `${scrollRatio * 100}%`, top: `${Math.max(0, Math.min(1 - scrollRatio, -y / contentHeight)) * 100}%`,
			}} />}
		</div>
		{scene && <footer>
			<div className="notes">
				{warning && (!summary || feed === "disconnected") && <div className="warning" role="status">{warning}</div>}
				{summary ? <Summary scene={scene} focus={focus} close={closeSummary} /> : <>
				{spawns && (spawns.coverage === "partial" || spawns.stopUnconfirmed > 0) && <div className="partial">
					{spawns.coverage === "partial" && <span>Observação parcial{spawns.unlinked > 0 && ` · ${spawns.unlinked} sem vínculo confirmado`}</span>}
					{spawns.stopUnconfirmed > 0 && <span>Parada não confirmada: {spawns.stopUnconfirmed}</span>}</div>}
				{notice && <Decision notice={notice} back={back} name={about?.kind === "plan" ? titleOf(about) : undefined} />}
				</>}
			</div>
			<nav aria-label="Navegação do fluxo">
				<button id="details-button" aria-expanded={summary} aria-controls="summary" onClick={() => showSummary(!summary)}><Icon name="list" />Detalhes</button>
				<div className="buttons"><button aria-label="Frente anterior" onClick={() => front(-1)}><Icon name="prev" /></button>
					<button aria-label="Próxima frente" onClick={() => front(1)}><Icon name="next" /></button></div>
				<div className="buttons"><button aria-label="Diminuir zoom" onClick={() => scale(-0.1)}><Icon name="minus" /></button>
					<button aria-label="Mostrar o fluxo inteiro" onClick={() => dispatch({ type: "viewport" })}>{Math.round(zoom * 100)}%</button>
					<button aria-label="Aumentar zoom" onClick={() => scale(0.1)}><Icon name="plus" /></button></div>
			</nav>
		</footer>}
	</main>;
}

createRoot(document.getElementById("root")!).render(<Viewer />);
