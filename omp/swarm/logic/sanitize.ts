/** Strip control chars and cap length at a Unicode code-point boundary. */

const CTRL = /[\u0000-\u0008\u000B\u000C\u000E-\u001F\u007F]/g;
/** LRM/RLM, bidi embeddings/overrides, bidi isolates. */
const BIDI = /[\u200E\u200F\u202A-\u202E\u2066-\u2069]/g;

/**
 * Longest prefix of at most `cap` code points (not UTF-16 units), so a cut
 * never splits a surrogate pair. Emoji and Portuguese accents stay valid.
 */
export function utf16SafePrefix(s: string, cap: number): string {
	if (cap <= 0) return "";
	if ([...s].length <= cap) return s;
	return [...s].slice(0, cap).join("");
}

export function sanitizeText(input: unknown, cap: number): string {
	if (input == null) return "";
	const s = typeof input === "string" ? input : String(input);
	const cleaned = s.replace(CTRL, "").replace(BIDI, "").trim();
	if (cap <= 0) return "";
	return utf16SafePrefix(cleaned, cap);
}
