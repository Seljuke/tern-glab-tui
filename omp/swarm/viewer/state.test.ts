import { expect, test } from "bun:test";
import { GOAL_SNAPSHOT_MAX_BYTES, type GoalSnapshotV1 } from "../logic/goal_snapshot";
import {
	capacityLabels, consumeFrames, countText, criteriaText, decisionText, goalText, initialViewer,
	isMoving, presentedFeed, reduceViewer, resolvedReturnText, sameNotice, showsIssueSummary, stageText, type ViewerEvent,
} from "./state";

const frame: GoalSnapshotV1 = {
	v: 1, seq: 10, updatedAt: 1700000000000, revision: 1, phase: "running", terminal: false, finalize: "pending",
	summary: {
		goal: "deliver-issue", issues: { admitted: 1, verifyOnly: 0 },
		spawns: { total: 1, active: 1, queued: 0, stopUnconfirmed: 0, unlinked: 0, coverage: "complete", overflow: [] },
	},
	fronts: [{ id: "f1", kind: "implementation", issues: 1 }],
	cards: [
		{ kind: "plan", id: "p1", front: "f1", stage: "implement", round: 1, starts: 1, state: "active" },
		{ kind: "spawn", id: "s1", front: "f1", generation: 1, state: "active" },
	],
	edges: [{ kind: "child", from: "p1", to: "s1" }],
};
const end = { ...frame, seq: 11, phase: "ended", terminal: true, finalize: "ready" } as const;
const line = (value: unknown) => JSON.stringify(value) + "\n";
const encoder = new TextEncoder();

async function receive(...parts: string[]) {
	const stream = new ReadableStream<Uint8Array>({
		start(controller) {
			for (const part of parts) controller.enqueue(encoder.encode(part));
			controller.close();
		},
	});
	const events: ViewerEvent[] = [];
	await consumeFrames(stream, event => events.push(event));
	return { events, state: events.reduce(reduceViewer, initialViewer) };
}

test("keeps_terminal_copy_without_reconnect", async () => {
	const raw = line(end);
	const { events, state } = await receive(line(frame) + raw.slice(0, 18), raw.slice(18), line({ ...frame, seq: 99 }));
	expect(events.at(-1)?.type).toBe("terminal");
	expect(state.feed).toBe("terminal");
	expect(state.snapshot).toEqual(end);
	const closed = reduceViewer(state, { type: "disconnect" });
	expect(reduceViewer(closed, { type: "snapshot", snapshot: { ...frame, seq: 12 } }).snapshot).toEqual(end);
	expect(isMoving(closed)).toBe(false);
	expect(reduceViewer(closed, { type: "focus", id: "p1" }).focus).toBe("p1");
});

test("a delayed projection freezes the last good graph until a newer live frame, unlike transport or geometry loss", () => {
	const live = reduceViewer(initialViewer, { type: "snapshot", snapshot: frame });
	const stalled = reduceViewer(live, { type: "delayed" });
	expect(presentedFeed(stalled, frame, false)).toBe("delayed");
	expect(stalled.snapshot).toBe(frame);
	expect(isMoving(stalled)).toBe(false);
	expect(reduceViewer(stalled, { type: "snapshot", snapshot: frame })).toBe(stalled);
	const paused = reduceViewer(stalled, { type: "snapshot", snapshot: { ...frame, phase: "planning", seq: 11 } });
	expect(paused.feed).toBe("live");
	expect(isMoving(paused)).toBe(false);
	const resumed = reduceViewer(paused, { type: "snapshot", snapshot: { ...frame, seq: 12 } });
	expect(isMoving(resumed)).toBe(true);
	expect(presentedFeed(resumed, frame, true)).toBe("layout-error");
	const ended = reduceViewer(resumed, { type: "disconnect" });
	expect(reduceViewer(ended, { type: "delayed" })).toBe(ended);
	expect(presentedFeed(ended, frame, true)).toBe("disconnected");
});

test("a missing final line freezes the last good observation, not an inferred verdict", async () => {
	const { state } = await receive(line(frame), JSON.stringify(end));
	expect(state.feed).toBe("disconnected");
	expect(state.snapshot).toEqual(frame);
	expect(isMoving(state)).toBe(false);
	expect(reduceViewer(state, { type: "terminal", snapshot: end }).snapshot).toEqual(frame);
});

test("transport keepalives before the first projection do not fabricate activity or obscure EOF", async () => {
	expect((await receive("\n\n", "\n")).events).toEqual([{ type: "disconnect" }]);
	expect((await receive("\n", "\n" + line(frame))).events).toEqual([
		{ type: "snapshot", snapshot: frame }, { type: "disconnect" },
	]);
});

test("a late, duplicate, oversized, empty or untrusted frame closes the channel before any subsequent verdict", async () => {
	for (const invalid of [line({ ...frame, seq: 9 }), line(frame), "\n", line({ ...end, extra: true }), " ".repeat(GOAL_SNAPSHOT_MAX_BYTES) + line(end)]) {
		const { state } = await receive(line(frame) + invalid, line(end));
		expect(state.feed).toBe("disconnected");
		expect(state.snapshot).toEqual(frame);
	}
});

test("coalesces full events and accepts a split frame exactly at the byte limit", async () => {
	const padded = JSON.stringify(frame).padEnd(GOAL_SNAPSHOT_MAX_BYTES);
	const { events, state } = await receive(padded.slice(0, 500), padded.slice(500), "\n" + line({ ...frame, seq: 11 }) + line({ ...frame, seq: 12 }));
	expect(events.filter(e => e.type === "snapshot")).toHaveLength(1);
	expect(state.snapshot?.seq).toBe(12);
});

test("resize and incoming observations preserve zoom, pan and keyboard focus, until the user asks for the whole flow", () => {
	const viewport = { x: -30, y: -200, zoom: 1.25 };
	const events: ViewerEvent[] = [
		{ type: "snapshot", snapshot: frame }, { type: "focus", id: "p1" }, { type: "viewport", viewport }, { type: "resize", width: 342, height: 650 },
		{ type: "snapshot", snapshot: { ...frame, seq: 11 } }, { type: "snapshot", snapshot: frame },
	];
	const state = events.reduce(reduceViewer, initialViewer);
	expect(state.viewport).toEqual(viewport);
	expect(state.focus).toBe("p1");
	expect(state.pane).toEqual({ width: 342, height: 650 });
	expect(reduceViewer(state, { type: "viewport" }).viewport).toBeUndefined();
	expect(state.snapshot?.seq).toBe(11);
	expect(isMoving(state)).toBe(true);
	for (const phase of ["cancelled", "planning"] as const) {
		expect(isMoving(reduceViewer(state, { type: "snapshot", snapshot: { ...frame, phase, seq: 12 } }))).toBe(false);
	}
});

test("a live idle plan is still; only actual starts or a result waiting for a decision enable motion", () => {
	const plan = { kind: "plan", id: "p1", front: "f1", stage: "implement", starts: 0, round: 1, state: "pending" } as const;
	const quiet: GoalSnapshotV1 = {
		...frame, cards: [plan], edges: [], summary: { ...frame.summary, spawns: { ...frame.summary.spawns, total: 0, active: 0 } },
	};
	const back = { kind: "return", from: "p1", to: "p1", state: "requested", round: 2,
		notice: { card: "p1", judge: "rejected", next: "decide", reason: "incomplete" } } as const;
	const waiting: GoalSnapshotV1 = { ...quiet, edges: [back], cards: [{ ...plan, starts: 1, state: "deciding" }] };
	const moving = (snapshot: GoalSnapshotV1) => isMoving(reduceViewer(initialViewer, { type: "snapshot", snapshot }));
	expect(moving(quiet)).toBe(false);
	expect(moving(waiting)).toBe(true);
	expect(moving({ ...waiting, edges: [{ ...back, state: "accepted" }] })).toBe(false);
	expect(moving({ ...waiting, edges: [{ ...back, state: "started" }] })).toBe(false);
	expect(moving({ ...waiting, phase: "cancelled" })).toBe(false);
	expect(moving({ ...waiting, phase: "ended", terminal: true })).toBe(false);
	expect(moving({ ...quiet, cards: [plan, { kind: "spawn", id: "s9", state: "active", superseded: true }] })).toBe(false);
	expect(moving(frame)).toBe(true);
});

test("a terminal transport does not leave an old scene live", () => {
	const live = reduceViewer(initialViewer, { type: "snapshot", snapshot: frame });
	const terminal = reduceViewer(live, { type: "terminal", snapshot: end });
	expect(presentedFeed(terminal, frame, true)).toBe("layout-error");
	expect(presentedFeed(terminal, end, false)).toBe("terminal");
	expect(isMoving(terminal)).toBe(false);
});

test("a standalone chat titles the goal Swarm and omits issue totals", () => {
	const standalone: GoalSnapshotV1 = {
		...frame,
		summary: { ...frame.summary, goal: "standalone", issues: { admitted: 0, verifyOnly: 0 } },
		fronts: [{ id: "f1", kind: "implementation", issues: 0 }],
	};
	const review: GoalSnapshotV1 = {
		...standalone,
		summary: { ...standalone.summary, goal: "review-mr", iid: 101 },
		fronts: [{ id: "f1", kind: "review", issues: 0 }],
	};
	expect(goalText(standalone)).toEqual({ title: "Swarm", detail: "1 swarm" });
	expect(goalText({ ...standalone, fronts: [] })).toEqual({ title: "Swarm", detail: "Montando o plano" });
	expect(showsIssueSummary(standalone)).toBe(false);
	expect(goalText(frame)).toEqual({ title: "Entregar a issue", detail: "1 swarm" });
	expect(showsIssueSummary(frame)).toBe(true);
	expect(goalText(review)).toEqual({ title: "Revisar o MR !101", detail: "1 revisor" });
	expect(showsIssueSummary(review)).toBe(false);
});

test("counts agree in the metrics and criterion progress", () => {
	expect(countText(1, "ativo")).toBe("1 ativo");
	expect(countText(0, "ativo")).toBe("0 ativos");
	expect(countText(1, "observado")).toBe("1 observado");
	expect(countText(2, "revisor", "revisores")).toBe("2 revisores");
	expect(criteriaText({ criteria: { verified: 1, total: 1 } })).toBe("1/1 critério confirmado");
	expect(criteriaText({ criteria: { verified: 1, total: 2 } })).toBe("1/2 critérios confirmados");
	expect(criteriaText({ criteria: { verified: 1, total: 2 }, covers: ["tests", "errors"] })).toBe("1/2 áreas analisadas");
	expect(criteriaText({})).toBeUndefined();
});

test("a stage says where it stands, and a second round is never hidden", () => {
	const stage = { round: 1, starts: 1, state: "pending" } as const;
	const words = ([
		{ ...stage, starts: 0 }, { ...stage, state: "active" }, { ...stage, state: "active", round: 2 }, { ...stage, state: "checking" }, { ...stage, state: "deciding" },
		{ ...stage, round: 2 }, { ...stage, state: "accepted" }, { ...stage, state: "accepted", round: 2 }, { ...stage, state: "accepted", round: 2, kept: true },
	] as const).map(stageText);
	expect(words).toEqual(["Pendente", "Em curso", "Rodada 2", "Em avaliação", "Aguarda decisão", "Rodada 2", "Concluído", "Aprovado na R2", "Aceito com ressalva"]);
});

test("the judge is named only for its own opinion, with what is missing in plain Portuguese", () => {
	const plain = { card: "p1", reason: "criteria-unmet", next: "decide" } as const;
	const opinion = { card: "p1", reason: "gap", next: "decide", judge: "rejected", areas: ["security", "tests"] } as const;
	expect(decisionText(plain)).toEqual({ judge: undefined, reason: "Critério não confirmado pelo agente", action: "O orquestrador decide: refazer ou aceitar" });
	expect(decisionText(opinion)).toEqual({ judge: "Parecer do juiz", reason: "Análise incompleta: Segurança, Testes", action: "O orquestrador decide: refazer ou aceitar" });
	expect(decisionText({ reason: "open-points", next: "settle" }).judge).toBeUndefined();
	expect(sameNotice(plain, { ...plain, judge: "rejected" })).toBe(false);
	expect(sameNotice(opinion, { ...opinion, areas: ["security"] })).toBe(false);
	expect(resolvedReturnText({ card: "p2", round: 1, ordinal: 1, reason: "unsupported", judge: "rejected" })).toBe("R1 · Conclusão sem justificativa · refeita");
	expect(resolvedReturnText({ card: "p2", round: 2, ordinal: 1, reason: "no-change", kept: true })).toBe("R2 · A branch não mudou · aceita pelo orquestrador");
});

test("never guesses capacity; zero has opposite meanings for nesting and per-session concurrency", () => {
	expect(capacityLabels(undefined)).toEqual([]);
	expect(capacityLabels({ concurrency: 0 }).join(" ")).toMatch(/sem limite.*por sessão/i);
	expect(capacityLabels({ depth: 0 }).join(" ")).toMatch(/desativad/i);
	expect(capacityLabels({ depth: "unbounded" }).join(" ")).toMatch(/sem limite/i);
	expect(capacityLabels({ concurrency: 64, depth: 3 }).join(" ")).toMatch(/64.*por sessão/);
});
