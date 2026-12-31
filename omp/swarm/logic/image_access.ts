import { createHash } from "crypto";
import * as fs from "fs";
import * as path from "path";

/** Model-facing structured image block from an omp user message. */
export type SwarmImageContent = {
	type: "image";
	data: string;
	mimeType: string;
};

/** One image captured from the active standalone request. */
export type SwarmImageEntry = {
	/** 1-based delivery order in its user message. */
	index: number;
	/** Wire token bound by omp (`$$IMGn$$`). */
	token: string;
	/** The chip file and the clipboard's local:// URL can both identify the same image. */
	sources: readonly string[];
	/** Private snapshot of the real image bytes, mode 0600. */
	snapshot: string;
};

/** Bounded image references carried in a worker policy. */
export type WorkerImageRef = {
	token: string;
	keys: readonly string[];
	snapshot: string;
};

// Keep long source paths out of the bounded worker relay. They are lookup keys, never read targets.
function sourceKey(source: string) {
	return createHash("sha256").update(source).digest("base64url");
}

export type ImageReadResult =
	| { ok: true; snapshot: string }
	| { ok: false; kind: "token"; reason: string }
	| { ok: false; kind: "none" };

const MAX_IMAGES = 32;
const TOKEN_RE = /^\$\$IMG([1-9][0-9]*)\$\$$/;
const MARKER_RE = /<IMG\s+id="([1-9]\d*)"(?:\s+[a-z][a-z0-9_-]*="[^"]*")*\/>|\[Image #([1-9]\d*)(?:,[^\]\n]*)?\](?: attachment:\/\/\d+)?/g;

export function isSwarmImage(value: unknown): value is SwarmImageContent {
	return typeof value === "object" && value !== null && !Array.isArray(value)
		&& "type" in value && value.type === "image"
		&& "data" in value && typeof value.data === "string"
		&& "mimeType" in value && typeof value.mimeType === "string";
}

/** Source path from the structured image attachment tag, never from prompt text. */
export function imageSourcePath(image: unknown): string | undefined {
	if (typeof image !== "object" || image === null) return;
	for (const symbol of Object.getOwnPropertySymbols(image)) {
		if (symbol.description !== "image.attachmentSource") continue;
		const value = Object.getOwnPropertyDescriptor(image, symbol)?.value;
		if (typeof value !== "object" || value === null) continue;
		if (!("kind" in value) || value.kind !== "image" || !("path" in value) || typeof value.path !== "string" || !value.path) continue;
		return value.path;
	}
	if ("sourcePath" in image && typeof image.sourcePath === "string" && image.sourcePath) return image.sourcePath;
}

function imageExtension(mimeType: string): string {
	switch (mimeType.split(";", 1)[0]!.trim().toLowerCase()) {
		case "image/png": return "png";
		case "image/jpeg":
		case "image/jpg": return "jpg";
		case "image/webp": return "webp";
		case "image/gif": return "gif";
		case "image/svg+xml": return "svg";
		case "image/avif": return "avif";
		default: return "img";
	}
}

/** Snapshot the real structured image bytes into a private standalone directory. */
export function snapshotImages(stateDir: string | undefined, images: readonly unknown[] | undefined): SwarmImageEntry[] {
	if (!stateDir || !images?.length) return [];
	let dir: string;
	try {
		dir = fs.mkdtempSync(path.join(fs.realpathSync(stateDir), "images-"));
	} catch {
		return [];
	}
	const entries: SwarmImageEntry[] = [];
	for (let index = 0; index < images.length && entries.length < MAX_IMAGES; index++) {
		const raw = images[index];
		if (!isSwarmImage(raw)) continue;
		if (!raw.data) continue;
		const snapshot = path.join(dir, `${index + 1}.${imageExtension(raw.mimeType)}`);
		try {
			fs.writeFileSync(snapshot, raw.data, { encoding: "base64", flag: "wx", mode: 0o600 });
		} catch {
			continue;
		}
		const source = imageSourcePath(raw);
		entries.push({
			index: index + 1,
			token: `$$IMG${index + 1}$$`,
			sources: source ? [source] : [],
			snapshot,
		});
	}
	return entries;
}

/** Strip only image markers for the structured images actually attached. */
export function stripImageMarkers(text: string, imageCount: number): string {
	if (!imageCount || !text) return text;
	return text.replace(MARKER_RE, (marker, tag: string | undefined, legacy: string | undefined) => {
		const n = Number(tag ?? legacy);
		return Number.isSafeInteger(n) && n >= 1 && n <= imageCount ? "" : marker;
	});
}

export function workerImageRefs(entries: readonly SwarmImageEntry[]): WorkerImageRef[] {
	return entries.map(({ token, sources, snapshot }) => ({ token, keys: sources.map(sourceKey), snapshot }));
}

function checkedSnapshot(entry: WorkerImageRef | SwarmImageEntry): string | undefined {
	try {
		const stat = fs.lstatSync(entry.snapshot);
		if (!stat.isFile() || stat.size === 0 || (stat.mode & 0o077) || fs.realpathSync(entry.snapshot) !== entry.snapshot) return;
		return entry.snapshot;
	} catch {
		return;
	}
}

/** Resolve only exact assigned tokens or exact registered sources; never directory scopes. */
export function resolveImageRead(rawPath: unknown, allowed: readonly (WorkerImageRef | SwarmImageEntry)[] | undefined): ImageReadResult {
	if (typeof rawPath !== "string") return { ok: false, kind: "none" };
	const candidate = rawPath.trim();
	if (!candidate) return { ok: false, kind: "none" };
	if (TOKEN_RE.test(candidate)) {
		const entry = allowed?.find(item => item.token === candidate);
		if (!entry) return { ok: false, kind: "token", reason: `swarm: image reference ${candidate} is not assigned to this task.` };
		const snapshot = checkedSnapshot(entry);
		return snapshot
			? { ok: true, snapshot }
			: { ok: false, kind: "token", reason: `swarm: image reference ${candidate} is not available.` };
	}
	if (!allowed?.length || !(path.isAbsolute(candidate) || candidate.startsWith("local://"))) return { ok: false, kind: "none" };
	let key: string | undefined;
	const entry = allowed.find(item => "sources" in item ? item.sources.includes(candidate) : item.keys.includes(key ??= sourceKey(candidate)));
	if (!entry) return { ok: false, kind: "none" };
	const snapshot = checkedSnapshot(entry);
	return snapshot ? { ok: true, snapshot } : { ok: false, kind: "none" };
}

function bindNotice(
	entries: readonly SwarmImageEntry[],
	index: unknown,
	ref: unknown,
	source?: string,
): readonly SwarmImageEntry[] {
	if (typeof index !== "number" || typeof ref !== "number" || !Number.isSafeInteger(index) || !Number.isSafeInteger(ref)) return entries;
	if (index < 1 || ref < 1) return entries;
	const current = entries.find(entry => entry.index === index);
	if (!current) return entries;
	const sources = source && !current.sources.includes(source) ? [...current.sources, source] : current.sources;
	const token = `$$IMG${ref}$$`;
	if (current.token === token && current.sources === sources) return entries;
	const next = { ...current, token, sources };
	return entries.map(entry => entry === current ? next : entry);
}

/** Active standalone images plus their exact attempt bindings. */
export class SwarmImageStore {
	private active: readonly SwarmImageEntry[] = [];
	private offset = 0;

	constructor(private readonly stateDir: () => string | undefined) {}

	reset(): void {
		this.active = [];
		this.offset = 0;
	}

	activeImages(): readonly SwarmImageEntry[] {
		return this.active;
	}

	capture(images: readonly unknown[] | undefined): readonly SwarmImageEntry[] {
		this.offset = 0;
		this.active = snapshotImages(this.stateDir(), images);
		return this.active;
	}

	bindNotice(details: unknown): void {
		if (typeof details !== "object" || details === null || Array.isArray(details)) return;
		const source = "path" in details && typeof details.path === "string" ? details.path : undefined;
		const index = "index" in details ? details.index : undefined;
		const ref = "ref" in details ? details.ref : undefined;
		if (typeof index === "number") this.active = bindNotice(this.active, this.offset + index, ref, source);
	}

	bindUser(rich: unknown, content: unknown): void {
		if (!this.active.length) return;
		let next = this.active;
		const visit = (value: unknown): void => {
			if (Array.isArray(value)) {
				for (const item of value) visit(item);
				return;
			}
			if (typeof value !== "object" || value === null) return;
			if ("type" in value && value.type === "image") {
				const n = "n" in value ? value.n : undefined;
				const ref = "ref" in value ? value.ref : undefined;
				const link = "link" in value ? value.link : undefined;
				if (typeof n === "number") next = bindNotice(next, this.offset + n, ref, typeof link === "string" ? link : undefined);
			}
			if ("content" in value) visit(value.content);
		};
		visit(rich);
		this.active = next;
		// before_agent_start flattens a queued batch. Notice and chip numbers restart per message.
		if (Array.isArray(content)) for (const block of content) if (block?.type === "image") this.offset++;
	}
}
