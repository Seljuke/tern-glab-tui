/**
 * Branch name rules (shared with Luau multi-issue side).
 * 1–100 chars from [A-Za-z0-9._/-]; not starting with - / .;
 * no .. // /.; not ending with / or .;
 * no path component ending with .lock (git refuses a.lock/b).
 */

const CHAR_RE = /^[A-Za-z0-9._/-]+$/;

export function isValidBranchName(name: unknown): boolean {
	if (typeof name !== "string") return false;
	const b = name;
	if (b.length < 1 || b.length > 100) return false;
	if (!CHAR_RE.test(b)) return false;
	if (b.startsWith("-") || b.startsWith("/") || b.startsWith(".")) return false;
	if (b.includes("..") || b.includes("//") || b.includes("/.")) return false;
	if (b.endsWith("/") || b.endsWith(".")) return false;
	for (const part of b.split("/")) {
		if (part.endsWith(".lock")) return false;
	}
	return true;
}
