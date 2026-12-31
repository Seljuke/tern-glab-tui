import { randomUUID } from "crypto";
import * as fs from "fs";
import * as os from "os";
import * as path from "path";

function privateDirectory(dir: string, uid: number) {
	fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
	const stat = fs.lstatSync(dir);
	return stat.isDirectory() && stat.uid === uid && !(stat.mode & 0o077);
}

export function removeOwned(file: string, owner: fs.Stats) {
	try {
		const current = fs.lstatSync(file);
		if (current.dev === owner.dev && current.ino === owner.ino) fs.unlinkSync(file);
	} catch { /* Missing or inaccessible: never clean up by directory or prefix. */ }
}

export type StandaloneViewer = {
	statePath: string;
	publish(): void;
	release(): void;
};

/** Discovery only. Tern verifies the live PTY owner and grants its own one-use viewer binding. */
export function standaloneViewer(env: NodeJS.ProcessEnv = process.env): StandaloneViewer | undefined {
	const raw = env.TERN_PANE || env.TERN_WINDOW_PANE;
	const pane = Number(raw);
	const window = env.TERN_WINDOW_KEY ?? "";
	if (process.platform !== "linux" || !raw || !/^[1-9]\d*$/.test(raw) || !Number.isSafeInteger(pane)
		|| !/^\d{0,16}$/.test(window)) return;
	try {
		const root = env.TERN_CONFIG_DIR || path.join(env.XDG_STATE_HOME || path.join(os.homedir(), ".local/state"), "tern");
		const data = path.join(root, "plugin-data", "tern-glab-tui");
		const uid = process.getuid?.();
		const plugin = fs.lstatSync(data);
		if (uid === undefined || !plugin.isDirectory() || plugin.uid !== uid || (plugin.mode & 0o022) || fs.realpathSync(data) !== data) return;
		const base = path.join(data, "standalone");
		const dir = path.join(base, "swarm");
		// The ordinary viewer VM handoff and dismissal records share a private directory.
		if (!privateDirectory(path.join(data, "swarm"), uid) || !privateDirectory(base, uid) || !privateDirectory(dir, uid)) return;
		// The second field (comm) may itself contain spaces and closing parentheses.
		const stat = fs.readFileSync("/proc/self/stat", "utf8");
		const start = stat.slice(stat.lastIndexOf(") ") + 2).split(" ")[19];
		if (!start || !/^\d+$/.test(start)) return;
		const id = randomUUID().replaceAll("-", "");
		const record = path.join(dir, `pane-${pane}.json`);
		let owner: fs.Stats | undefined;
		return {
			statePath: path.join(dir, `${id}.json`),
			publish() {
				// A pane may be reused after a crash. Replace its slot only after the first valid frame.
				const temp = `${record}.${id}.tmp`;
				const fd = fs.openSync(temp, "wx", 0o600);
				try {
					const file = fs.fstatSync(fd);
					fs.writeFileSync(fd, JSON.stringify({ v: 1, id, pane, pid: process.pid, start, window }));
					fs.renameSync(temp, record);
					owner = file;
				} finally {
					fs.closeSync(fd);
					if (!owner) fs.unlinkSync(temp);
				}
			},
			release() {
				if (owner) removeOwned(record, owner);
				owner = undefined;
			},
		};
	} catch { return; } // The optional viewer must not prevent starting a chat.
}
