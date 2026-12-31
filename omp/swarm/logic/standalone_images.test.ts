/** Standalone /swarm user-attached images: native input, private snapshots, bounded worker reads. */
import { expect, test } from "bun:test";
import * as fs from "fs";
import * as path from "path";
import { bootSwarm, makeGroupRepo, reads, withRoot, type Swarm } from "./test_harness";

const SOURCE_TAG = Symbol("image.attachmentSource");
const bytesA = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 1, 2, 3, 4]);
const bytesB = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 5, 6, 7, 8]);

function taggedImage(data: Buffer, source: string) {
	return {
		type: "image" as const,
		data: data.toString("base64"),
		mimeType: "image/png",
		[SOURCE_TAG]: { path: source, kind: "image" as const },
	};
}

function sendInput(swarm: Swarm, text: string, images?: unknown[]) {
	return swarm.handlers.get("input")!(
		{ type: "input", text, ...(images ? { images } : {}), source: "interactive" },
		swarm.main,
	);
}

function inputText(result: unknown): string | undefined {
	if (typeof result !== "object" || result === null || !("text" in result) || typeof result.text !== "string") return undefined;
	return result.text;
}

function snapshotPath(result: unknown): string {
	if (typeof result === "object" && result !== null && "input" in result) {
		const input = result.input;
		if (typeof input === "object" && input !== null && "path" in input && typeof input.path === "string") return input.path;
	}
	throw new Error("expected a rewritten read path");
}

function agentStart(swarm: Swarm, images?: unknown[]) {
	return swarm.handlers.get("before_agent_start")!(
		{ type: "before_agent_start", reason: "prompt", prompt: "", images, systemPrompt: ["base"] },
		swarm.main,
	);
}

function notifyMessage(swarm: Swarm, message: Record<string, unknown>) {
	swarm.handlers.get("message_start")?.({ type: "message_start", message }, swarm.main);
}

test("standalone /swarm preserves pasted images, snapshots real bytes, and bounds worker reads", () =>
	withRoot("standalone-images", async (root) => {
		const { repo } = makeGroupRepo(root);
		const sourceA = path.join(root, ".omp", "agent", "blobs", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.png");
		const imageA = taggedImage(bytesA, sourceA);
		const swarm = bootSwarm(root, repo, { "swarm-state": undefined });
		await swarm.start();

		expect(inputText(sendInput(swarm, '/swarm <IMG id="1" size="8x8" path="queued"/> inspect this', [imageA])))
			.toBe("/swarm inspect this");
		await swarm.command("swarm", "inspect this");
		expect(swarm.messages).toHaveLength(1);
		expect(swarm.messages[0]!.text).toEqual([{ type: "text", text: "inspect this" }, imageA]);
		expect(swarm.messages[0]!.options).toBeUndefined();

		agentStart(swarm, [imageA]);

		const leadToken = await swarm.toolCall("read", { path: "$$IMG1$$" });
		expect(leadToken).toMatchObject({ input: { path: expect.any(String) } });
		const snapshot = snapshotPath(leadToken);
		expect(snapshot).not.toContain(repo);
		expect(snapshot).not.toBe(sourceA);
		expect(fs.existsSync(snapshot)).toBe(true);
		expect(fs.statSync(path.dirname(snapshot)).mode & 0o777).toBe(0o700);
		expect(fs.statSync(snapshot).mode & 0o777).toBe(0o600);
		expect(fs.readFileSync(snapshot)).toEqual(bytesA);
		expect(await swarm.toolCall("read", { path: sourceA })).toMatchObject({ input: { path: snapshot } });
		expect(await swarm.toolCall("read", { path: "$$IMG2$$" })).toMatchObject({ block: true });
		expect(await swarm.toolCall("read", { path: path.join(repo, "..", "invented.png") })).toMatchObject({ block: true });

		expect((await swarm.plan([{ id: "Inspect", title: "Inspect the image", needs: [], ...reads }])).details.error)
			.toBeUndefined();
		const assignment = swarm.assignment("Inspect");
		expect(assignment.task).toContain("$$IMG1$$");
		expect(assignment.task).not.toContain(snapshot);
		expect(await swarm.toolCall("read", { path: "$$IMG1$$" })).toMatchObject({ input: { path: snapshot } });
		expect(await swarm.toolCall("read", { path: path.join(repo, "..", "invented.png") })).toMatchObject({ block: true });

		await swarm.begin("Inspect");
		expect(await swarm.toolCall("read", { path: "$$IMG1$$" }, "Inspect")).toMatchObject({ input: { path: snapshot } });
		expect(await swarm.toolCall("read", { path: sourceA }, "Inspect")).toMatchObject({ input: { path: snapshot } });
		expect(await swarm.toolCall("read", { path: "$$IMG9$$" }, "Inspect")).toMatchObject({ block: true });
		expect(await swarm.toolCall("read", { path: path.join(repo, "..", "invented.png") }, "Inspect")).toMatchObject({
			block: true,
		});
		expect(await swarm.toolCall("write", { path: snapshot, content: "overwrite" }, "Inspect")).toMatchObject({
			block: true,
		});

		// Neither image bytes nor private/source locations reach state or projections.
		const stateDir = path.dirname(path.dirname(snapshot));
		const stateFile = path.join(stateDir, "state.json");
		const stateJson = fs.readFileSync(stateFile, "utf8");
		expect(stateJson).not.toContain(snapshot);
		expect(stateJson).not.toContain(sourceA);
		expect(stateJson).not.toContain(bytesA.toString("base64"));
		for (const notice of swarm.notifications) {
			expect(notice.message).not.toContain(snapshot);
			expect(notice.message).not.toContain(sourceA);
		}

		// Replacing the snapshot's parent must not redirect the worker to unrelated bytes.
		const replacement = path.join(root, "other");
		fs.mkdirSync(replacement);
		fs.writeFileSync(path.join(replacement, path.basename(snapshot)), bytesB, { mode: 0o600 });
		fs.renameSync(path.dirname(snapshot), `${path.dirname(snapshot)}.original`);
		fs.symlinkSync(replacement, path.dirname(snapshot));
		expect(await swarm.toolCall("read", { path: "$$IMG1$$" }, "Inspect")).toMatchObject({ block: true });
		await swarm.command("swarm", "off");
		expect(fs.existsSync(snapshot)).toBe(false);
		expect(fs.existsSync(`${path.dirname(snapshot)}.original`)).toBe(false);
		expect(fs.readFileSync(path.join(replacement, path.basename(snapshot)))).toEqual(bytesB);
	}));

test("/swarm with only a pasted image starts mode and sends that image once", () =>
	withRoot("standalone-image-only", async (root) => {
		const { repo } = makeGroupRepo(root);
		const sourceA = path.join(root, ".omp", "agent", "blobs", "only.png");
		const imageA = taggedImage(bytesA, sourceA);
		const swarm = bootSwarm(root, repo, { "swarm-state": undefined });
		await swarm.start();

		expect(inputText(sendInput(swarm, '/swarm <IMG id="1" size="8x8" path="queued"/>', [imageA]))).toBe("/swarm");
		await swarm.command("swarm", "");
		expect(swarm.messages).toHaveLength(1);
		expect(swarm.messages[0]!.text).toEqual([imageA]);
		agentStart(swarm, [imageA]);
		expect(await swarm.toolCall("read", { path: "$$IMG1$$" })).toMatchObject({ input: { path: expect.any(String) } });
		expect(await swarm.toolCall("read", { path: sourceA })).toMatchObject({ input: { path: expect.any(String) } });
		await swarm.command("swarm", "off");
	}));

test("a later user image is not exposed to an older worker attempt", () =>
	withRoot("standalone-images-attempts", async (root) => {
		const { repo } = makeGroupRepo(root);
		const sourceA = path.join(root, ".omp", "agent", "blobs", "old.png");
		const sourceB = path.join(root, ".omp", "agent", "blobs", "new.png");
		const imageA = taggedImage(bytesA, sourceA);
		const imageB = taggedImage(bytesB, sourceB);
		const swarm = bootSwarm(root, repo, { "swarm-state": undefined });
		await swarm.start();
		await swarm.command("swarm", "on");

		expect(sendInput(swarm, "first request", [imageA])).toBeUndefined();
		agentStart(swarm, [imageA]);
		expect((await swarm.plan([
			{ id: "Inspect", title: "Inspect first", needs: [], ...reads },
			{ id: "Look", title: "Look later", needs: [], ...reads },
		])).details.error).toBeUndefined();
		expect(swarm.assignment("Inspect").task).toContain("$$IMG1$$");
		await swarm.begin("Inspect");
		const first = await swarm.toolCall("read", { path: "$$IMG1$$" }, "Inspect");
		expect(first).toMatchObject({ input: { path: expect.any(String) } });
		const snapshotA = snapshotPath(first);
		expect(fs.readFileSync(snapshotA)).toEqual(bytesA);

		expect(sendInput(swarm, "second request", [imageB])).toBeUndefined();
		agentStart(swarm, [imageB]);
		notifyMessage(swarm, {
			role: "custom", customType: "image-attachment",
			details: { index: 1, ref: 2, path: sourceB },
		});
		expect(await swarm.toolCall("read", { path: "$$IMG2$$" }, "Inspect")).toMatchObject({ block: true });
		expect(await swarm.toolCall("read", { path: sourceB }, "Inspect")).toMatchObject({ block: true });
		expect(await swarm.toolCall("read", { path: "$$IMG1$$" }, "Inspect")).toMatchObject({ input: { path: snapshotA } });

		const later = swarm.assignment("Look");
		expect(later.task).toContain("$$IMG2$$");
		expect(later.task).not.toContain("$$IMG1$$");
		expect(later.task).not.toContain(sourceB);
		await swarm.begin("Look");
		const second = await swarm.toolCall("read", { path: "$$IMG2$$" }, "Look");
		expect(second).toMatchObject({ input: { path: expect.any(String) } });
		const snapshotB = snapshotPath(second);
		expect(fs.readFileSync(snapshotB)).toEqual(bytesB);
		expect(await swarm.toolCall("read", { path: sourceB }, "Look")).toMatchObject({ input: { path: snapshotB } });
		expect(await swarm.toolCall("read", { path: "$$IMG1$$" }, "Look")).toMatchObject({ block: true });
		await swarm.command("swarm", "off");
	}));

test("queued clipboard messages bind their own wire numbers, original URLs and chip paths", () =>
	withRoot("standalone-batch", async root => {
		const { repo } = makeGroupRepo(root);
		const swarm = bootSwarm(root, repo, { "swarm-state": undefined });
		await swarm.start();
		try {
			await swarm.command("swarm", "on");
			const clipboard = [bytesA, bytesB].map((bytes, i) => ({
				image: taggedImage(bytes, `local://pasted-image-${i}.png`),
				chip: path.join(root, "blobs", `${i}.png`), ref: 8 + i, bytes,
			}));
			agentStart(swarm, clipboard.map(item => item.image));
			for (const { image, ref, chip } of clipboard) {
				notifyMessage(swarm, { role: "custom", customType: "image-attachment",
					details: { index: 1, ref, path: image[SOURCE_TAG].path } });
				notifyMessage(swarm, { role: "user", content: [image], richText: [{ type: "image", n: 1, ref, link: chip }] });
			}
			await swarm.plan();
			await swarm.dispatch("Verify", "test-Verify-1", "Compare $$IMG8$$ with $$IMG9$$");
			await swarm.begin();
			for (const { image, ref, bytes, chip } of clipboard) {
				for (const file of [`$$IMG${ref}$$`, chip, image[SOURCE_TAG].path]) {
					for (const worker of [undefined, "Verify"]) {
						const snapshot = snapshotPath(await swarm.toolCall("read", { path: file }, worker));
						expect(fs.readFileSync(snapshot)).toEqual(bytes);
					}
				}
			}
			expect(await swarm.toolCall("read", { path: path.join(root, "blobs", "other.png") }, "Verify")).toMatchObject({ block: true });
		} finally { await swarm.shutdown(); }
	}));

test("a task already queued without attachments cannot inherit the next prompt's image", () =>
	withRoot("standalone-queued-image", async root => {
		const { repo } = makeGroupRepo(root);
		const swarm = bootSwarm(root, repo, { "swarm-state": undefined });
		await swarm.start();
		try {
			await swarm.command("swarm", "on");
			await swarm.plan();
			await swarm.dispatch("Verify", "test-Verify-1");
			const screenshot = taggedImage(bytesB, path.join(root, "later.png"));
			agentStart(swarm, [screenshot]);
			await swarm.begin();
			expect(await swarm.toolCall("read", { path: "$$IMG1$$" })).toMatchObject({ input: { path: expect.any(String) } });
			expect(await swarm.toolCall("read", { path: "$$IMG1$$" }, "Verify")).toMatchObject({ block: true });
		} finally { await swarm.shutdown(); }
	}));

test("a text-only command never gets images left by a cancelled input with the same text", () =>
	withRoot("standalone-dropped-image", async root => {
		const { repo } = makeGroupRepo(root);
		const swarm = bootSwarm(root, repo, { "swarm-state": undefined });
		await swarm.start();
		try {
			sendInput(swarm, "/swarm inspect", [taggedImage(bytesA, path.join(root, "cancelled.png"))]);
			sendInput(swarm, "/swarm inspect");
			await swarm.command("swarm", "inspect");
			expect(swarm.messages).toEqual([{ text: "inspect", options: undefined }]);
		} finally { await swarm.shutdown(); }
	}));

test("text-only /swarm prompts and slash-like prompt text stay plain messages", () =>
	withRoot("standalone-images-text", async (root) => {
		const { repo } = makeGroupRepo(root);
		const swarm = bootSwarm(root, repo, { "swarm-state": undefined });
		await swarm.start();
		expect(sendInput(swarm, "/swarm Fix the failing tests")).toBeUndefined();
		await swarm.command("swarm", "Fix the failing tests");
		expect(swarm.messages).toEqual([{ text: "Fix the failing tests", options: undefined }]);
		expect(sendInput(swarm, "/swarm /review")).toBeUndefined();
		await swarm.command("swarm", "/review");
		expect(swarm.messages.at(-1)).toEqual({ text: "/review", options: undefined });
		await swarm.command("swarm", "off");
	}));
