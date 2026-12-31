import { expect, test } from "bun:test";
import { glabInvocationAllowed, parseGlabCommand } from "./glab_bridge";

test("parses a standalone read-only glab call and a head filter", () => {
	expect(parseGlabCommand("glab issue view 5 --comments --repo https://git.example.com/g/p")).toMatchObject({
		kind: "glab",
		argv: ["glab", "issue", "view", "5", "--comments", "--repo", "https://git.example.com/g/p"],
	});
	expect(parseGlabCommand("glab mr diff 8 2>&1 | head -n 80")).toMatchObject({
		kind: "glab",
		argv: ["glab", "mr", "diff", "8"],
		filter: { kind: "head", lines: 80 },
	});
	expect(parseGlabCommand("git status")).toEqual({ kind: "none" });
});

test("rejects glab chained with other shell commands", () => {
	expect(parseGlabCommand("glab issue view 5 && pwd")).toMatchObject({ kind: "unsupported" });
	expect(parseGlabCommand("cd /repo && glab issue view 5")).toMatchObject({ kind: "unsupported" });
	expect(parseGlabCommand("glab issue view 5 | grep foo")).toMatchObject({ kind: "unsupported" });
});

test("brokers root and nested help without invoking the documented command", () => {
	for (const [command, target] of [
		["glab --help", ""],
		["glab -h", ""],
		["glab help mr note draft publish", "mr note draft publish"],
		["glab mr note draft publish --help", "mr note draft publish"],
		["glab mr note draft publish -h", "mr note draft publish"],
		["glab api --help", "api"],
	] as const) {
		expect(glabInvocationAllowed(command.split(" "))).toEqual({ allow: true });
		expect(parseGlabCommand(command)).toMatchObject({
			kind: "glab",
			argv: ["glab", "help", ...(target ? target.split(" ") : [])],
		});
	}
	expect(parseGlabCommand("glab api --help | head -n 2")).toEqual({
		kind: "glab", argv: ["glab", "help", "api"], filter: { kind: "head", lines: 2 },
	});
});

test("refuses ambiguous help flags and keeps output flags blocked even on help", () => {
	for (const argv of [
		["glab", "issue", "create", "--title", "--help"],
		["glab", "mr", "merge", "8", "--", "--help"],
		["glab", "api", "--method", "POST", "projects/1/issues", "--help"],
	]) expect(glabInvocationAllowed(argv).allow).toBe(false);
	for (const flag of ["--output", "-o", "--web", "-w"]) {
		expect(glabInvocationAllowed(["glab", "mr", "view", "--help", flag])).toEqual({
			allow: false, reason: expect.stringContaining("output/web"),
		});
	}
});

test("approves only read-only glab invocations", () => {
	for (const argv of [
		["glab", "issue", "view", "5"],
		["glab", "mr", "diff", "8"],
		["glab", "mr", "list"],
		["glab", "ci", "trace", "123"],
		["glab", "auth", "status"],
		["glab", "api", "projects/1/issues"],
		["glab", "api", "--method", "GET", "projects/1/issues"],
		["glab", "--version"],
	]) expect(glabInvocationAllowed(argv)).toEqual({ allow: true });
	for (const argv of [
		["glab", "issue", "create", "--title", "x"],
		["glab", "mr", "merge", "8"],
		["glab", "api", "--method", "POST", "projects/1/issues"],
		["glab", "api", "-X", "DELETE", "projects/1/issues/1"],
		["glab", "api", "-f", "title=x", "projects/1/issues"],
		["glab", "mr", "view", "8", "--output", "/tmp/out"],
		["glab", "mr", "view", "8", "--web"],
		["git", "status"],
	]) expect(glabInvocationAllowed(argv).allow).toBe(false);
});
