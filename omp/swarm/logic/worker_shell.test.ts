import { expect, test } from "bun:test";
import { execFile, spawn, spawnSync } from "child_process";
import * as fs from "fs";
import { createServer } from "net";
import * as os from "os";
import * as path from "path";
import { isolateWorkerShell } from "./worker_shell";

const hostEnv = { PATH: "/usr/bin:/bin" };
const canIsolate = process.platform === "linux" && fs.existsSync("/usr/bin/bwrap");
const isolationTest = canIsolate ? test : test.skip;

function git(cwd: string, ...args: string[]): void {
	const result = spawnSync("/usr/bin/git", args, {
		cwd,
		env: { ...hostEnv, GIT_CONFIG_GLOBAL: "/dev/null", GIT_CONFIG_NOSYSTEM: "1" },
		encoding: "utf8",
		timeout: 3000,
	});
	if (result.status !== 0) throw new Error(result.stderr || String(result.error));
}

async function fixture(run: (root: string, worktree: string) => void | Promise<void>): Promise<void> {
	const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "sw-worker-shell-")));
	try {
		const worktree = path.join(root, "worker's checkout");
		fs.mkdirSync(worktree);
		git(worktree, "init", "-qb", "main");
		await run(root, worktree);
	} finally {
		fs.rmSync(root, { recursive: true, force: true });
	}
}

function sandboxInput(worktree: string, input: Record<string, unknown>, readOnly = false) {
	const result = isolateWorkerShell(input, worktree, readOnly);
	if (result.action !== "input") throw new Error(result.action === "block" ? result.reason : "expected sandboxing");
	return result.input;
}

function run(worktree: string, command: string, options: {
	cwd?: string;
	readOnly?: boolean;
	env?: NodeJS.ProcessEnv;
} = {}): string {
	const input = sandboxInput(worktree, { command, cwd: options.cwd }, options.readOnly);
	const result = spawnSync("/bin/bash", ["--noprofile", "--norc", "-c", String(input.command)], {
		cwd: worktree,
		env: { ...hostEnv, ...options.env },
		encoding: "utf8",
		timeout: 3000,
	});
	if (result.status !== 0) throw new Error(result.stderr || String(result.error));
	return result.stdout;
}

isolationTest("runs the opaque shell script and worktree path without host interpolation", () => fixture((root, worktree) => {
	const marker = path.join(root, "interpolated");
	const data = `--ro-bind / / ' " $(touch "${marker}") \`touch "${marker}"\` ;\nsecond line`;
	const output = run(worktree, `cat <<'PAYLOAD'\n${data}\nPAYLOAD\npwd -P`);
	expect(output).toBe(`${data}\n${worktree}\n`);
	expect(fs.existsSync(marker)).toBe(false);
}));

isolationTest("rejects cwd symlink escapes before lexical dot-dot normalization", () => fixture((root, worktree) => {
	fs.mkdirSync(path.join(root, "other", "nested"), { recursive: true });
	fs.symlinkSync(path.join(root, "other", "nested"), path.join(worktree, "through"));
	fs.mkdirSync(path.join(worktree, "inside"));
	fs.symlinkSync("inside", path.join(worktree, "ok"));
	for (const cwd of ["..", "through", "through/..", "missing", root]) {
		expect(isolateWorkerShell({ command: "true", cwd }, worktree, false).action).toBe("block");
	}
	expect(isolateWorkerShell({ command: "true" }, root, false).action).toBe("block");
	expect(run(worktree, "pwd -P", { cwd: "ok" }).trim()).toBe(path.join(worktree, "inside"));
}));

isolationTest("re-shells an echoed harness Bubblewrap command instead of nesting it", () => fixture((_root, worktree) => {
	const once = String(sandboxInput(worktree, { command: "printf wrapped-once" }).command);
	const echoed = String(sandboxInput(worktree, { command: once }).command);
	expect(echoed).toBe(once);
	expect(run(worktree, echoed)).toBe("wrapped-once");
	expect(run(worktree, String(sandboxInput(worktree, { command: echoed }).command))).toBe("wrapped-once");
}));

isolationTest("refuses an unrelated Bubblewrap invocation inside a worker shell", () => fixture((_root, worktree) => {
	expect(isolateWorkerShell({ command: "/usr/bin/bwrap --unshare-all /bin/true" }, worktree, false)).toEqual({
		action: "block",
		reason: "swarm: this worker shell is already isolated by Bubblewrap; run plain commands without /usr/bin/bwrap.",
	});
}));

isolationTest("exposes the project but not files above it or the host home and temp", () => fixture((root, worktree) => {
	const sentinel = path.join(root, "sentinel");
	const hostTmp = fs.statSync("/tmp", { bigint: true });
	fs.writeFileSync(sentinel, "preserve\n");
	fs.symlinkSync(sentinel, path.join(worktree, "outside"));
	run(worktree, `set -eu
		test ! -e ../sentinel
		test -L outside
		test ! -e outside
		test ! -e "$HOME/sentinel"
		test "$(stat -Lc '%d:%i' "$TMPDIR")" != '${hostTmp.dev}:${hostTmp.ino}'
		test "\${SWARM_TEST_HOST_ONLY-unset}" = unset
		printf local > project-write
		(printf accident > ../sentinel) 2>/dev/null || true`, {
		env: { HOME: root, TMPDIR: root, SWARM_TEST_HOST_ONLY: "set" },
	});
	expect(fs.readFileSync(sentinel, "utf8")).toBe("preserve\n");
	expect(fs.readFileSync(path.join(worktree, "project-write"), "utf8")).toBe("local");
}));

isolationTest("keeps read-only projects read-only while tools can use temporary scratch", () => fixture((_root, worktree) => {
	fs.writeFileSync(path.join(worktree, "existing"), "unchanged");
	expect(run(worktree, `set -eu
		if (printf accident > existing) 2>/dev/null; then exit 1; fi
		if (printf accident > new) 2>/dev/null; then exit 1; fi
		scratch=$(mktemp "$TMPDIR/sw-worker-shell.XXXXXX")
		rm -- "$scratch"
		cat existing`, { readOnly: true })).toBe("unchanged");
	expect(fs.existsSync(path.join(worktree, "new"))).toBe(false);
}));

isolationTest("hides a host process while allowing a command to stop its own child", () => fixture((_root, worktree) => {
	const name = `swarm-host-${path.basename(path.dirname(worktree))}`;
	const outside = spawn("/usr/bin/sleep", ["10"], { argv0: name, stdio: "ignore" });
	try {
		expect(outside.pid).toBeDefined();
		expect(run(worktree, `set -eu
			if IFS= read -r -d '' comm 2>/dev/null < /proc/${outside.pid}/cmdline; then
				test "$comm" != '${name}'
			fi
			sleep 2 &
			mine=$!
			kill "$mine"
			status=0
			wait "$mine" || status=$?
			test "$status" -eq 143
			printf scoped`)).toBe("scoped");
	} finally {
		outside.kill();
	}
}));

isolationTest("preserves Git reads without granting normal or linked worktree metadata writes", () => fixture((root, worktree) => {
	fs.writeFileSync(path.join(worktree, "tracked.txt"), "original\n");
	git(worktree, "add", "tracked.txt");
	git(worktree, "-c", "user.name=Fixture", "-c", "user.email=test@example.invalid", "commit", "-qm", "fixture");
	const linked = path.join(root, "linked");
	const sibling = path.join(root, "sibling");
	git(worktree, "worktree", "add", "-qb", "linked", linked);
	git(worktree, "worktree", "add", "-qb", "sibling", sibling);
	for (const checkout of [worktree, linked]) {
		fs.writeFileSync(path.join(checkout, "tracked.txt"), "changed\n");
		expect(run(checkout, `set -eu
			common=$(git rev-parse --path-format=absolute --git-common-dir)
			test ! -e "$common/worktrees/sibling"
			test ! -e ../sibling/tracked.txt
			git status --short
			git diff -- tracked.txt | grep '^+changed$'
			git log -1 --format=%s
			git show HEAD:tracked.txt
			if git add tracked.txt 2>/dev/null; then exit 1; fi`)).toBe(" M tracked.txt\n+changed\nfixture\noriginal\n");
	}
}));

isolationTest("scopes default Compose project identifiers and strips host bash services", () => fixture((root, worktree) => {
	const other = path.join(root, "other");
	fs.mkdirSync(other);
	git(other, "init", "-qb", "main");
	const command = 'printf "%s" "$COMPOSE_PROJECT_NAME"';
	const env = { COMPOSE_PROJECT_NAME: "shared-host-project", DOCKER_HOST: "unix:///private/sock" };
	const id = run(worktree, 'test -z "${DOCKER_HOST+x}" && ' + command, { env });
	expect(id).toMatch(/^[a-z0-9][a-z0-9_-]+$/);
	expect(id).not.toBe(env.COMPOSE_PROJECT_NAME);
	expect(run(worktree, command)).toBe(id);
	expect(run(other, command)).not.toBe(id);

	const input = sandboxInput(worktree, {
		command, timeout: 7, name: "host-service", notify: ".*", pty: true, ready: { port: 1234 },
	});
	expect(input.timeout).toBe(7);
	for (const key of ["name", "notify", "pty", "ready"]) expect(input[key]).toBeFalsy();
}));

if (path.basename(process.execPath) === "bun") {
	isolationTest("keeps standalone Bun usable without mounting its installation directory", () => fixture((_root, worktree) => {
		const bin = path.dirname(fs.realpathSync(process.execPath));
		const oldPath = process.env.PATH;
		process.env.PATH = oldPath ? `${bin}:${oldPath}` : bin;
		try {
			const privateInstall = bin !== "/bin" && !bin.startsWith("/usr/");
			const hideInstall = privateInstall ? `test ! -d '${bin.replaceAll("'", "'\\''")}'` : "true";
			const version = run(worktree, `set -eu
				${hideInstall}
				test ! -w "$(command -v bun)"
				bun --version`);
			expect(version.trim()).toMatch(/^\d+\.\d+\.\d+/);
		} finally {
			if (oldPath === undefined) delete process.env.PATH;
			else process.env.PATH = oldPath;
		}
	}));
}

isolationTest("preserves local name resolution and access to an already-published TCP port", () => fixture(async (_root, worktree) => {
	const server = createServer((socket) => socket.end("local-port\n"));
	try {
		const listening = Promise.withResolvers<void>();
		server.once("error", listening.reject);
		server.listen(0, "127.0.0.1", listening.resolve);
		await listening.promise;
		const addr = server.address();
		if (!addr || typeof addr === "string") throw new Error("no loopback listener");
		const resolver = fs.statSync("/etc/resolv.conf", { bigint: true, throwIfNoEntry: false });
		const dns = resolver?.isFile() ? `test "$(stat -Lc '%d:%i' /etc/resolv.conf)" = '${resolver.dev}:${resolver.ino}'` : "true";
		const { command } = sandboxInput(worktree, { command: `set -eu
			${dns}
			getent hosts localhost >/dev/null
			cat < /dev/tcp/127.0.0.1/${addr.port}` });
		const output = Promise.withResolvers<string>();
		execFile("/bin/bash", ["--noprofile", "--norc", "-c", String(command)], {
			cwd: worktree, env: hostEnv, encoding: "utf8", timeout: 3000,
		}, (err, stdout) => err ? output.reject(err) : output.resolve(stdout));
		expect(await output.promise).toBe("local-port\n");
	} finally {
		server.close();
	}
}));

isolationTest("binds only the actual Docker socket at Docker's default local path when present", () => fixture((_root, worktree) => {
	const socket = fs.lstatSync("/run/docker.sock", { bigint: true, throwIfNoEntry: false });
	if (socket?.isSocket()) {
		expect(run(worktree, "test -S /var/run/docker.sock && stat -Lc '%d:%i' /var/run/docker.sock").trim())
			.toBe(`${socket.dev}:${socket.ino}`);
	} else {
		run(worktree, "test ! -e /var/run/docker.sock");
	}
}));

if (process.platform === "linux" && !canIsolate) {
	test("does not authorize a host command without Linux Bubblewrap", () => fixture((_root, worktree) => {
		expect(isolateWorkerShell({ command: "true" }, worktree, false).action).toBe("block");
	}));
}
