/** What a Swarm promises: workers deliver, the judge advises only the lead, the lead decides, and it always finishes. */
import { describe, expect, test } from "bun:test";
import * as fs from "fs";
import * as path from "path";
import type { JudgeRequest } from "./judge";
import {
	addDevRemote, analysis, bootSwarm, criteria, git, groupWorkflow, makeGroupRepo, makeReviewRepo, opinion, reads,
	reviewer, running, useJudge, withRoot, type Swarm,
} from "./test_harness";
import { reviewAreas } from "./types";

type Asked = JudgeRequest & { state: Record<string, unknown> };
type Finalized = {
	state: string; label?: string; reasons: string[]; open: { point: string; text: string }[];
	kept: { text: string; reason: string }[]; merge?: { kind: string; shared: string[]; order: string[] };
	changes?: { branch: string; files: string[] }[];
};
const result = async (swarm: Swarm, keep?: { point: string; reason: string }[]) => (await swarm.finalize(keep)).details as unknown as Finalized;
const expectDecisionNotice = (options: unknown) => {
	expect(options).toMatchObject({ attribution: "agent" });
	expect((options as { deliverAs?: string } | undefined)?.deliverAs).not.toBe("followUp");
};

describe("merge request review", () => {
	const withReview = (run: (ctx: { swarm: Swarm; repo: string; base: string; head: string }) => Promise<void>) => withRoot("review", async root => {
		const { repo, base, head } = makeReviewRepo(root);
		const swarm = bootSwarm(root, repo, { "swarm-launch": `mr:101:${base}:${head}` });
		await running(swarm, () => run({ swarm, repo, base, head }));
	});

	test("a reviewer that finds serious defects did its job; the review finishes with them", () => withReview(async ({ swarm }) => {
		const asked: Asked[] = [];
		useJudge(request => { asked.push(request as Asked); return opinion(request); });
		expect((await swarm.plan([reviewer("Audit", reviewAreas, { title: "Run every test and check the code flow", standard: "Every rule needs a test" })])).details.error).toBeUndefined();
		await swarm.review("Audit", [
			...analysis(reviewAreas.slice(1)),
			{ area: "behavior", conclusion: "finding", reasoning: "The retry loop never leaves when the remote answers with an empty page, so the job hangs. Stop on an empty page." },
		]);
		expect(swarm.messages).toEqual([]);
		expect(await result(swarm)).toMatchObject({ state: "ready", label: "Revisão concluída", open: [], kept: [] });
		// The judge gets the analysis alone: nothing the reviewer could be blamed for not running or not fixing.
		expect(asked).toHaveLength(1);
		expect(Object.keys(asked[0]!.state).sort()).toEqual(["analysis", "node"]);
		expect(Object.keys(asked[0]!.questions).sort()).toEqual([...reviewAreas].sort());
		expect(JSON.stringify(asked[0])).not.toMatch(/Run every test|needs a test/);
	}));

	test("the reviewer reads published code: no test runs, no fixes, and a checkout on another revision is normal", () => withReview(async ({ swarm, base, head }) => {
		await swarm.plan([reviewer("Audit", reviewAreas, { standard: "Reuse the shared validator" })]);
		const { task, outputSchema } = swarm.assignment("Audit", "Run the whole test suite");
		expect(task).toContain(`git diff ${base} ${head}`);
		expect(task).toContain(`git show ${head}:<path>`);
		expect(task).toMatch(/not yours: report what you find, never fix it/);
		expect(task).toMatch(/Do not run the project or its tests/);
		expect(task).toMatch(/other revision|another revision; that is normal/);
		expect(task).toContain("Project rule to check the code against: Reuse the shared validator");
		expect(outputSchema.required).toEqual(["summary", "analysis", "examined", "handoff"]);
		expect(await swarm.reserve("Audit")).toBeUndefined();
	}));

	test("a refused area goes to the lead only; the redo asks for that area alone and never quotes the judge", () => withReview(async ({ swarm }) => {
		useJudge(request => opinion(request, key => key === "security" ? "unsupported" : "ok"));
		await swarm.plan([reviewer("Audit")]);
		await swarm.review("Audit", analysis());
		expect(swarm.messages).toHaveLength(1);
		const [{ text, options }] = swarm.messages as [{ text: string; options: unknown }];
		expectDecisionNotice(options);
		expect(text).toContain("the worker was not told");
		expect(text).toMatch(/Audit \(round 1, agent:\/\/Audit\): the analysis is incomplete \(security: conclusion without support\)/);
		expect(await swarm.reserve("Audit")).toMatchObject({ block: true, reason: expect.stringContaining("swarm_decide") });
		expect((await result(swarm)).reasons).toEqual(["Audit: waiting for your swarm_decide"]);

		expect((await swarm.decide("Audit", "redo")).details).toMatchObject({ id: "Audit", round: 2, ready: ["Audit"] });
		const { task, outputSchema } = swarm.assignment("Audit", "Explain why the token check is enough");
		expect(task).not.toMatch(/judge|unsupported|without support|refused|round/i);
		expect(task).toContain("agent://Audit");
		expect(task).toContain("- security: ");
		expect(task).not.toContain("- contracts: ");
		expect(outputSchema.properties.analysis).toMatchObject({ minItems: 1, items: { properties: { area: { enum: ["security"] } } } });

		const asked: Asked[] = [];
		useJudge(request => { asked.push(request as Asked); return opinion(request); });
		await swarm.review("Audit", analysis(["security"]), []);
		expect(Object.keys(asked[0]!.questions)).toEqual(["security"]);
		expect(swarm.messages).toHaveLength(1);
		expect(await result(swarm)).toMatchObject({ state: "ready", label: "Revisão concluída" });
	}));

	test("an area nobody analysed is named without asking the judge about it", () => withReview(async ({ swarm }) => {
		const asked: string[] = [];
		useJudge(request => { asked.push(...Object.keys((request as Asked).questions)); return opinion(request as JudgeRequest); });
		await swarm.plan([reviewer("Audit")]);
		await swarm.review("Audit", [
			...analysis(reviewAreas.filter(a => a !== "tests" && a !== "callers")),
			...analysis(["callers"], "not-examined"),
		]);
		expect(asked).not.toContain("callers");
		expect(asked).not.toContain("tests");
		expect((await swarm.status()).decisions).toEqual([{
			id: "Audit", round: 1, source: "report", agent: "Audit", options: ["redo", "accept"],
			why: "the analysis is incomplete (callers: not analysed; tests: not analysed)",
		}]);
	}));

	test("the lead can overrule the judge, and the report says so", () => withReview(async ({ swarm }) => {
		useJudge(request => opinion(request, "gap"));
		await swarm.plan([reviewer("Audit")]);
		await swarm.review("Audit", analysis());
		expect((await swarm.decide("Audit", "accept")).details.error).toMatch(/say why/);
		expect((await swarm.decide("Audit", "accept", "I read the change myself; the analysis is right")).details).toMatchObject({ status: "accepted" });
		expect(await result(swarm)).toMatchObject({ state: "ready", kept: [{ text: "Audit", reason: "I read the change myself; the analysis is right" }] });
	}));

	test("a judge that never approves cannot stop the review from finishing", () => withReview(async ({ swarm }) => {
		useJudge(request => opinion(request, "gap"));
		await swarm.plan([reviewer("Audit")]);
		for (let round = 1; round <= 4; round++) {
			await swarm.review("Audit", analysis());
			const { decisions } = await swarm.status();
			expect(decisions).toMatchObject([{ round, options: round < 4 ? ["redo", "accept"] : ["accept"] }]);
			const { details } = await swarm.decide("Audit", "redo");
			if (round < 4) expect(details.error).toBeUndefined();
			else expect(details.error).toMatch(/already had 4 rounds/);
		}
		await swarm.decide("Audit", "accept", "checked by me");
		expect(await result(swarm)).toMatchObject({ state: "ready", label: "Revisão concluída" });
	}));

	test("an unreachable judge asks the lead instead of pausing the review", () => withReview(async ({ swarm }) => {
		let calls = 0;
		useJudge(() => { calls++; throw new Error("provider down"); });
		await swarm.plan([reviewer("Audit")]);
		await swarm.review("Audit", analysis());
		expect(calls).toBe(2);
		expect((await swarm.status()).decisions).toMatchObject([{ source: "judge", why: expect.stringContaining("could not be reached") }]);
		await swarm.decide("Audit", "accept", "read it myself");
		expect(await result(swarm)).toMatchObject({ state: "ready" });
	}));

	test("every area needs a reviewer, and an unread changed file is an open point the lead settles", () => withReview(async ({ swarm }) => {
		expect((await swarm.plan([reviewer("Audit", ["behavior", "callers"])])).details.error).toMatch(/nobody reviews contracts, errors/);
		await swarm.plan([reviewer("Logic", reviewAreas.slice(0, 4)), reviewer("Risk", reviewAreas.slice(4))]);
		await swarm.review("Logic", analysis(reviewAreas.slice(0, 4)), ["other"]);
		await swarm.review("Risk", analysis(reviewAreas.slice(4)), []);
		const first = await result(swarm);
		expect(first).toMatchObject({ state: "pending", reasons: [], open: [{ point: "P1", text: expect.stringContaining('"tracked"') }] });
		expect(await result(swarm)).toEqual(first);
		expect(await result(swarm, [{ point: "p1", reason: "generated file" }])).toMatchObject({
			state: "ready", label: "Revisão concluída", kept: [{ reason: "generated file" }],
		});
	}));

	test("reopening an accepted reviewer asks for all its areas again and keeps what it already read", () => withReview(async ({ swarm }) => {
		await swarm.plan([reviewer("Audit")]);
		await swarm.review("Audit", analysis(), []);
		expect(await result(swarm)).toMatchObject({ state: "pending", open: [{ point: "P1" }] });
		expect((await swarm.decide("Audit", "redo")).details).toMatchObject({ round: 2, ready: ["Audit"] });
		expect(swarm.assignment("Audit", "Read the file nobody read").outputSchema.properties.analysis).toMatchObject({ minItems: reviewAreas.length });
		await swarm.review("Audit", analysis(), ["tracked"]);
		expect(await result(swarm)).toMatchObject({ state: "ready", open: [], kept: [] });
	}));

	test("reviewers never write, and never block each other", () => withReview(async ({ swarm, repo }) => {
		await swarm.plan([reviewer("Logic", reviewAreas.slice(0, 4)), reviewer("Risk", reviewAreas.slice(4))]);
		await swarm.begin("Logic");
		await swarm.begin("Risk");
		const input = { path: path.join(repo, "tracked"), content: "candidate" };
		expect(swarm.toolCall("write", input, "Logic")).toMatchObject({ block: true });
		expect(swarm.toolCall("lsp", { action: "rename" }, "Logic")).toMatchObject({ block: true });
		expect(swarm.toolCall("read", { path: "tracked:1" }, "Logic")).toMatchObject({
			input: { path: path.join(repo, "tracked:1") },
		});
	}));

	test("the lead can size the change before planning, without reading the diff itself", () => withReview(async ({ swarm, base, head }) => {
		const bash = (command: string) => swarm.toolCall("bash", { command });
		expect(bash("glab mr view 101 --comments --repo https://gitlab.example/group/project")).toBeUndefined();
		for (const listing of [`git diff --stat ${base} ${head}`, `git diff --name-only ${base}...${head}`, `git log --oneline ${base}..${head}`]) {
			expect(bash(listing)).toBeUndefined();
		}
		expect(bash("git fetch upstream refs/merge-requests/101/head")).toBeUndefined();
		expect(bash(`git diff --stat ${base} ${head}`)).toBeUndefined();
		expect(bash(`git diff ${base} ${head}`)).toMatchObject({ block: true });
	}));
});

describe("issue delivery on isolated branches", () => {
	type Group = { swarm: Swarm; repo: string; one: string; two: string; dev: string };
	const withGroup = (run: (ctx: Group) => Promise<void>, flags: Record<string, unknown> = {}) => withRoot("delivery", async root => {
		const { repo, issue, dev } = makeGroupRepo(root);
		const swarm = bootSwarm(root, issue, { "swarm-issues": "7,8", "swarm-base": "upstream/dev", ...flags });
		await running(swarm, async () => {
			const { details } = await swarm.plan([...groupWorkflow(7, "issue/7"), ...groupWorkflow(8)]);
			expect(details.error).toBeUndefined();
			await run({ swarm, repo, dev, one: issue, two: details.worktrees!.find(w => w.issues.includes(8))!.dir });
		});
	});
	const deliver = async (swarm: Swarm, iid: number, dir: string, files: Record<string, string>) => {
		await swarm.finish(`Investigate${iid}`);
		await swarm.implement(`Implement${iid}`, dir, files);
		await swarm.finish(`Verify${iid}`);
	};

	test("branches with different commits and different content of one file are delivered together when Git merges them", () => withGroup(async ({ swarm, repo, one, two, dev }) => {
		const lines = (a: string, b: string) => `${a}\n${"same\n".repeat(12)}${b}\n`;
		for (const dir of [one, two]) fs.writeFileSync(path.join(dir, "routes"), lines("first", "last"));
		await deliver(swarm, 7, one, { "seven": "7\n" });
		await deliver(swarm, 8, two, { "eight": "8\n" });
		git(one, "add", "."); git(one, "commit", "-m", "seven");
		expect(git(one, "rev-parse", "HEAD")).not.toBe(git(two, "rev-parse", "HEAD"));
		const done = await result(swarm);
		// Committing what was verified changes no content; the two HEADs never have to match.
		expect(done).toMatchObject({ state: "ready", label: "Pronto para integração humana", open: [], merge: { kind: "clean", shared: ["routes"], order: ["issue/7", "topic/8"] } });
		expect(done.changes).toHaveLength(2);
		expect(git(repo, "status", "--porcelain")).toBe("");
		expect(git(repo, "rev-parse", "upstream/dev")).toBe(dev);
	}));

	test("a real merge conflict is a point the lead settles, not a dead end", () => withGroup(async ({ swarm, one, two }) => {
		await deliver(swarm, 7, one, { tracked: "seven's version\n" });
		await deliver(swarm, 8, two, { tracked: "eight's version\n" });
		const conflicted = await result(swarm);
		expect(conflicted).toMatchObject({
			state: "pending", merge: { kind: "conflicts" },
			open: [{ point: "P1", text: expect.stringMatching(/issue\/7 and topic\/8 conflict in "tracked"/) }],
		});
		// Send one branch back to adapt: its later stages are checked again, the other branch keeps its result.
		expect((await swarm.decide("Implement8", "redo")).details).toMatchObject({ round: 2, reopened: ["Implement8", "Verify8"], ready: ["Implement8"] });
		await swarm.implement("Implement8", two, { tracked: "seven's version\n" });
		await swarm.finish("Verify8");
		expect(await result(swarm)).toMatchObject({ state: "ready", open: [], merge: { kind: "clean" } });
	}));

	test("a conflict can also be kept with the merge order and the resolution in the report", () => withGroup(async ({ swarm, one, two }) => {
		await deliver(swarm, 7, one, { tracked: "seven's version\n" });
		await deliver(swarm, 8, two, { tracked: "eight's version\n" });
		await result(swarm);
		expect(await result(swarm, [{ point: "P1", reason: "merge 7 first, then take both lines" }])).toMatchObject({
			state: "ready", kept: [{ text: expect.stringContaining("conflict"), reason: "merge 7 first, then take both lines" }],
		});
	}));

	test("a branch edited after its verification is checked against itself only", () => withGroup(async ({ swarm, one, two }) => {
		await deliver(swarm, 7, one, { seven: "7\n" });
		await deliver(swarm, 8, two, { eight: "8\n" });
		fs.writeFileSync(path.join(two, "eight"), "edited later\n");
		const changed = await result(swarm);
		expect(changed).toMatchObject({ state: "pending", open: [{ point: "P1", text: expect.stringMatching(/topic\/8 changed after Verify8 checked it: "eight"/) }] });
		await swarm.decide("Verify8", "redo");
		await swarm.finish("Verify8");
		expect(await result(swarm)).toMatchObject({ state: "ready", open: [] });
	}));

	test("implementers that share one investigation both run, one after the other", () => withRoot("shared", async root => {
		const { issue } = makeGroupRepo(root);
		const swarm = bootSwarm(root, issue, { "swarm-issues": "7,8", "swarm-base": "upstream/dev" });
		const on = (id: string, stage: string, issues: number[], needs: string[]) => ({ id, title: id, stage, issues, needs, branch: "issue/7", ...criteria });
		await running(swarm, async () => {
			expect((await swarm.plan([
				on("Inspect", "investigate", [7, 8], []), on("BuildOne", "implement", [7], ["Inspect"]),
				on("BuildTwo", "implement", [8], ["Inspect"]), on("Check", "verify", [], ["BuildOne", "BuildTwo"]),
			])).details.error).toBeUndefined();
			await swarm.finish("Inspect");
			await swarm.begin("BuildOne");
			expect(await swarm.reserve("BuildTwo")).toMatchObject({ block: true, reason: expect.stringContaining("still writing") });
			fs.writeFileSync(path.join(issue, "tracked"), "first change\n");
			await swarm.complete("BuildOne");
			await swarm.implement("BuildTwo", issue, { tracked: "second change\n" });
			await swarm.finish("Check");
			expect(await result(swarm)).toMatchObject({ state: "ready", open: [] });
		});
	}));

	test("the judge's refusal stops nobody else and no worker ever reads it", () => withGroup(async ({ swarm, one }) => {
		useJudge(request => opinion(request, (request as Asked).state.node === "Implement7" ? "off-standard" : "ok"));
		await swarm.finish("Investigate7");
		await swarm.implement("Implement7", one, { seven: "7\n" });
		expect(swarm.messages.map(m => m.text).join("\n")).toMatch(/Implement7 \(round 1, agent:\/\/Implement7\): the judge finds that it breaks the project rule/);
		await swarm.finish("Investigate8");
		expect((await swarm.status()).ready).toEqual(["Implement8"]);
		const others = [swarm.assignment("Implement8").task];
		await swarm.decide("Implement7", "redo");
		others.push(swarm.assignment("Implement7", "Use the shared validator").task);
		for (const task of others) expect(task).not.toMatch(/judge|off-standard|breaks the project rule|refused/i);
	}));

	test("only the lead explains the redo: its own words reach the worker with a pointer to the earlier result", () => withGroup(async ({ swarm, one }) => {
		useJudge(request => opinion(request, "incomplete"));
		await swarm.finish("Investigate7").catch(() => {});
		useJudge();
		await swarm.decide("Investigate7", "accept", "enough to start");
		await swarm.implement("Implement7", one, { seven: "7\n" });
		await swarm.decide("Implement7", "redo");
		const { task } = swarm.assignment("Implement7", "Cover the empty list too");
		expect(task).toStartWith("Cover the empty list too");
		expect(task).toContain("agent://Implement7");
		expect(task).toContain("handoff of Investigate7");
		await swarm.begin("Implement7");
		for (const path of ["agent://Implement7", "agent://Investigate7", "issue://7", "mr://13/diff/1"]) {
			expect(swarm.toolCall("read", { path }, "Implement7-2")).toBeUndefined();
		}
		for (const path of ["agent://Implement8", "agent://Investigate8", "issue://other/project/7", "mr://host.example/team/other/13"]) {
			expect(swarm.toolCall("read", { path }, "Implement7-2")).toMatchObject({ block: true });
		}
	}));

	test("what the worker itself reports goes to the lead in plain words", () => withGroup(async ({ swarm, one }) => {
		await swarm.finish("Investigate7", { outcome: "blocked", summary: "the staging key is missing" });
		expect((await swarm.status()).decisions).toMatchObject([{ id: "Investigate7", source: "report", why: "the worker stopped: the staging key is missing" }]);
		await swarm.decide("Investigate7", "redo");
		await swarm.finish("Investigate7", { checks: [{ check: "checked", passed: false, evidence: "" }] });
		expect((await swarm.status()).decisions[0]!.why).toBe('the worker did not confirm "checked"');
		await swarm.decide("Investigate7", "accept", "confirmed by hand");
		await swarm.finish("Implement7");
		expect((await swarm.status()).decisions[0]!.why).toBe("the worker reported success but its checkout did not change");
		await swarm.decide("Implement7", "redo");
		await swarm.implement("Implement7", one, { seven: "7\n" }, { files: [{ path: "eight", change: "added" }] });
		expect((await swarm.status()).decisions[0]!.why).toBe("the files the worker listed do not match its checkout");
		await swarm.decide("Implement7", "accept", "the file is seven");
		await swarm.finish("Verify7", { outcome: "failed", summary: "the empty list still fails" });
		expect((await swarm.status()).decisions[0]!.why).toBe("the verification failed: the empty list still fails");
		expect((await swarm.decide("Verify7", "redo")).details).toMatchObject({ reopened: ["Verify7"] });
	}));

	test("a failed verification can send its implementation back, with its verification", () => withGroup(async ({ swarm, one }) => {
		await swarm.finish("Investigate7");
		await swarm.implement("Implement7", one, { seven: "7\n" });
		await swarm.finish("Verify7", { outcome: "failed", summary: "wrong total" });
		expect((await swarm.decide("Implement7", "redo")).details).toMatchObject({ reopened: ["Implement7", "Verify7"], ready: ["Implement7"].concat(["Investigate8"]) });
		await swarm.implement("Implement7", one, { seven: "fixed\n" });
		await swarm.finish("Verify7");
		expect((await swarm.status()).decisions).toEqual([]);
	}));

	test("a worker that dies is started again; the lead decides only when it keeps dying", () => withGroup(async ({ swarm }) => {
		for (let n = 1; n <= 3; n++) {
			expect(swarm.messages).toEqual([]);
			await swarm.begin("Investigate7");
			await swarm.end("Investigate7", "failed");
		}
		expect(swarm.messages[0]!.text).toContain("Investigate7 (round 1, agent://Investigate7-3): the worker ended 3 times without a result");
		await swarm.decide("Investigate7", "redo");
		await swarm.finish("Investigate7");
		expect((await swarm.status()).ready).toEqual(["Implement7", "Investigate8"]);
	}));

	test("a plan can be sent again with only the stages that change", () => withGroup(async ({ swarm }) => {
		await swarm.finish("Investigate7");
		await swarm.begin("Investigate8");
		const next = [...groupWorkflow(7, "issue/7").slice(1).map(n => ({ ...n, title: `${n.title} again` })), ...groupWorkflow(8).slice(1)];
		const { details, content } = await swarm.plan(next);
		expect(details.error).toBeUndefined();
		expect(details.ready).toEqual(["Implement7"]);
		expect(content[0]!.text).toContain("Investigate7[accepted]");
		expect(content[0]!.text).toContain("Investigate8[running]");
		expect(content[0]!.text).toContain("Implement again");
	}));

	test("follow-ups a worker leaves open come back at the final review until someone closes them", () => withGroup(async ({ swarm, one, two }) => {
		await deliver(swarm, 8, two, { eight: "8\n" });
		await swarm.finish("Investigate7", { followUps: [{ id: "Update the import script", done: false }] });
		await swarm.implement("Implement7", one, { seven: "7\n" });
		await swarm.finish("Verify7");
		expect((await result(swarm)).open).toEqual([{ point: "P1", text: expect.stringContaining('Investigate7 left the follow-up "Update the import script" open') }]);
		expect(await result(swarm, [{ point: "P1", reason: "tracked in another issue" }])).toMatchObject({ state: "ready" });
	}));

	test("a branch that no longer descends from DEV cannot start work or pass the final review", () => withGroup(async ({ swarm, one }) => {
		git(one, "update-ref", "refs/heads/issue/7", git(one, "commit-tree", "HEAD^{tree}", "-m", "unrelated history"));
		expect(await swarm.reserve("Investigate7")).toMatchObject({ block: true, reason: expect.stringContaining("no longer descends from this launch's DEV commit") });
	}));

	test("a replaced or switched worktree is refused before a writer starts, and its lease is free afterwards", () => withGroup(async ({ swarm, one }) => {
		await swarm.finish("Investigate7");
		git(one, "switch", "-c", "elsewhere");
		expect(await swarm.reserve("Implement7")).toMatchObject({ block: true, reason: expect.stringContaining("on another branch") });
		git(one, "switch", "issue/7");
		await swarm.implement("Implement7", one, { seven: "7\n" });
		expect((await swarm.status()).decisions).toEqual([]);
	}));

	test("nobody but the lead decides or finalizes", () => withGroup(async ({ swarm }) => {
		expect((await swarm.decide("Investigate7", "accept", "x", "sub")).details.error).toMatch(/only the lead/);
		expect((await swarm.finalize(undefined, "sub")).details).toMatchObject({ rejected: true });
		expect((await swarm.decide("Missing", "redo")).details.error).toMatch(/there is no stage "Missing"/);
		expect((await swarm.decide("Investigate7", "redo")).content[0]!.text).toMatch(/Nothing to decide/);
	}));

	test("with the judge switched off the worker's own report is enough", () => withGroup(async ({ swarm, one }) => {
		useJudge(() => { throw new Error("must not be asked"); });
		await swarm.finish("Investigate7");
		await swarm.implement("Implement7", one, { seven: "7\n" });
		expect((await swarm.status()).ready).toEqual(["Verify7", "Investigate8"]);
	}, { "swarm-judge": false }));

	test("mixed launches keep the already merged issue read-only and still finish", () => withRoot("mixed", async root => {
		const { repo, issue, dev } = makeGroupRepo(root);
		addDevRemote(root, repo, dev);
		const swarm = bootSwarm(root, issue, {
			"swarm-state": path.join(root, "125ea471.json"), "swarm-issues": "7,8", "swarm-base": "upstream/dev",
			"swarm-triaged": true, "swarm-verify-only": "8",
		});
		await running(swarm, async () => {
			const { details } = await swarm.plan([
				...groupWorkflow(7, "issue/7"),
				{ id: "Sibling", title: "Check issue 8 on DEV", needs: [], ...criteria, branch: "verify/issue-8", issues: [8], stage: "verify" },
			]);
			expect(details.error).toBeUndefined();
			await deliver(swarm, 7, issue, { seven: "7\n" });
			await swarm.finish("Sibling");
			expect(await result(swarm)).toMatchObject({ state: "ready", open: [] });
			fs.writeFileSync(path.join(details.worktrees!.find(w => w.issues.includes(8))!.dir, "unexpected"), "left behind\n");
			expect((await result(swarm)).open).toEqual([{ point: "P1", text: expect.stringContaining("changed after Sibling checked it") }]);
		});
	}));
});

test("one issue: free stages, a real change, and a final review in its own worktree", () => withRoot("single", async root => {
	const { repo, issue, base, head } = makeReviewRepo(root);
	const swarm = bootSwarm(root, issue, { "swarm-launch": `single-issue:7:issue/7:${base}` });
	await running(swarm, async () => {
		git(repo, "update-ref", "refs/remotes/upstream/dev", head);
		expect((await swarm.plan([
			{ id: "Build", title: "Reject empty names", needs: [], ...criteria, stage: "implement", standard: "Use the shared validator" },
			{ id: "Check", title: "Check the rule", needs: ["Build"], ...reads },
		])).details).toMatchObject({ ready: ["Build"] });
		const { task } = swarm.assignment("Build");
		expect(task).toContain(`based on DEV commit ${base}`);
		expect(task).toContain("Project rule to follow: Use the shared validator");
		expect(task).toContain("1. checked");
		await swarm.implement("Build", issue, { tracked: "changed\n" });
		await swarm.finish("Check");
		const done = await result(swarm);
		expect(done).toMatchObject({ state: "ready", label: "Pronto para integração humana" });
		expect(done.changes![0]!.files).toContain("modified tracked");
		expect(done.merge).toBeUndefined();
	});
}));

describe("decision advice delivery", () => {
	type Block = { type: string; [key: string]: unknown };
	type Reply = { content?: Block[]; details?: unknown; isError?: boolean; additionalContext?: string } | undefined;
	const withStages = (run: (ctx: { swarm: Swarm }) => Promise<void>) => withRoot("advice", async root => {
		const { issue, base } = makeReviewRepo(root);
		const swarm = bootSwarm(root, issue, { "swarm-launch": `single-issue:7:issue/7:${base}` });
		await running(swarm, () => run({ swarm }));
	});
	const stage = (id: string, needs: string[] = []) => ({ id, title: id, needs, ...reads });
	const textOf = (content: readonly Block[] | undefined) =>
		(content ?? []).filter(block => block.type === "text").map(block => String(block.text ?? "")).join("\n");
	const toolResult = async (swarm: Swarm, toolName: string, callId: string, kind = "main", sid?: string) => {
		const content: Block[] = [
			{ type: "text", text: `original ${callId} output` },
			{ type: "image", data: "AAAA", mimeType: "image/png" },
		];
		const details = { async: { type: "task" }, marker: callId };
		const reply = await swarm.toolResult(
			{ toolName, toolCallId: callId, content, details, isError: true },
			kind,
			sid,
		) as Reply;
		return { content, details, reply };
	};

	test("busy lead settles redo and accept without a queued notice, ready or at agent_end", () => withStages(async ({ swarm }) => {
		swarm.mainControls.idle = false;
		useJudge(request => opinion(request, "unsupported"));
		expect((await swarm.plan([stage("Check")])).details.error).toBeUndefined();
		await swarm.finish("Check");
		expect(swarm.messages).toEqual([]);
		expect((await swarm.decide("Check", "redo")).details).toMatchObject({ round: 2, ready: ["Check"] });
		expect(swarm.messages).toEqual([]);
		await swarm.finish("Check");
		expect(swarm.messages).toEqual([]);
		expect((await swarm.decide("Check", "accept", "checked by me")).details).toMatchObject({ status: "accepted" });
		expect(swarm.messages).toEqual([]);
		expect(await result(swarm)).toMatchObject({ state: "ready" });
		expect(swarm.messages).toEqual([]);
		swarm.mainControls.idle = true;
		await swarm.agentEnd();
		expect(swarm.messages).toEqual([]);
	}));

	test("an inline task or wait result carries only current unannounced decisions once", () => withStages(async ({ swarm }) => {
		swarm.mainControls.idle = false;
		useJudge(request => opinion(request, "unsupported"));
		expect((await swarm.plan([
			stage("Alpha"), stage("Beta"), stage("Gamma", ["Beta"]), stage("Delta"),
		])).details.error).toBeUndefined();
		await swarm.finish("Alpha");
		await swarm.finish("Beta");
		expect(swarm.messages).toEqual([]);

		expect((await swarm.status()).decisions).toMatchObject([
			{ id: "Alpha", round: 1, why: "the judge finds a conclusion without support" },
			{ id: "Beta", round: 1, why: "the judge finds a conclusion without support" },
		]);
		expect(swarm.messages).toEqual([]);
		const afterStatus = await toolResult(swarm, "task", "after-status");
		expect(textOf(afterStatus.reply?.content)).not.toMatch(/(?:Alpha|Beta) \(round 1/);

		expect((await swarm.decide("Beta", "accept", "checked by me")).details).toMatchObject({ status: "accepted" });
		await swarm.finish("Gamma");
		await swarm.finish("Delta");
		expect((await swarm.decide("Delta", "accept", "checked by me")).details).toMatchObject({ status: "accepted" });
		expect((await swarm.decide("Beta", "redo")).details).toMatchObject({ id: "Beta", reopened: ["Beta", "Gamma"] });
		expect((await swarm.decide("Alpha", "redo")).details).toMatchObject({ id: "Alpha", round: 2 });
		await swarm.finish("Alpha");
		expect(swarm.messages).toEqual([]);

		const worker = await toolResult(swarm, "task", "worker-call", "sub");
		expect(textOf(worker.reply?.content)).not.toMatch(/Alpha \(round/);
		const other = await toolResult(swarm, "task", "other-call", "main", "other");
		expect(textOf(other.reply?.content)).not.toMatch(/Alpha \(round/);

		const waited = await toolResult(swarm, "wait", "main-wait");
		const waitedText = textOf(waited.reply?.content);
		expect(waitedText).toContain("original main-wait output");
		expect(waited.reply?.content).toContainEqual(waited.content[1]);
		expect(waitedText).toMatch(/Alpha \(round 2, agent:\/\/Alpha-2\): the judge finds a conclusion without support/);
		expect(waitedText).not.toContain("Alpha (round 1");
		expect(waitedText).not.toMatch(/(?:Beta|Gamma|Delta) \(round/);
		expect(waited.reply?.additionalContext ?? "").not.toContain("Alpha");
		expect(waited.reply?.additionalContext ?? "").not.toContain("original main-wait output");
		if (waited.reply && "details" in waited.reply) expect(waited.reply.details).toBe(waited.details);
		if (waited.reply && "isError" in waited.reply) expect(waited.reply.isError).toBe(true);

		expect((await swarm.decide("Delta", "redo")).details).toMatchObject({ id: "Delta", round: 2 });
		await swarm.finish("Delta");
		expect(swarm.messages).toEqual([]);
		const tasked = await toolResult(swarm, "task", "main-task");
		const taskedText = textOf(tasked.reply?.content);
		expect(taskedText).toMatch(/Delta \(round 2, agent:\/\/Delta-2\): the judge finds a conclusion without support/);
		expect(taskedText).not.toMatch(/Alpha \(round/);
		expect(taskedText).not.toContain("Delta (round 1");
		const repeated = await toolResult(swarm, "wait", "main-repeat");
		expect(textOf(repeated.reply?.content)).not.toMatch(/(?:Alpha|Delta) \(round/);
		swarm.mainControls.idle = true;
		await swarm.agentEnd();
		expect(swarm.messages).toEqual([]);
	}));

	test("queued input and ineligible agent_end hold advice for one grouped notice, and an idle report sends once", () => withStages(async ({ swarm }) => {
		swarm.mainControls.idle = false;
		useJudge(request => opinion(request, "unsupported"));
		expect((await swarm.plan([stage("Alpha"), stage("Beta"), stage("Gamma"), stage("Delta")])).details.error).toBeUndefined();
		await swarm.finish("Alpha");
		await swarm.finish("Beta");
		expect(swarm.messages).toEqual([]);

		swarm.mainControls.idle = true;
		swarm.mainControls.hasPendingMessages = true;
		await swarm.finish("Gamma");
		expect(swarm.messages).toEqual([]);
		await swarm.agentEnd();
		expect(swarm.messages).toEqual([]);

		swarm.mainControls.hasPendingMessages = false;
		const terminal = { messages: [{ role: "assistant", stopReason: "stop" }] };
		await swarm.agentEnd({ ...terminal, willContinue: true });
		await swarm.agentEnd({ ...terminal, awaitingAsyncWork: true });
		await swarm.agentEnd(terminal, "main", "other");
		await swarm.agentEnd({ messages: [{ role: "assistant", stopReason: "aborted" }] }, "main", "other");
		swarm.heartbeat();
		expect(swarm.messages).toEqual([]);
		await swarm.agentEnd(terminal);
		expect(swarm.messages).toHaveLength(1);
		const grouped = swarm.messages[0]!;
		expect(grouped.text).toContain("Alpha (round 1, agent://Alpha)");
		expect(grouped.text).toContain("Beta (round 1, agent://Beta)");
		expect(grouped.text).toContain("Gamma (round 1, agent://Gamma)");
		expectDecisionNotice(grouped.options);
		await swarm.agentEnd(terminal);
		expect(swarm.messages).toHaveLength(1);

		await swarm.finish("Delta");
		expect(swarm.messages).toHaveLength(2);
		const fresh = swarm.messages[1]!;
		expect(fresh.text).toContain("Delta (round 1, agent://Delta)");
		expect(fresh.text).not.toMatch(/(?:Alpha|Beta|Gamma) \(round/);
		expectDecisionNotice(fresh.options);
		await swarm.agentEnd(terminal);
		expect(swarm.messages).toHaveLength(2);
	}));

	test("a terminal end before idle wakes only for decisions still open when the prompt unwinds", () => withStages(async ({ swarm }) => {
		swarm.mainControls.idle = false;
		useJudge(request => opinion(request, "unsupported"));
		await swarm.plan([stage("Alpha"), stage("Beta")]);
		await swarm.finish("Alpha");
		await swarm.finish("Beta");
		await swarm.agentEnd();
		swarm.heartbeat();
		expect(swarm.messages).toEqual([]);
		await swarm.decide("Alpha", "accept", "already checked");
		swarm.mainControls.idle = true;
		swarm.heartbeat();
		swarm.heartbeat();
		expect(swarm.messages).toHaveLength(1);
		expect(swarm.messages[0]!.text).toContain("Beta (round 1");
		expect(swarm.messages[0]!.text).not.toContain("Alpha (round 1");
	}));

	test("aborted agent_end and shutdown never announce pending advice", async () => {
		await withStages(async ({ swarm }) => {
			swarm.mainControls.idle = false;
			useJudge(request => opinion(request, "unsupported"));
			expect((await swarm.plan([stage("Check")])).details.error).toBeUndefined();
			await swarm.finish("Check");
			expect(swarm.messages).toEqual([]);
			swarm.mainControls.idle = true;
			await swarm.agentEnd({ messages: [{ role: "assistant", stopReason: "aborted" }] });
			expect(swarm.messages).toEqual([]);
		});
		await withStages(async ({ swarm }) => {
			swarm.mainControls.idle = false;
			useJudge(request => opinion(request, "unsupported"));
			expect((await swarm.plan([stage("Check")])).details.error).toBeUndefined();
			await swarm.finish("Check");
			expect(swarm.messages).toEqual([]);
			swarm.mainControls.idle = true;
			await swarm.shutdown();
			expect(swarm.messages).toEqual([]);
		});
	});
});
