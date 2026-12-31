import { expect, test } from "bun:test";
import * as fs from "fs";
import * as path from "path";
import { bootSwarm, makeGroupRepo, reads, withRoot } from "./test_harness";
import { parseGoalSnapshot } from "./goal_snapshot";
import { standaloneViewer } from "./standalone_viewer";

function dataDir(root: string) {
	const data = path.join(root, "plugin-data", "tern-glab-tui");
	fs.mkdirSync(data, { recursive: true, mode: 0o700 });
	return data;
}

test("a local /swarm chat publishes its own live plan, revokes it on off and rotates the launch on reuse", () =>
	withRoot("chat-observer", async root => {
		const { repo } = makeGroupRepo(root);
		const data = dataDir(root);
		const dir = path.join(data, "standalone", "swarm");
		const record = path.join(dir, "pane-17.json");
		const env = { TERN_CONFIG_DIR: root, TERN_PANE: "17", TERN_WINDOW_KEY: "" };
		const previous = Object.entries(env).map(([key]) => [key, process.env[key]] as const);
		const swarm = bootSwarm(root, repo, { "swarm-state": undefined });
		try {
			Object.assign(process.env, env);
			await swarm.start();
			const ctx = { ...swarm.main, hasUI: true };
			const command = (args: string) => swarm.commands.get("swarm")!.handler(args, ctx);
			expect(fs.existsSync(record)).toBe(false);
			await command("Inspect a private attachment");
			const launch = JSON.parse(fs.readFileSync(record, "utf8"));
			expect(launch).toEqual({ v: 1, pane: 17, window: "", id: expect.stringMatching(/^[a-f0-9]{32}$/), pid: process.pid, start: expect.stringMatching(/^\d+$/) });
			const file = path.join(dir, `${launch.id}.goal-v1.json`);
			for (const item of [record, file]) expect(fs.statSync(item).mode & 0o777).toBe(0o600);
			const frame = () => parseGoalSnapshot(fs.readFileSync(file));
			expect(frame()).toMatchObject({ phase: "planning", summary: { goal: "standalone", issues: { admitted: 0, verifyOnly: 0 } } });
			await swarm.plan([
				{ id: "Read", title: "Inspect", needs: [], ...reads },
				{ id: "Verify", title: "Verify", needs: ["Read"], ...reads },
			]);
			swarm.heartbeat();
			expect(frame()?.cards.map(card => card.kind === "plan" && card.title)).toEqual(["Inspect", "Verify"]);
			expect(fs.readFileSync(file, "utf8")).not.toContain("private attachment");
			await command("off");
			expect(fs.existsSync(record)).toBe(false);
			expect(fs.existsSync(file)).toBe(false);
			await command("on");
			const next = JSON.parse(fs.readFileSync(record, "utf8"));
			expect(next.id).not.toBe(launch.id);
			// A late teardown must not remove a successor's files.
			const successor = JSON.stringify({ ...next, id: launch.id });
			fs.renameSync(record, `${record}.old`);
			fs.writeFileSync(record, successor, { mode: 0o600 });
			const nextFile = path.join(dir, `${next.id}.goal-v1.json`);
			fs.renameSync(nextFile, `${nextFile}.old`);
			fs.writeFileSync(nextFile, "different owner");
			swarm.shutdown();
			expect(fs.readFileSync(record, "utf8")).toBe(successor);
			expect(fs.readFileSync(nextFile, "utf8")).toBe("different owner");
		} finally {
			swarm.shutdown();
			for (const [key, value] of previous) {
				if (value === undefined) delete process.env[key]; else process.env[key] = value;
			}
		}
	}));

test("discovery is local to the installed Tern state directory and refuses redirected or shared storage", () =>
	withRoot("chat-observer-location", async root => {
		const env = { XDG_STATE_HOME: root, TERN_WINDOW_PANE: "42" };
		const base = path.join(root, "tern");
		expect(standaloneViewer(env)).toBeUndefined();
		expect(fs.existsSync(base)).toBe(false);
		const data = dataDir(base);
		expect(standaloneViewer({ XDG_STATE_HOME: root })).toBeUndefined();
		expect(standaloneViewer({ ...env, TERN_WINDOW_PANE: "../other" })).toBeUndefined();
		const dest = path.join(data, "standalone");
		fs.symlinkSync(root, dest);
		expect(standaloneViewer(env)).toBeUndefined();
		expect(fs.existsSync(path.join(root, "swarm"))).toBe(false);
		fs.unlinkSync(dest);
		fs.mkdirSync(dest, { mode: 0o700 });
		fs.chmodSync(dest, 0o755);
		expect(standaloneViewer(env)).toBeUndefined();
		fs.chmodSync(dest, 0o700);
		const observer = standaloneViewer(env)!;
		expect(path.dirname(observer.statePath)).toBe(path.join(dest, "swarm"));
		observer.publish();
		const slot = path.join(dest, "swarm", "pane-42.json");
		expect(JSON.parse(fs.readFileSync(slot, "utf8"))).toMatchObject({ pane: 42, window: "" });
		observer.release();
		expect(fs.existsSync(slot)).toBe(false);
	}));
