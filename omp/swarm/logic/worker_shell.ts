import { createHash } from "crypto";
import * as fs from "fs";
import * as os from "os";
import * as path from "path";
import type { GuardResult } from "./multi_guard";

const BWRAP = "/usr/bin/bwrap";
const PRIVATE_HOME = "/run/swarm-home";
const PRIVATE_BIN = "/run/swarm-bin";
const DOCKER_SOCKET = "/run/docker.sock";
const SYSTEM_PATH = ["/usr/local/bin", "/usr/bin", "/bin"];
const SYSTEM_DIRS = ["/bin", "/sbin", "/lib", "/lib32", "/lib64", "/libx32"];
const RESERVED_DIRS = ["/usr", ...SYSTEM_DIRS, "/dev", "/proc", "/sys", "/etc", "/run", "/var/run"];
const NETWORK_FILES = [
	"/etc/hosts", "/etc/resolv.conf",
	"/etc/ssl/cert.pem", "/etc/ssl/certs/ca-certificates.crt",
	"/etc/pki/tls/certs/ca-bundle.crt", "/etc/pki/tls/certs/ca-bundle.trust.crt",
];
const SHARED_GIT_ENTRIES = ["HEAD", "objects", "refs", "reftable", "config", "packed-refs", "shallow", "info", "logs"];

function hostConfigMounts(args: string[]): void {
	const home = os.homedir();
	const glabConfig = path.join(process.env.XDG_CONFIG_HOME || path.join(home, ".config"), "glab-cli");
	if (fs.statSync(glabConfig, { throwIfNoEntry: false })?.isDirectory()) {
		args.push("--dir", `${PRIVATE_HOME}/.config`, "--ro-bind", glabConfig, `${PRIVATE_HOME}/.config/glab-cli`);
	}
	const gitconfig = path.join(home, ".gitconfig");
	if (fs.statSync(gitconfig, { throwIfNoEntry: false })?.isFile()) {
		args.push("--ro-bind", gitconfig, `${PRIVATE_HOME}/.gitconfig`);
	}
}

function block(reason: string): GuardResult {
	return { action: "block", reason: `swarm: ${reason}` };
}

function inside(candidate: string, root: string): boolean {
	return candidate === root || candidate.startsWith(root + "/");
}

function projectLocation(dir: string): boolean {
	return dir !== "/" && dir !== "/tmp" && dir !== "/var/tmp" &&
		!RESERVED_DIRS.some((reserved) => inside(dir, reserved) || inside(reserved, dir));
}

function absoluteFrom(base: string, location: string): string {
	// Do not normalize `..` before the kernel resolves preceding symlinks.
	return path.isAbsolute(location) ? location : `${base}/${location}`;
}

function readGitLink(file: string, prefix = ""): string | undefined {
	const stat = fs.lstatSync(file);
	if (!stat.isFile() || stat.size > 8192) return;
	const contents = fs.readFileSync(file, "utf8").replace(/\r?\n$/, "");
	if (!contents.startsWith(prefix)) return;
	const name = contents.slice(prefix.length);
	if (!name || /[\0\r\n]/.test(name)) return;
	const target = absoluteFrom(path.dirname(file), name);
	const real = fs.realpathSync.native(target);
	// Git will follow these same paths inside the mount namespace, without host symlinks.
	if (real === path.resolve(target)) return real;
}

function hasGitStorage(dir: string): boolean {
	return fs.lstatSync(path.join(dir, "HEAD")).isFile() &&
		fs.lstatSync(path.join(dir, "objects")).isDirectory() &&
		fs.lstatSync(path.join(dir, "refs")).isDirectory();
}

function gitMounts(root: string, args: string[]): boolean {
	const marker = path.join(root, ".git");
	const stat = fs.lstatSync(marker);
	if (stat.isDirectory()) {
		if (!hasGitStorage(marker)) return false;
		args.push("--ro-bind", marker, marker);
		const registrations = path.join(marker, "worktrees");
		if (fs.lstatSync(registrations, { throwIfNoEntry: false })?.isDirectory()) {
			args.push("--tmpfs", registrations, "--remount-ro", registrations);
		}
		return true;
	}
	if (!stat.isFile()) return false;

	// A linked worktree may point outside its root, but only its exact registration and
	// the shared Git store belong in the sandbox, not the common checkout or other registrations.
	const gitDir = readGitLink(marker, "gitdir: ");
	if (!gitDir || !projectLocation(gitDir)) return false;
	const common = readGitLink(path.join(gitDir, "commondir"));
	if (!common || !projectLocation(common) || inside(common, root) || inside(root, common) ||
		path.dirname(gitDir) !== path.join(common, "worktrees") ||
		readGitLink(path.join(gitDir, "gitdir")) !== marker ||
		!fs.lstatSync(path.join(gitDir, "HEAD")).isFile() || !hasGitStorage(common)) return false;

	args.push("--ro-bind", marker, marker, "--tmpfs", common);
	for (const name of SHARED_GIT_ENTRIES) {
		const entry = path.join(common, name);
		const stat = fs.lstatSync(entry, { throwIfNoEntry: false });
		if (stat?.isDirectory() || stat?.isFile()) args.push("--ro-bind", entry, entry);
	}
	args.push("--ro-bind", gitDir, gitDir, "--remount-ro", common);
	return true;
}

function resolveBun(dir: string): string | undefined {
	if (!path.isAbsolute(dir)) return;
	try {
		const real = fs.realpathSync.native(`${dir}/bun`);
		if (!fs.lstatSync(real).isFile()) return;
		fs.accessSync(real, fs.constants.X_OK);
		return real;
	} catch {
		// Bun is optional; never invoke a host runtime manager to find it.
	}
}

function externalBun(): string | undefined {
	for (const dir of SYSTEM_PATH) {
		const bin = resolveBun(dir);
		if (bin && (inside(bin, "/usr") || inside(bin, "/bin"))) return;
	}
	for (const dir of (process.env.PATH ?? "").split(":")) {
		const bin = resolveBun(dir);
		if (!bin || path.basename(bin) !== "bun") continue;
		try {
			const fd = fs.openSync(bin, fs.constants.O_RDONLY | fs.constants.O_NOFOLLOW | fs.constants.O_NONBLOCK);
			try {
				// Only project a native executable, not a shell shim that needs its home installation.
				const header = Buffer.allocUnsafe(4);
				if (fs.readSync(fd, header, 0, header.length, 0) === 4 && header.readUInt32BE() === 0x7f454c46) return bin;
			} finally {
				fs.closeSync(fd);
			}
		} catch {
			// An unreadable or removed optional executable is not eligible.
		}
	}
}

function shellWord(value: string): string {
	return `'${value.replaceAll("'", "'\\''")}'`;
}

const WRAPPER_HEAD = [
	"--die-with-parent", "--new-session", "--unshare-all", "--unshare-user", "--disable-userns", "--share-net", "--clearenv",
];
const WRAPPER_TAIL = ["--", "/bin/bash", "--noprofile", "--norc", "-c"];
const NESTED_BWRAP = "this worker shell is already isolated by Bubblewrap; run plain commands without /usr/bin/bwrap.";

/** Split a command written only with spaces, single quotes and backslash escapes; null for anything else. */
function shellWords(command: string): string[] | null {
	const words: string[] = [];
	let i = 0;
	while (i < command.length) {
		while (command[i] === " ") i++;
		if (i >= command.length) break;
		const begin = i;
		let word = "";
		while (i < command.length && command[i] !== " ") {
			if (command[i] === "'") {
				const close = command.indexOf("'", i + 1);
				if (close < 0) return null;
				word += command.slice(i + 1, close);
				i = close + 1;
			} else if (command[i] === "\\") {
				if (++i >= command.length) return null;
				word += command[i++];
			} else if (command[i] === '"' || command[i] === "`" || command[i] === "$") {
				return null;
			} else {
				word += command[i++];
			}
		}
		if (i === begin) return null;
		words.push(word);
	}
	return words;
}

/** omp records the hook's rewritten input as the model-visible tool call, so a worker can echo our wrapper back. */
function unwrapWorkerWrapper(command: string): { command: string; cwd?: string } | "block" | null {
	if (command !== BWRAP && !command.startsWith(`${BWRAP} `)) return null;
	const words = shellWords(command);
	if (!words || words[0] !== BWRAP) return "block";
	if (words.slice(1, 1 + WRAPPER_HEAD.length).join("\0") !== WRAPPER_HEAD.join("\0")) return "block";
	const tail = words.slice(-(WRAPPER_TAIL.length + 1));
	if (tail.slice(0, -1).join("\0") !== WRAPPER_TAIL.join("\0")) return "block";
	const chdir = words.indexOf("--chdir");
	return { command: tail[tail.length - 1], cwd: chdir >= 0 ? words[chdir + 1] : undefined };
}

/** Only the caller's authorized Git worktree is eligible for a worker shell. */
export function isolateWorkerShell(input: Record<string, unknown>, worktree: string, readOnly: boolean): GuardResult {
	if (process.platform !== "linux") return block("worker bash requires Linux Bubblewrap.");
	try {
		fs.accessSync(BWRAP, fs.constants.X_OK);
	} catch {
		return block("worker bash requires /usr/bin/bwrap; host execution is disabled.");
	}
	const { command, cwd, timeout } = input;
	if (typeof command !== "string" || !command || command.includes("\0")) return block("invalid worker bash command.");
	if (cwd != null && typeof cwd !== "string") return block("worker bash cwd must be a directory inside its worktree.");

	// A nested Bubblewrap cannot create another user namespace (--disable-userns leaves it at ENOSPC);
	// re-shell the script the echo carried instead of wrapping the wrapper again.
	let script = command;
	let echoedCwd: string | undefined;
	for (let depth = 0; ; depth++) {
		if (script !== BWRAP && !script.startsWith(`${BWRAP} `)) break;
		const next = unwrapWorkerWrapper(script);
		if (!next || next === "block" || depth >= 8) return block(NESTED_BWRAP);
		script = next.command;
		echoedCwd ??= next.cwd;
	}

	let root: string;
	let identity: string;
	let actualCwd: string;
	try {
		if (!path.isAbsolute(worktree)) return block("worker bash needs a bound Git worktree.");
		root = fs.realpathSync.native(worktree);
		const stat = fs.lstatSync(root, { bigint: true });
		if (root !== path.resolve(worktree) || !projectLocation(root) || !stat.isDirectory()) {
			return block("worker bash needs a bound Git worktree.");
		}
		identity = `${stat.dev}:${stat.ino}:${root}`;
	} catch {
		return block("worker bash needs a bound Git worktree.");
	}
	try {
		const requestedCwd = cwd || echoedCwd;
		actualCwd = requestedCwd ? fs.realpathSync.native(absoluteFrom(root, requestedCwd)) : root;
		if (!inside(actualCwd, root) || (actualCwd !== root && !fs.statSync(actualCwd).isDirectory())) {
			return block("worker bash cwd must be a directory inside its worktree.");
		}
	} catch {
		return block("worker bash cwd must be a directory inside its worktree.");
	}

	const args = [
		"--die-with-parent", "--new-session", "--unshare-all", "--unshare-user", "--disable-userns", "--share-net",
		"--clearenv", "--proc", "/proc", "--dev", "/dev", "--tmpfs", "/tmp", "--tmpfs", "/var/tmp",
		"--tmpfs", PRIVATE_HOME, "--ro-bind", "/usr", "/usr",
	];
	for (const dir of SYSTEM_DIRS) args.push("--ro-bind-try", dir, dir);
	try {
		args.push(readOnly ? "--ro-bind" : "--bind", root, root);
		if (!gitMounts(root, args)) return block("worker bash requires verified Git worktree metadata.");
		for (const file of NETWORK_FILES) {
			if (fs.statSync(file, { throwIfNoEntry: false })?.isFile()) args.push("--ro-bind", file, file);
		}
		hostConfigMounts(args);
		if (fs.lstatSync(DOCKER_SOCKET, { throwIfNoEntry: false })?.isSocket()) {
			// Deliberate Docker use reaches the daemon; the socket mount isn't an API sandbox.
			args.push("--ro-bind", DOCKER_SOCKET, DOCKER_SOCKET);
		}
	} catch {
		return block("could not verify the worker bash mounts; host execution is disabled.");
	}

	const bun = externalBun();
	if (bun) args.push("--ro-bind", bun, `${PRIVATE_BIN}/bun`);
	const searchPath = bun ? `${PRIVATE_BIN}:${SYSTEM_PATH.join(":")}` : SYSTEM_PATH.join(":");
	const projectId = createHash("sha256").update(identity).digest("hex").slice(0, 24);
	args.push(
		"--symlink", "../run", "/var/run",
		"--setenv", "PATH", searchPath, "--setenv", "HOME", PRIVATE_HOME,
		"--setenv", "TMPDIR", "/tmp", "--setenv", "LANG", "C.UTF-8",
		"--setenv", "GIT_CONFIG_NOSYSTEM", "1", "--setenv", "GIT_OPTIONAL_LOCKS", "0",
		"--setenv", "GIT_NO_LAZY_FETCH", "1", "--setenv", "GIT_TERMINAL_PROMPT", "0",
		"--setenv", "GIT_CONFIG_COUNT", "1",
		"--setenv", "GIT_CONFIG_KEY_0", "credential.helper",
		"--setenv", "GIT_CONFIG_VALUE_0", "!glab auth git-credential",
		"--setenv", "COMPOSE_PROJECT_NAME", `swarm-${projectId}`,
		"--chdir", actualCwd, "--", "/bin/bash", "--noprofile", "--norc", "-c", script,
	);
	// The host shell sees a fixed executable and literal arguments, never the worker's script as code.
	const rewritten: Record<string, unknown> = { command: `${BWRAP} ${args.map(shellWord).join(" ")}` };
	if (typeof timeout === "number" && Number.isFinite(timeout) && timeout >= 0) rewritten.timeout = timeout;
	return { action: "input", input: rewritten };
}
