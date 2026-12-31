import { describe, expect, test } from "bun:test";
import { isValidBranchName } from "./branch_name";

describe("isValidBranchName", () => {
	for (const ok of ["fix/lockfile-cves", "feat/a.b_c", "issue/156", "main", "a"]) {
		test(`valid: ${ok}`, () => {
			expect(isValidBranchName(ok)).toBe(true);
		});
	}
	for (const bad of [
		"",
		"-x",
		"/x",
		"x/",
		"a..b",
		"a//b",
		"a/.b",
		"x.lock",
		"a.lock/b",
		"foo.lock/bar",
		"a b",
		"a:b",
		"á",
		".hidden",
		"ends.",
		"a/.lock",
	]) {
		test(`invalid: ${JSON.stringify(bad)}`, () => {
			expect(isValidBranchName(bad)).toBe(false);
		});
	}
});
