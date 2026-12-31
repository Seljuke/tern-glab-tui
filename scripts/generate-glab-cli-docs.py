#!/usr/bin/env python3
"""Generate the compact glab CLI references injected into plugin prompts.

Source of truth is the installed glab binary (`glab <command> --help`). The
worker allowlist is read from omp/swarm/logic/glab_bridge.ts READ_COMMANDS so
the injected worker reference matches what the orchestrator brokers.
"""

import json
import re
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
WORKFLOW_TOP = [
	"mr", "issue", "ci", "pipeline", "job", "repo", "api", "auth",
	"label", "milestone", "release", "user", "variable", "snippet",
	"schedule", "project", "config",
]
MAX_DEPTH = 4
DESC_CAP = 320


def run_help(path: list[str]) -> str:
	result = subprocess.run(["glab", *path, "--help"], capture_output=True, text=True, timeout=10)
	return result.stdout


def child_commands(help_text: str) -> list[str]:
	names: list[str] = []
	in_commands = False
	for line in help_text.splitlines():
		if re.match(r"^\s+COMMANDS\s*$", line):
			in_commands = True
			continue
		if not in_commands:
			continue
		if not line.strip():
			continue
		match = re.match(r"^\s{4}([a-z0-9@][a-z0-9@-]*)\b", line)
		if match and match.group(1) != "help":
			names.append(match.group(1))
		elif re.match(r"^\s{4,}[A-Z]", line) or re.match(r"^\s{2}[A-Z]", line):
			break
	return names


def parse_help(help_text: str) -> tuple[str, dict[str, str]]:
	preamble: list[str] = []
	sections: dict[str, str] = {}
	current: str | None = None
	buffer: list[str] = []
	for line in help_text.splitlines():
		match = re.match(r"^\s{2}([A-Z][A-Z ]{2,})\s*$", line)
		if match:
			if current is not None:
				sections[current] = "\n".join(buffer).strip()
			current = match.group(1).strip()
			buffer = []
		elif current is not None:
			buffer.append(line)
		elif line.strip():
			preamble.append(line.strip())
	if current is not None:
		sections[current] = "\n".join(buffer).strip()
	return " ".join(" ".join(preamble).split()), sections


def flag_lines(text: str) -> list[str]:
	items: list[str] = []
	current: list[str] = []
	for line in text.splitlines():
		if not line.strip():
			continue
		if re.match(r"^\s{1,8}(-\S|--)", line):
			if current:
				items.append(" ".join(" ".join(current).split()))
			current = [line.strip()]
		elif current:
			current.append(line.strip())
	if current:
		items.append(" ".join(" ".join(current).split()))
	return [
		item for item in items
		if not re.match(r"^(-h|--help)\b", item) and not re.match(r"^-R --repo\b", item)
	]


def compact_description(text: str) -> str:
	if len(text) <= DESC_CAP:
		return text
	cut = text[:DESC_CAP]
	index = cut.rfind(". ")
	if index >= 80:
		return cut[: index + 1]
	return cut.rsplit(" ", 1)[0] + "…"


def compact_page(path: list[str], help_text: str) -> str:
	description, sections = parse_help(help_text)
	lines = [f"### glab {' '.join(path)}"]
	description = compact_description(description)
	if description:
		lines.append(description)
	usage = " ".join(line.strip() for line in sections.get("USAGE", "").splitlines() if line.strip())
	if usage:
		lines.append("usage: " + usage)
	for flag in flag_lines(sections.get("FLAGS", "")):
		lines.append("- " + flag)
	return "\n".join(lines)


def walk(pages: dict[tuple[str, ...], str], prefix: list[str]) -> None:
	text = run_help(prefix)
	if not text:
		return
	pages[tuple(prefix)] = text
	if len(prefix) >= MAX_DEPTH:
		return
	for child in child_commands(text):
		walk(pages, [*prefix, child])


def read_worker_allowlist() -> set[tuple[str, ...]]:
	source = (ROOT / "omp/swarm/logic/glab_bridge.ts").read_text(encoding="utf-8")
	block = re.search(r"const READ_COMMANDS: Record<string, readonly string\[\]> = \{(.*?)\n\};", source, re.S)
	if not block:
		raise SystemExit("READ_COMMANDS not found in omp/swarm/logic/glab_bridge.ts")
	allowed: set[tuple[str, ...]] = set()
	for name, actions in re.findall(r"(\w+): \[([^\]]*)\]", block.group(1)):
		for action in re.findall(r'"([^"]+)"', actions):
			allowed.add((name, action))
	allowed.add(("api",))
	return allowed


def glab_version() -> str:
	result = subprocess.run(["glab", "--version"], capture_output=True, text=True, timeout=10)
	match = re.search(r"(\d+\.\d+\.\d+)", result.stdout)
	return match.group(1) if match else "unknown"


AGENT_RECIPES = """MR review with request changes:
- Pending comments: glab mr note draft create <iid> --repo <repo> -m "comment" [--file <path> --line <new-line> | --old-line <old-line>]
- Publish the review: glab mr note draft publish <iid> --repo <repo> -m "summary" --reviewer-state requested_changes
  --reviewer-state accepts requested_changes or reviewed; neither records a formal approval (use glab mr approve <iid> --repo <repo> for that).
- Pending comments and discussions: glab mr note draft list <iid> --repo <repo>; glab mr note list <iid> --repo <repo> -F json; glab mr note resolve <iid> <discussion-id> --repo <repo>
- Read the MR: glab mr view <iid> --comments --repo <repo>; glab mr diff <iid> --repo <repo>
"""

WORKER_NOTICE = """The orchestrator brokers every worker glab call: run glab as a standalone command (optional `| head -N` or `| tail -N`). The read-only commands approved for workers are documented below; the broker refuses writes, --output/-o, --web/-w, and any glab api request that is not GET. For help on any glab command: glab help <command> or glab <command> --help (allowed, prints documentation only).
"""


def lua_long_string(text: str) -> str:
	level = 1
	while f"]{'=' * level}]" in text or f"[{'=' * level}[" in text:
		level += 1
	equals = "=" * level
	return f"[{equals}[\n{text}]{equals}]"


def main() -> None:
	pages: dict[tuple[str, ...], str] = {}
	for top in WORKFLOW_TOP:
		walk(pages, [top])
	allowlist = read_worker_allowlist()
	version = glab_version()

	agent_pages = [compact_page(list(path), help_text) for path, help_text in pages.items()]
	worker_pages = [
		compact_page(list(path), help_text)
		for path, help_text in pages.items()
		if path in allowlist
	]
	agent_doc = (
		f"--- glab CLI reference (glab {version}) ---\n"
		"This is the documentation of the GitLab CLI: use it to pick the right command and flags. "
		"The task instructions above still win when they restrict GitLab writes (for example, a launch that forbids writing). "
		"Every command also accepts -R/--repo <url|group/project> and -h/--help; "
		"run `glab <command> --help` (or `glab help <command>`) for the full local help, including all examples.\n\n"
		+ AGENT_RECIPES
		+ "\nCommands (usage, flags and short description):\n"
		+ "\n\n".join(agent_pages)
		+ "\n--- end glab CLI reference ---\n"
	)
	worker_doc = (
		f"--- glab CLI reference (glab {version}) ---\n"
		+ WORKER_NOTICE
		+ "Commands (usage, flags and short description):\n"
		+ "\n\n".join(worker_pages)
		+ "\n--- end glab CLI reference ---\n"
	)

	ts_path = ROOT / "omp/swarm/logic/glab_cli_docs.ts"
	ts_path.write_text(
		"// Generated by scripts/generate-glab-cli-docs.py from glab "
		+ version
		+ ". Do not edit by hand.\n"
		+ "export const GLAB_WORKER_DOCS = "
		+ json.dumps(worker_doc, ensure_ascii=False)
		+ ";\n",
		encoding="utf-8",
	)
	lua_path = ROOT / "plugin/lib/glab_cli_docs.luau"
	lua_path.write_text(
		"--!strict\n"
		"-- Generated by scripts/generate-glab-cli-docs.py from glab "
		+ version
		+ ". Do not edit by hand.\n"
		+ "local M = {}\n\n"
		+ "M.AGENT_DOCS = "
		+ lua_long_string(agent_doc)
		+ "\n\nreturn M\n",
		encoding="utf-8",
	)
	print(f"glab {version}: {len(agent_pages)} agent pages ({len(agent_doc.encode())} bytes), {len(worker_pages)} worker pages ({len(worker_doc.encode())} bytes)")


if __name__ == "__main__":
	main()
