import { mkdir } from "node:fs/promises";
import { join } from "node:path";

const root = import.meta.dir;

async function notices() {
	const lock = Bun.JSONC.parse(await Bun.file(join(root, "bun.lock")).text());
	const credits = ["/*! Third-party notices"];
	for (const name of Object.keys(lock.packages).sort()) {
		if (name.startsWith("@types/")) continue;
		const dir = join(root, "node_modules", name);
		const { version } = await Bun.file(join(dir, "package.json")).json();
		const license = Bun.file(join(dir, "LICENSE"));
		credits.push(`\n${name} ${version}`);
		credits.push(await (await license.exists() ? license : Bun.file(join(dir, "LICENSE.md"))).text());
	}
	return credits.join("\n") + "\n*/\n";
}

export async function buildGoalViewer(outDir: string): Promise<void> {
	const [browser, server, licenses] = await Promise.all([
		Bun.build({
			entrypoints: [join(root, "main.tsx")], target: "browser", format: "esm", minify: true,
			define: { "process.env.NODE_ENV": JSON.stringify("production") },
		}),
		Bun.build({ entrypoints: [join(root, "server.ts")], target: "node", format: "esm", minify: true }),
		notices(),
	]);
	const js = browser.outputs.find(asset => asset.path.endsWith(".js"));
	const css = browser.outputs.find(asset => asset.path.endsWith(".css"));
	const service = server.outputs[0];
	if (!browser.success || !server.success || browser.outputs.length !== 2 || server.outputs.length !== 1
		|| !js?.size || !css?.size || !service?.size) throw new Error("Incomplete offline viewer bundle");
	await mkdir(outDir, { recursive: true });
	await Promise.all([
		Bun.write(join(outDir, "app.js"), new Blob([licenses, js])),
		Bun.write(join(outDir, "app.css"), css),
		Bun.write(join(outDir, "index.html"), Bun.file(join(root, "index.html"))),
		Bun.write(join(outDir, "a73bd4e1.mjs"), service),
	]);
}

if (import.meta.main) await buildGoalViewer(join(root, "dist"));
