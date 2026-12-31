/** Standalone /swarm chat mode: available to omp chats without a Tern launch binding. */
import { expect, test } from "bun:test";
import * as fs from "fs";
import * as path from "path";
import { bootSwarm, criteria, git, makeGroupRepo, reads, withRoot } from "./test_harness";

function makeChildRepo(dir: string) {
	fs.mkdirSync(dir);
	git(dir, "init", "-b", "main");
	git(dir, "config", "user.email", "test@example.test");
	git(dir, "config", "user.name", "Swarm test");
	fs.writeFileSync(path.join(dir, "readme.txt"), `${path.basename(dir)}\n`);
	git(dir, "add", "readme.txt");
	git(dir, "commit", "-m", "initial");
}

test("the extension is dormant in a normal chat until /swarm is invoked", () =>
	withRoot("standalone-dormant", async (root) => {
		const { repo } = makeGroupRepo(root);
		const swarm = bootSwarm(root, repo, { "swarm-state": undefined });
		await swarm.start();
		expect(swarm.commands.has("swarm")).toBe(true);
		expect(await swarm.toolCall("task", { name: "Anything", task: "Do it" })).toBeUndefined();
		expect(await swarm.toolCall("write", { path: path.join(repo, "new.txt"), content: "x" })).toBeUndefined();
		expect(swarm.beforeAgentStart(["base"])).toBeUndefined();
		expect(swarm.statuses.get("swarm")).toBeUndefined();
	}));

test("/swarm arms the current checkout, plans, injects lead context, and turns off", () =>
	withRoot("standalone-mode", async (root) => {
		const { repo } = makeGroupRepo(root);
		const swarm = bootSwarm(root, repo, { "swarm-state": undefined });
		await swarm.start();
		await swarm.command("swarm", "on");
		expect(swarm.notifications.at(-1)?.message).toContain("Swarm mode on");
		const context = swarm.beforeAgentStart(["base prompt"]) as { systemPrompt: string[] };
		expect(context.systemPrompt[0]).toBe("base prompt");
		expect(context.systemPrompt.some(part => part.includes("Swarm mode is active in this standalone chat"))).toBe(true);
		expect(context.systemPrompt.some(part => part.includes(`Current checkout: ${repo}`))).toBe(true);
		const planned = await swarm.plan([
			{ id: "Implement", title: "Implement the change", needs: [], stage: "implement", ...criteria },
			{ id: "Verify", title: "Verify the change", needs: ["Implement"], ...reads },
		]);
		expect(planned.details.error).toBeUndefined();
		const assignment = swarm.assignment("Implement");
		expect(assignment.task).toContain("repository checkout");
		expect(assignment.task).toContain("on branch main");
		expect(assignment.task).not.toContain("launch worktree");
		await swarm.command("swarm", "off");
		expect(swarm.beforeAgentStart(["base"])).toBeUndefined();
		expect(swarm.statuses.get("swarm")).toBeUndefined();
		expect(swarm.commands.get("swarm")?.description).toContain("Swarm");
	}));

test("/swarm with an initial prompt enters mode and sends that prompt", () =>
	withRoot("standalone-prompt", async (root) => {
		const { repo } = makeGroupRepo(root);
		const swarm = bootSwarm(root, repo, { "swarm-state": undefined });
		await swarm.start();
		await swarm.command("swarm", "Fix the failing tests");
		expect(swarm.messages).toEqual([{ text: "Fix the failing tests", options: undefined }]);
		expect(swarm.beforeAgentStart(["base"])).not.toBeUndefined();
		await swarm.command("swarm", "off");
	}));

test("/swarm refuses a directory with no Git repository in its direct children", () =>
	withRoot("standalone-nogit", async (root) => {
		const plain = path.join(root, "plain");
		fs.mkdirSync(plain);
		const swarm = bootSwarm(root, plain, { "swarm-state": undefined });
		await swarm.start();
		await swarm.command("swarm", "on");
		expect(swarm.notifications.at(-1)?.message).toContain("Git repository");
		expect(swarm.beforeAgentStart(["base"])).toBeUndefined();
	}));

test("/swarm creates temporary checkouts for repositories in a non-Git directory", () =>
	withRoot("standalone-workspace", async (root) => {
		const alpha = path.join(root, "alpha");
		const beta = path.join(root, "beta");
		makeChildRepo(alpha);
		makeChildRepo(beta);
		const swarm = bootSwarm(root, root, { "swarm-state": undefined });
		await swarm.start();
		await swarm.command("swarm", "on");
		expect(swarm.notifications.at(-1)?.message).toContain("Temporary checkouts");
		const context = swarm.beforeAgentStart(["base prompt"]) as { systemPrompt: string[] };
		const prompt = context.systemPrompt.join("\n");
		const workspace = prompt.match(/Temporary Swarm workspace: (.+?) \(temporary/)?.[1];
		expect(workspace).toBeDefined();
		expect(prompt).toContain(`- alpha: ${path.join(workspace!, "alpha")} (branch main)`);
		expect(prompt).toContain(`- beta: ${path.join(workspace!, "beta")} (branch main)`);
		expect(fs.existsSync(path.join(workspace!, "alpha", "readme.txt"))).toBe(true);
		expect(fs.existsSync(path.join(workspace!, "beta", "readme.txt"))).toBe(true);
		expect(git(alpha, "status", "--porcelain")).toBe("");
		expect(git(beta, "status", "--porcelain")).toBe("");
		const planned = await swarm.plan([
			{ id: "Implement", title: "Implement the change", needs: [], stage: "implement", ...criteria },
			{ id: "Verify", title: "Verify the change", needs: ["Implement"], ...reads },
		]);
		expect(planned.details.error).toBeUndefined();
		const assignment = swarm.assignment("Implement");
		expect(assignment.task).toContain(`temporary Swarm workspace at ${workspace}`);
		expect(assignment.task).toContain(`- alpha: ${path.join(workspace!, "alpha")}`);
		expect(assignment.task).toContain("original repositories are untouched");
		await swarm.command("swarm", "off");
		expect(fs.existsSync(workspace!)).toBe(false);
	}));
