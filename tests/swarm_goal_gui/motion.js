() => {
	const viewer = document.querySelector("#viewer"), flow = document.querySelector("#flow");
	const clip = flow.getBoundingClientRect();
	const traces = {}, halos = {}, failures = [];
	for (const g of flow.querySelectorAll("g[data-edge]")) {
		const { id, edge, active, dashed } = g.dataset;
		const path = g.querySelector("path.line"), bead = g.querySelector("path.bead");
		if (!bead) continue;
		const style = getComputedStyle(bead);
		if (style.display === "none" || style.animationName === "none") continue;
		const amber = edge === "return";
		if ((active !== "true" && dashed !== "true") || path.getAttribute("d") !== bead.getAttribute("d")
			|| style.visibility !== "visible" || +style.opacity < .25 || style.animationIterationCount !== "infinite"
			|| style.animationTimingFunction !== "linear" || style.strokeLinecap !== "round" || style.strokeDasharray === "none"
			|| parseFloat(style.strokeWidth) < 2 || style.animationPlayState !== "running") failures.push(`inactive bead ${id}`);
		const length = path.getTotalLength(), matrix = path.getScreenCTM(), points = [];
		for (let i = 3; i < length - 3; i += 2) {
			const p = path.getPointAtLength(i).matrixTransform(matrix);
			if (p.x >= 2 && p.x < clip.right - 2 && p.y >= clip.top + 2 && p.y < clip.bottom - 2)
				points.push([Math.round(p.x), Math.round(p.y)]);
		}
		traces[id] = { points, amber, stroke: style.stroke, hue: style.color, offset: parseFloat(style.strokeDashoffset),
			duration: parseFloat(style.animationDuration), dash: style.strokeDasharray };
	}
	for (const emblem of flow.querySelectorAll('.card[data-hot="true"] .emblem')) {
		const style = getComputedStyle(emblem, "::after");
		if (style.animationName !== "none" && style.display !== "none")
			halos[emblem.closest(".card").dataset.card] = { opacity: +style.opacity, transform: style.transform };
	}
	return { traces, halos, failures, motion: viewer.dataset.motion, feed: viewer.dataset.feed,
		reduced: matchMedia("(prefers-reduced-motion: reduce)").matches, time: performance.now() };
}
