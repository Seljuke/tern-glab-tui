// Read-only isolated-world webcall. Return measurements and closed-vocabulary
// labels only, never page text, capabilities, addresses or the document tree.
() => {
	const viewer = document.querySelector("#viewer"), flow = document.querySelector("#flow");
	const viewport = flow?.querySelector(".react-flow__viewport");
	if (!viewer?.dataset.seq || !viewport) return null;
	const v = viewer.dataset, frame = flow.getBoundingClientRect();
	const transform = new DOMMatrixReadOnly(getComputedStyle(viewport).transform);
	const camera = [+flow.dataset.panX, +flow.dataset.panY, +flow.dataset.zoom];
	if ([transform.e, transform.f, transform.a].some((n, i) => Math.abs(n - camera[i]) > .1)) return null;
	const rect = el => el.getBoundingClientRect(), zoom = camera[2];
	const on = el => {
		const style = getComputedStyle(el);
		return style.display !== "none" && style.visibility === "visible" && +style.opacity > 0;
	};
	const visible = el => on(el) && rect(el).top >= 0 && rect(el).bottom <= innerHeight
		&& rect(el).left >= 0 && rect(el).right <= innerWidth;
	const failures = [], cards = {}, edges = {}, controls = {}, words = [];
	const boxes = [...flow.querySelectorAll("button[data-card]")];
	// React Flow commits its nodes separately from the viewport and the decision bar.
	const expected = `${v.seq}/${Math.floor(frame.width)}/${Math.floor(frame.height)}`;
	if (flow.querySelector("svg.wires")?.dataset.frame !== expected || !boxes.length
		|| boxes.some(el => el.dataset.frame !== expected || !el.closest(".react-flow__node")?.offsetWidth)) return null;
	/** The ink of a text, not the box it could fill. */
	const text = el => {
		const range = document.createRange();
		range.selectNodeContents(el);
		const r = range.getBoundingClientRect(), box = rect(el);
		return { left: r.left, top: r.top, right: Math.min(r.right, box.right), bottom: Math.min(r.bottom, box.bottom) };
	};
	for (const el of boxes) {
		const d = el.dataset, emblem = rect(el.querySelector(".emblem"));
		const [x, y] = [emblem.left + emblem.width / 2 - frame.left, emblem.top + emblem.height / 2 - frame.top];
		const agents = [...el.querySelectorAll("[data-agent]")];
		cards[d.card] = {
			// Center of the emblem in the drawing, whatever the pan and zoom.
			at: [Math.round((x - camera[0]) / zoom), Math.round((y - camera[1]) / zoom)], r: emblem.width / 2,
			shown: emblem.top >= frame.top && emblem.bottom <= frame.bottom && emblem.left >= 0 && emblem.right <= frame.right,
			kind: d.kind, state: d.state, round: d.round, starts: d.starts, back: d.return, kept: d.kept === "true", live: +(d.active ?? 0), total: +(d.total ?? 0),
			agents: agents.map(a => a.dataset.agent), indent: agents.map(a => Math.round(parseFloat(getComputedStyle(a).marginLeft) / 12)),
			more: +(/\d+/.exec(el.querySelector(".more")?.textContent ?? "")?.[0] ?? 0),
		};
		for (const line of el.querySelectorAll(".words > strong, .words > span:not(.agents), .agents > span")) words.push({ card: d.card, ...text(line) });
	}
	for (const el of flow.querySelectorAll("[data-lane]")) words.push({ card: el.dataset.lane, ...text(el) });
	for (const [i, a] of words.entries()) for (const b of words.slice(i + 1)) {
		if (a.card !== b.card && a.left < b.right - 1 && a.right > b.left + 1 && a.top < b.bottom - 1 && a.bottom > b.top + 1) failures.push(`words ${a.card}/${b.card}`);
	}
	let pulses = 0, samples = 0;
	for (const g of flow.querySelectorAll("g[data-edge]")) {
		const { id, active } = g.dataset, line = g.querySelector("path.line");
		if (!line || !on(line) || getComputedStyle(line).stroke === "none" || !(line.getTotalLength() > 0)) { failures.push(`path ${id}`); continue; }
		const length = line.getTotalLength(), matrix = line.getScreenCTM();
		for (let at = 0; at <= length; at += 5) {
			const p = line.getPointAtLength(at).matrixTransform(matrix);
			samples++;
			const over = words.find(w => p.x > w.left + 1 && p.x < w.right - 1 && p.y > w.top + 2 && p.y < w.bottom - 2);
			if (over) { failures.push(`line ${id} over words of ${over.card}`); break; }
		}
		// The drawing and the cards are two layers: they must agree on where a stage is.
		const { to } = g.dataset, target = cards[to];
		if (target && /^(start|dependency)$/.test(g.dataset.edge)) {
			const end = line.getPointAtLength(length);
			if (Math.abs(end.x - target.at[0]) > 1.5 || end.y > target.at[1]) failures.push(`line ${id} misses its stage`);
		}
		const bead = g.querySelector(".bead");
		if (bead && on(bead) && getComputedStyle(bead).animationName !== "none") pulses++;
		edges[id] = active === "true";
	}
	const nav = [...viewer.querySelectorAll("nav button")];
	for (const el of nav) {
		if (!visible(el) || !(el.innerText.trim() || el.getAttribute("aria-label"))) failures.push("nav");
	}
	for (const el of viewer.querySelectorAll("button")) {
		const r = rect(el.querySelector(".emblem") ?? el), key = el.id || el.getAttribute("aria-label");
		if (!el.disabled && key && on(el) && r.top >= 0 && r.bottom <= innerHeight && (!flow.contains(el) || (r.top >= frame.top && r.bottom <= frame.bottom))) {
			controls[key] = [r.left + r.width / 2, r.top + r.height / 2];
		}
	}
	const decision = viewer.querySelector(".notes > .decision"), summary = viewer.querySelector("#summary");
	if (decision && (!visible(decision) || decision.scrollWidth > decision.clientWidth + 1 || decision.scrollHeight > decision.clientHeight + 1)) failures.push("clipped decision");
	const reduced = matchMedia("(prefers-reduced-motion: reduce)").matches;
	if (pulses && (reduced || v.motion !== "true" || v.feed !== "live")) failures.push("unexpected motion");
	const clean = location.hash === "" && location.search === "" && location.hostname === "127.0.0.1"
		&& !/https?:|\/(?:tmp|var|home)\/|[a-f0-9]{32}|jsonl/i.test(viewer.innerText);
	const phase = viewer.querySelector(".phase")?.textContent, read = summary?.innerText ?? "";
	return { safe: clean, feed: v.feed, seq: +v.seq, phase: v.phase, terminal: v.terminal, finalize: v.finalize,
		focus: v.focus, motion: v.motion, reduced, pulses, samples, active: +v.active, queued: +v.queued, total: +v.total,
		coverage: v.coverage, unconfirmed: +v.stopUnconfirmed, lanes: flow.querySelectorAll("[data-lane]").length,
		width: innerWidth, height: innerHeight, origin: performance.timeOrigin, camera, cards, edges,
		controls, failures, summary: !!summary, summaryCapacity: /64/.test(read),
		history: /Histórico de decisões/.test(read) && /R1 · Fora da regra do projeto · refeita/.test(read),
		readyLabel: phase === "Pronto para integrar", lost: phase === "Sem atualização",
		judge: decision?.dataset.judge, action: decision?.dataset.action, reason: decision?.dataset.reason,
		back: decision?.dataset.return, verdict: !!decision && ["Parecer do juiz", "Próximo"].every(s => decision.innerText.includes(s)) };
}
