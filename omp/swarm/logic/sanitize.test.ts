import { describe, expect, test } from "bun:test";
import { sanitizeText, utf16SafePrefix } from "./sanitize";

describe("sanitizeText", () => {
	test("strips control chars", () => {
		expect(sanitizeText("a\u0000b\u0007c\u007Fd", 80)).toBe("abcd");
	});

	test("caps length", () => {
		expect(sanitizeText("abcdefghij", 5)).toBe("abcde");
	});

	test("trims", () => {
		expect(sanitizeText("  hi  ", 80)).toBe("hi");
	});

	test("non-string becomes string", () => {
		expect(sanitizeText(null as unknown as string, 10)).toBe("");
	});

	test("Portuguese and emoji cut on code-point boundary", () => {
		const s = "ação🚀xyz";
		// "ação" is 4 code points; emoji is 1; do not split the surrogate pair.
		const cut = sanitizeText(s, 5);
		expect(cut).toBe("ação🚀");
		expect([...cut].length).toBe(5);
	});

	test("strips bidirectional isolates and overrides", () => {
		const s = "ab\u202Ecd\u2066ef\u200F";
		expect(sanitizeText(s, 80)).toBe("abcdef");
	});
});

describe("utf16SafePrefix", () => {
	test("empty and short", () => {
		expect(utf16SafePrefix("", 3)).toBe("");
		expect(utf16SafePrefix("ab", 5)).toBe("ab");
	});
});
