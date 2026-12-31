import { describe, expect, test } from "bun:test";
import { unsafeCleanupReason } from "./command_safety";

describe("Swarm cleanup advice", () => {
	test("stop by child handle, never by a shared name, port or process group", () => {
		for (const command of [
			"pkill -f 'server.mjs|server-sem.mjs|api.mjs'",
			"cd packages/ui && /usr/bin/pkill node || true",
			"test -f pid; killall node", "fuser -k 3000/tcp", "kill -TERM 0",
			"kill -9 $(lsof -ti :3000)", "pgrep node | xargs kill",
		]) expect(unsafeCleanupReason(command)).toContain("PID");
	});

	test("shared daemon and irreversible checkout cleanup require narrower targets", () => {
		for (const command of ["docker system prune -af", "docker volume prune", "docker rm -f $(docker ps -aq)",
			"docker compose down --volumes", "docker-compose down -v"]) {
			expect(unsafeCleanupReason(command)).toContain("Docker");
		}
		for (const command of ["git clean -fdx", "git reset --hard HEAD", "rm -rf ./*"]) {
			expect(unsafeCleanupReason(command)).toContain("worktree");
		}
	});

	test("leave precise cleanup, dry runs, code searches and quoted examples usable", () => {
		for (const command of [
			'node app.js & child=$!; trap \'kill "$child"\' EXIT; wait "$child"', 'kill -TERM "$child"',
			"git clean -ndx", "git diff --stat", "rm -rf -- .test-output/own-run", "docker compose ps",
			"docker compose down", "docker stop $my_container", "docker version", "pkill --help",
			"rg 'pkill|killall|docker system prune'", "printf '%s' 'start; pkill -f example'", 'echo "example: git clean -fdx"',
		]) expect(unsafeCleanupReason(command)).toBeUndefined();
	});
});
