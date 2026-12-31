import { randomUUID } from "crypto";
import * as fs from "fs";
import * as path from "path";
import { GOAL_SNAPSHOT_MAX_BYTES, parseGoalSnapshot } from "./goal_snapshot";
import { projectGoal, type GoalProjectionInput } from "./goal_projection";
import { removeOwned, type StandaloneViewer } from "./standalone_viewer";
import { MIN_WRITE_GAP_MS } from "./types";

/** Independent latest-value channel. Neither native state nor a previous frame is a projection input. */
export class GoalWriter {
	private file?: string;
	private seq = 0;
	private timer?: NodeJS.Timeout;
	private lastWrite = 0;
	private warned = false;
	private owner?: fs.Stats;

	constructor(statePath: string, private readonly capture: (now: number, terminal: boolean) => GoalProjectionInput,
		private readonly warn: () => void, private readonly viewer?: StandaloneViewer) {
		const target = viewer?.statePath ?? statePath;
		if (/^[a-f\d]{8,64}\.json$/i.test(path.basename(target))) this.file = target.slice(0, -5) + ".goal-v1.json";
	}

	dirty() {
		if (!this.file || this.timer) return;
		const gap = Date.now() - this.lastWrite;
		if (gap >= MIN_WRITE_GAP_MS) return this.flush();
		this.timer = setTimeout(() => this.flush(), MIN_WRITE_GAP_MS - Math.max(0, gap));
	}

	flush(terminal = false) {
		clearTimeout(this.timer);
		this.timer = undefined;
		if (terminal && this.viewer) {
			this.viewer.release();
			if (this.file && this.owner) removeOwned(this.file, this.owner);
			this.file = undefined;
			return;
		}
		if (!this.file) return;
		const file = this.file;
		if (terminal) this.file = undefined;
		const dir = path.dirname(file);
		const now = this.lastWrite = Date.now();
		let temp: string | undefined;
		try {
			const stat = fs.lstatSync(dir);
			if (!stat.isDirectory() || stat.uid !== process.getuid?.() || (stat.mode & 0o077) || fs.realpathSync(dir) !== dir) {
				throw new Error("non-private state directory");
			}
			const data = Buffer.from(JSON.stringify(projectGoal(this.capture(now, terminal), this.seq + 1)));
			if (data.byteLength > GOAL_SNAPSHOT_MAX_BYTES || !parseGoalSnapshot(data)) throw new Error("invalid projection");
			const sibling = `${file}.${randomUUID()}.tmp`;
			const fd = fs.openSync(sibling, "wx", 0o600);
			temp = sibling;
			let next: fs.Stats;
			try {
				fs.writeFileSync(fd, data);
				next = fs.fstatSync(fd);
			} finally { fs.closeSync(fd); }
			if (this.owner) {
				const prior = fs.lstatSync(file, { throwIfNoEntry: false });
				if (prior?.ino !== this.owner.ino || prior.dev !== this.owner.dev) {
					this.file = undefined;
					throw new Error("projection ownership changed");
				}
				fs.renameSync(temp, file);
			} else {
				// A stale session cannot re-open or replace another launch's endpoint.
				fs.linkSync(temp, file);
				fs.unlinkSync(temp);
			}
			this.owner = next;
			this.seq++;
			if (this.seq === 1) this.viewer?.publish();
		} catch {
			if (temp) try { fs.unlinkSync(temp); } catch { /* never remove a sibling we didn't create */ }
			if (!this.warned) this.warn();
			this.warned = true;
		}
	}
}
