#!/usr/bin/env python3
"""Fake `omp` for E2E: one binary name, four modes.

- Print mode (`-p` in argv, optionally after `--profile <name>`): the
  plugin's `@smol` project-notes call (state.omp_smol_argv) and the
  agent-prep call. Records argv, cwd, env, pid and the exact stdin so
  the harness can assert global `--profile` sits before `-p` when the
  agent command carries one. When stdin starts with the PREP marker it
  prints a fixed BRANCH/SKILLS pair immediately (still honoring the
  fail file) and does not wait on the gate. Otherwise it waits for a
  gate file before answering, so the harness can observe the loading
  block with no agent opened or sent yet. With a fail file present it
  exits 1 with no output; otherwise notes mode prints a fixed note
  mentioning README.md (present in the demo checkout). Gate/fail/log
  default to siblings of the script file itself, so they work even if
  tern.process.spawn replaces the child env instead of merging it.
- Skill-list mode (`skill list --json` in argv, optionally after
  `--profile <name>`): the plugin's installed-skill catalog query
  (plugin/lib/agent_prep.luau). Records a `skill_list` start and
  prints a fixed JSON catalog with visible skills plus one
  `hide: true` entry the host must drop. Does not wait on the gate.
- Models mode (`models` in argv): the pre-take model catalog query
  (plugin/lib/agent_models.luau). Records the call as a `models`
  start record (argv, cwd, pid, script, path) and answers with a
  synthetic `{"models": [...]}` document with supported thinking
  levels, legacy metadata and unavailable OpenRouter models. With
  a fail file present it exits 1 with no output, so the harness can
  prove the picker still offers the default.
- Agent mode (any other argv): behaves like tests/fake_tsp_agent.py
  (chat surface with a sendable editor, records sends and typed
  bytes) so `cx.agents:start` flows through the same fake.

No credentials, no network, no real omp: this file is copied into
the sandbox as `$SANDBOX/fake-omp/omp` and run by absolute path or
through a restricted PATH that contains no real omp directory.
"""
import json
import os
import sys
import termios
import time
import tty

ESC = "\x1b"
ST = ESC + "\\"
APC = ESC + "_"

# Fixed note emitted in print mode. Mentions README.md, a file that
# really exists in the demo checkout the harness clones.
NOTE = "Fake @smol summary: README.md is the only tracked file in this seed checkout; no test suite is present."

# Synthetic `omp skill list --json` catalog. Includes the kind-default
# and PREP skill ids plus one hide:true skill that must never reach the
# work prompt. Paths are fake and stay under a sandbox-shaped prefix.
SKILL_LIST_JSON = json.dumps({
    "skills": [
        {
            "name": "systematic-debugging",
            "description": "Use when encountering any bug or unexpected behavior.",
            "filePath": "/sandbox/.omp/skills/systematic-debugging/SKILL.md",
            "baseDir": "/sandbox/.omp/skills/systematic-debugging",
            "source": "omp-plugins:user",
            "hide": False,
        },
        {
            "name": "test-driven-development",
            "description": "Use when implementing any feature or bugfix.",
            "filePath": "/sandbox/.omp/skills/test-driven-development/SKILL.md",
            "baseDir": "/sandbox/.omp/skills/test-driven-development",
            "source": "omp-plugins:user",
            "hide": False,
        },
        {
            "name": "requesting-code-review",
            "description": "Use when completing tasks before merging.",
            "filePath": "/sandbox/.omp/skills/requesting-code-review/SKILL.md",
            "baseDir": "/sandbox/.omp/skills/requesting-code-review",
            "source": "omp-plugins:user",
            "hide": False,
        },
        {
            "name": "superpowers/systematic-debugging",
            "description": "Namespaced collision form of systematic-debugging.",
            "filePath": "/sandbox/.omp/skills/superpowers-systematic-debugging/SKILL.md",
            "baseDir": "/sandbox/.omp/skills/superpowers-systematic-debugging",
            "source": "omp-plugins:user",
            "hide": False,
        },
        {
            "name": "manual-only-hidden",
            "description": "Must never appear in the agent work prompt.",
            "filePath": "/sandbox/.omp/skills/manual-only-hidden/SKILL.md",
            "baseDir": "/sandbox/.omp/skills/manual-only-hidden",
            "source": "native:user",
            "hide": True,
        },
    ],
    "warnings": [],
}) + "\n"

# Modern omp catalogs advertise thinking as a list, not necessarily ordered.
# Keep legacy/unusable metadata and paid/free OpenRouter pricing in the same catalog.
MODEL_CATALOG = {
    "models": [
        {
            "provider": "anthropic",
            "kind": "chat",
            "id": "claude-sonnet-4-5",
            "selector": "anthropic/claude-sonnet-4-5",
            "name": "Claude Sonnet 4.5",
            "contextWindow": 200000,
            "maxTokens": 64000,
            "reasoning": True,
            "thinking": ["low", "high", "auto", "future-level", "medium", "off", "minimal"],
            "input": ["text", "image"],
            "cost": {"input": 3.0, "output": 15.0},
            "pricingStatus": "paid",
        },
        {
            "provider": "openai",
            "kind": "chat",
            "id": "gpt-5.2-codex",
            "selector": "openai/gpt-5.2-codex",
            "name": "GPT-5.2 Codex",
            "contextWindow": 400000,
            "maxTokens": 128000,
            "reasoning": True,
            "thinking": ["max", "low", "persistent", "xhigh", "medium", "high"],
            "input": ["text", "image"],
            "cost": {"input": 1.75, "output": 14.0},
            "pricingStatus": "paid",
        },
        {
            "provider": "openai",
            "kind": "chat",
            "id": "gpt-basic",
            "selector": "openai/gpt-basic",
            "name": "GPT Basic",
            "contextWindow": 16000,
            "maxTokens": 4000,
            "reasoning": False,
            "thinking": ["persistent"],  # Inconsistent metadata must not enable thinking.
            "input": ["text"],
            "cost": {"input": 0.5, "output": 1.0},
            "pricingStatus": "paid",
        },
        {
            "provider": "stencil",
            "kind": "chat",
            "id": "vendor/legacy-chat",
            "selector": "stencil/vendor/legacy-chat",
            "name": "Legacy Chat",
            "contextWindow": 16000,
            "maxTokens": 4000,
            "reasoning": True,
            "thinking": True,
            "input": ["text"],
            "cost": {"input": 0.5, "output": 1.0},
            "pricingStatus": "paid",
        },
        {
            "provider": "openrouter",
            "kind": "chat",
            "id": "~meta/family/worker:preview",
            "selector": "openrouter/~meta/family/worker:preview",
            "name": "Worker Preview",
            "contextWindow": 64000,
            "maxTokens": 16000,
            "reasoning": True,
            "thinking": ["xhigh", "max", "minimal"],
            "input": ["text"],
            "cost": {"input": 0.5, "output": 1.0},
            "pricingStatus": "fixed",
        },
        {
            "provider": "openrouter",
            "kind": "chat",
            "id": "deepseek/deepseek-chat-v3.1:free",
            "selector": "openrouter/deepseek/deepseek-chat-v3.1:free",
            "name": "DeepSeek Chat V3.1 (free)",
            "contextWindow": 128000,
            "maxTokens": 8192,
            "reasoning": False,
            "thinking": False,
            "input": ["text"],
            "cost": {"input": 0.0, "output": 0.0},
            "pricingStatus": "free",
        },
    ]
}

# This profile puts both the preview model and the new provider after the
# first 200 matches, as happens with a full OpenRouter catalog.
def large_model_catalog():
    bulk = [
        {
            "provider": "openrouter",
            "kind": "chat",
            "id": f"meta/catalog-{i:03d}",
            "selector": f"openrouter/meta/catalog-{i:03d}",
            "name": f"Catalog Model {i:03d}",
            "contextWindow": 64000,
            "maxTokens": 16000,
            "reasoning": False,
            "thinking": None,
            "input": ["text"],
            "cost": {"input": 0.5, "output": 1.0},
            "pricingStatus": "fixed",
        }
        for i in range(205)
    ]
    late_model = {
        "provider": "xai-oauth",
        "kind": "chat",
        "id": "grok-e2e",
        "selector": "xai-oauth/grok-e2e",
        "name": "Grok E2E",
        "contextWindow": 16000,
        "maxTokens": 4000,
        "reasoning": True,
        "thinking": ["max", "high", "persistent", "xhigh"],
        "input": ["text"],
        "cost": {"input": 0.5, "output": 1.0},
        "pricingStatus": "paid",
    }
    duplicate = {**late_model, "thinking": ["low"]}
    return {"models": [*MODEL_CATALOG["models"], *bulk, duplicate, late_model]}


def apc(verb, body):
    return f"{APC}tsp;{verb};{json.dumps(body, separators=(',', ':'))}{ST}"


def read_apc(fd):
    """Read one APC string or one plain byte. Returns ('apc', body) or ('raw', bytes)."""
    first = os.read(fd, 1)
    if not first:
        return ("eof", b"")
    if first != b"\x1b":
        return ("raw", first)
    second = os.read(fd, 1)
    if not second:
        return ("eof", b"")
    if second != b"_":
        return ("raw", first + second)
    buf = first + second
    while True:
        chunk = os.read(fd, 1)
        if not chunk:
            return ("eof", b"")
        buf += chunk
        if buf.endswith(b"\x1b\\"):
            return ("apc", buf)


def parse_apc(raw):
    # raw may carry a DA1 reply prefix before the APC string.
    idx = raw.find(b"\x1b_")
    if idx < 0 or not raw.endswith(b"\x1b\\"):
        return None
    inner = raw[idx + 2:-2].decode("utf-8", "replace")
    if not inner.startswith("tsp;"):
        return None
    rest = inner[4:]
    verb, _, body = rest.partition(";")
    try:
        return verb, json.loads(body)
    except Exception:
        return verb, None


def _log_path():
    # Prefer the env log; fall back to a sibling of this script so the
    # harness finds records even when the child env is replaced.
    env_log = os.environ.get("FAKE_OMP_LOG")
    if env_log:
        return env_log
    return os.path.join(os.path.dirname(os.path.abspath(__file__)), "launches.jsonl")


def _record(log, entry):
    try:
        with open(log, "a", encoding="utf-8") as f:
            f.write(json.dumps(entry) + "\n")
    except OSError:
        pass


def run_skill_list_mode(log):
    argv = sys.argv[1:]
    cwd = os.getcwd()
    env = dict(os.environ)
    record = lambda entry: _record(log, entry)  # noqa: E731
    record({
        "kind": "start", "mode": "skill_list", "argv": argv, "cwd": cwd,
        "env": env, "pid": os.getpid(),
        "script": os.path.abspath(__file__),
        "path": env.get("PATH"),
    })
    fail = os.environ.get("FAKE_OMP_FAIL", log + ".fail")
    if os.path.exists(fail):
        record({"kind": "exit", "status": 1, "skill_list": True})
        return 1
    # Drain stdin if any (list has none) so a closed pipe does not hang.
    try:
        sys.stdin.buffer.read()
    except Exception:
        pass
    sys.stdout.write(SKILL_LIST_JSON)
    sys.stdout.flush()
    record({"kind": "exit", "status": 0, "skill_list": True})
    return 0


def run_models_mode(log):
    argv = sys.argv[1:]
    cwd = os.getcwd()
    env = dict(os.environ)
    record = lambda entry: _record(log, entry)  # noqa: E731
    record({
        "kind": "start", "mode": "models", "argv": argv, "cwd": cwd,
        "pid": os.getpid(),
        "script": os.path.abspath(__file__),
        "path": env.get("PATH"),
    })
    # Catalog failures are controlled by the same fail file as print
    # mode: exit 1 with no output, so the host reports the catalog
    # unavailable and the picker still offers only the default.
    fail = os.environ.get("FAKE_OMP_FAIL", log + ".fail")
    if os.path.exists(fail):
        record({"kind": "exit", "status": 1})
        return 1
    catalog = large_model_catalog() if argv[:2] == ["--profile", "e2e-catalog"] else MODEL_CATALOG
    sys.stdout.write(json.dumps(catalog) + "\n")
    sys.stdout.flush()
    record({"kind": "exit", "status": 0})
    return 0


def run_print_mode(log):
    argv = sys.argv[1:]
    cwd = os.getcwd()
    env = dict(os.environ)
    record = lambda entry: _record(log, entry)  # noqa: E731
    record({
        "kind": "start", "mode": "print", "argv": argv, "cwd": cwd,
        "env": env, "pid": os.getpid(),
        "script": os.path.abspath(__file__),
        "path": env.get("PATH"),
    })
    # Read stdin fully (plugin writes the request, then closes stdin),
    # and record it before the gate wait so the harness can inspect
    # exactly what the summary was asked while the fake is blocked.
    try:
        stdin_text = sys.stdin.buffer.read().decode("utf-8", "replace")
    except Exception:
        stdin_text = ""
    record({"kind": "stdin", "text": stdin_text})
    gate = os.environ.get("FAKE_OMP_GATE", log + ".gate")
    fail = os.environ.get("FAKE_OMP_FAIL", log + ".fail")
    # Agent-prep request (first line PREP): answer immediately with a
    # fixed BRANCH/SKILLS pair so the notes call can still block on the
    # gate. The SKILLS ids must be present in SKILL_LIST_JSON (visible
    # entries only). Notes mode (no PREP marker) keeps the gate wait.
    is_prep = stdin_text.startswith("PREP") or "\nPREP\n" in ("\n" + stdin_text)
    if is_prep:
        if os.path.exists(fail):
            record({"kind": "exit", "status": 1, "prep": True})
            return 1
        sys.stdout.write("BRANCH: fix/login-timeout\n")
        # Include a namespaced id so e2e proves is_valid_skill_id accepts ns/name.
        sys.stdout.write(
            "SKILLS: systematic-debugging test-driven-development superpowers/systematic-debugging\n"
        )
        sys.stdout.flush()
        record({"kind": "exit", "status": 0, "prep": True})
        return 0
    # Controlled wait: block until the harness creates the gate file.
    # No fixed sleep; the harness releases (or cancels) explicitly.
    while not os.path.exists(gate):
        import time
        time.sleep(0.05)
    if os.path.exists(fail):
        record({"kind": "exit", "status": 1})
        return 1
    sys.stdout.write(NOTE + "\n")
    sys.stdout.flush()
    record({"kind": "exit", "status": 0})
    return 0


def _argv_flag_value(argv, flag):
    """Return the value after `flag`, or None."""
    try:
        i = argv.index(flag)
    except ValueError:
        return None
    if i + 1 >= len(argv):
        return None
    return argv[i + 1]


def _write_swarm_state(path, payload):
    """Atomic-ish write of swarm draw state (epoch ms numbers)."""
    if not path or not isinstance(path, str) or not path.startswith("/"):
        return False
    try:
        parent = os.path.dirname(path)
        if parent:
            os.makedirs(parent, mode=0o700, exist_ok=True)
        tmp = path + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(payload, f, separators=(",", ":"))
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, path)
        return True
    except OSError:
        return False


def _swarm_script_payload(seq, ended=False, error=None):
    now = int(time.time() * 1000)
    nodes = [
        {
            "id": "Plan",
            "title": "Declare plan",
            "needs": [],
            "state": "done" if seq >= 1 else "running",
            "tries": 1,
            "startedAt": now - 4000,
            "endedAt": now - 2000 if seq >= 1 else None,
            "note": "2 nodes",
        },
        {
            "id": "Build",
            "title": "Build",
            "needs": ["Plan"],
            "state": ("done" if ended else ("running" if seq >= 1 else "pending")),
            "tries": 1 if seq >= 1 else 0,
            "startedAt": now - 1500 if seq >= 1 else None,
            "endedAt": now if ended else None,
            "tokens": 1200 if seq >= 1 else None,
            "tool": "edit" if seq >= 1 else None,
        },
    ]
    # Drop None fields for cleaner JSON.
    clean = []
    for n in nodes:
        clean.append({k: v for k, v in n.items() if v is not None})
    out = {
        "v": 1,
        "seq": seq,
        "startedAt": now - 5000,
        "updatedAt": now,
        "ended": bool(ended),
        "nodes": clean,
    }
    if error:
        out["error"] = error
    return out


def run_agent_mode(log):
    argv = sys.argv[1:]
    cwd = os.getcwd()
    env = {k: v for k, v in os.environ.items() if k.startswith("TERN_")}

    def record(entry):
        entry.setdefault("argv", argv)
        entry.setdefault("cwd", cwd)
        entry.setdefault("env", env)
        _record(log, entry)

    swarm_state = _argv_flag_value(argv, "--swarm-state")
    extension = _argv_flag_value(argv, "--extension")
    record({
        "kind": "start",
        "mode": "agent",
        "pid": os.getpid(),
        "script": os.path.abspath(__file__),
        "swarm_state": swarm_state,
        "extension": extension,
        "has_swarm": swarm_state is not None,
    })

    # Scripted constellation file when the window launches with --swarm-state.
    # FAKE_OMP_SWARM_SCRIPT=live|end|freeze controls the sequence.
    if swarm_state:
        script = os.environ.get("FAKE_OMP_SWARM_SCRIPT", "live")
        if script == "end":
            _write_swarm_state(swarm_state, _swarm_script_payload(2, ended=True))
            record({"kind": "swarm_state_write", "path": swarm_state, "script": "end"})
        elif script == "error":
            _write_swarm_state(
                swarm_state,
                _swarm_script_payload(1, ended=True, error="gate refused"),
            )
            record({"kind": "swarm_state_write", "path": swarm_state, "script": "error"})
        else:
            # live: write seq0 then advance once the gate exists (or immediately).
            _write_swarm_state(swarm_state, _swarm_script_payload(0, ended=False))
            record({"kind": "swarm_state_write", "path": swarm_state, "script": "live0", "seq": 0})
            gate = os.environ.get("FAKE_OMP_GATE", log + ".gate")
            # Background-ish: advance on gate without blocking the UI forever —
            # agent mode must still answer hello. Advance after a short poll loop
            # interleaved with the UI below via a simple first-frame write only;
            # harness can touch gate then re-read file after FAKE_OMP_SWARM_ADVANCE.
            advance = os.environ.get("FAKE_OMP_SWARM_ADVANCE", log + ".swarm_advance")
            # Stash paths for a mid-session advance check in the event loop.
            os.environ["_FAKE_OMP_SWARM_PATH"] = swarm_state
            os.environ["_FAKE_OMP_SWARM_ADVANCE"] = advance
            os.environ["_FAKE_OMP_SWARM_GATE"] = gate

    # Raw mode so we can read APC strings byte by byte.
    fd = 0
    old = termios.tcgetattr(fd)
    tty.setraw(fd)
    try:
        # hello query + DA1
        os.write(1, (APC + 'tsp;q;{"q":"hello","v":[1],"app":"fake-omp","ver":"1.0","features":["send"]}' + ST + ESC + "[c").encode())
        # Wait for hello reply (tsp;r) before opening a surface.
        while True:
            kind, data = read_apc(fd)
            if kind == "apc":
                parsed = parse_apc(data)
                if parsed and parsed[0] == "r" and isinstance(parsed[1], dict) and parsed[1].get("r") == "hello":
                    break
            elif kind == "eof":
                return
            # ignore DA1 reply and anything else
        # Open inline chat surface.
        os.write(1, apc("o", {"id": "fake", "mode": "inline", "title": "Fake OMP", "chat": True, "role": "omp.session"}).encode())
        # Frame 1: regions + sendable editor in dock.
        frame = {
            "sf": "fake", "s": 1,
            "ops": [
                ["add", "main", "fake", None, {"id": "main", "k": "col", "c": [
                    {"id": "welcome", "k": "text", "p": {"text": "Fake OMP agent ready."}},
                ]}],
                ["add", "dock", "fake", None, {"id": "dock", "k": "col", "c": [
                    {"id": "composerwrap", "k": "col", "p": {"composerPart": "composer"}, "c": [
                        {"id": "composer", "k": "editor", "p": {"text": "", "cursor": 0, "sendable": True, "placeholder": "Message…"}},
                        {"id": "bar", "k": "row", "p": {"composerPart": "bar"}, "c": [
                            {"id": "model", "k": "text", "p": {"composerPart": "model", "text": "fake"}},
                        ]},
                    ]},
                ]}],
                ["focus", "composer"],
            ],
        }
        os.write(1, apc("f", frame).encode())
        seq = 2
        # Re-assert sendable in a second frame (docs: Tern holds prompts
        # until a frame sets sendable:true).
        os.write(1, apc("f", {"sf": "fake", "s": seq, "ops": [
            ["set", "composer", {"sendable": True, "text": "", "cursor": 0}],
            ["focus", "composer"],
        ]}).encode())
        seq += 1
        sends = 0
        editor_text = ""
        swarm_advanced = False
        while True:
            # Optional mid-session constellation advance (e2e heartbeat/freeze).
            if not swarm_advanced:
                sp = os.environ.get("_FAKE_OMP_SWARM_PATH")
                adv = os.environ.get("_FAKE_OMP_SWARM_ADVANCE")
                gate = os.environ.get("_FAKE_OMP_SWARM_GATE")
                if sp and (
                    (adv and os.path.exists(adv))
                    or (gate and os.path.exists(gate))
                ):
                    ended = os.environ.get("FAKE_OMP_SWARM_SCRIPT") == "end"
                    _write_swarm_state(sp, _swarm_script_payload(2, ended=ended))
                    record({"kind": "swarm_state_write", "path": sp, "script": "advance", "seq": 2, "ended": ended})
                    swarm_advanced = True
            kind, data = read_apc(fd)
            if kind == "eof":
                break
            if kind == "raw":
                # Plain bytes typed into the focused editor: mirror them
                # into the editor text (a draft), never submit. Swallow
                # terminal replies (DA1 etc.) that arrive as raw bytes:
                # an ESC starts a CSI sequence, consumed to its final byte.
                if data[:1] == b"\x1b":
                    seq_bytes = data
                    while True:
                        nb = os.read(fd, 1)
                        if not nb:
                            break
                        seq_bytes += nb
                        if 0x40 <= nb[0] <= 0x7E:
                            break
                    record({"kind": "chunk", "text": seq_bytes.decode("utf-8", "replace"), "cr": seq_bytes.count(b"\r")})
                    continue
                editor_text += data.decode("utf-8", "replace")
                record({"kind": "chunk", "text": data.decode("utf-8", "replace"), "cr": data.count(b"\r")})
                os.write(1, apc("f", {"sf": "fake", "s": seq, "ops": [
                    ["set", "composer", {"text": editor_text, "cursor": len(editor_text), "sendable": True}],
                ]}).encode())
                seq += 1
                continue
            # Log every APC verb, even unparsed.
            record({"kind": "apc_raw", "raw": data[:200].decode("utf-8", "replace")})
            parsed = parse_apc(data)
            if not parsed:
                continue
            verb, body = parsed
            record({"kind": "event", "verb": verb, "body": body})
            if verb == "e" and isinstance(body, dict) and body.get("ev") == "send":
                sends += 1
                record({"kind": "send", "id": body.get("id"), "text": body.get("text"), "sends": sends})
                # Clear the editor, stay sendable, and report the turn done
                # (OSC 7501) so Tern clears the pending prompt.
                editor_text = ""
                os.write(1, apc("f", {"sf": "fake", "s": seq, "ops": [
                    ["set", "composer", {"text": "", "cursor": 0, "sendable": True}],
                ]}).encode())
                seq += 1
                os.write(1, b"\x1b]9;4;0\x1b\\")
                os.write(1, b"\x1b]7501;state=done\x1b\\")
                # Add a reply node to main so the turn reads as answered.
                os.write(1, apc("f", {"sf": "fake", "s": seq, "ops": [
                    ["add", "reply" + str(sends), "main", None, {"id": "reply" + str(sends), "k": "col", "p": {"chatPart": "reply"}, "c": [
                        {"id": "reply" + str(sends) + ".t", "k": "text", "p": {"text": "Done: " + body.get("text", "")[:40]}},
                    ]}],
                ]}).encode())
                seq += 1
            elif verb == "e" and isinstance(body, dict) and body.get("ev") == "ack":
                pass
            # other events ignored
    finally:
        termios.tcsetattr(fd, termios.TCSADRAIN, old)


def main():
    log = _log_path()
    argv = sys.argv[1:]
    # Version probe (host Swarm floor). Always print a floor-meeting version.
    if "--version" in argv or (len(argv) == 1 and argv[0] in ("-V", "-v")):
        ver = os.environ.get("FAKE_OMP_VERSION", "omp 19.8.14")
        sys.stdout.write(ver if ver.endswith("\n") else ver + "\n")
        sys.stdout.flush()
        _record(log, {"kind": "start", "mode": "version", "argv": argv, "pid": os.getpid(), "version": ver.strip()})
        return 0
    if "-p" in argv:
        return run_print_mode(log)
    if "models" in argv:
        return run_models_mode(log)
    # `omp [--profile X] skill list --json` (global --profile only).
    if "skill" in argv and "list" in argv:
        return run_skill_list_mode(log)
    run_agent_mode(log)
    return 0


if __name__ == "__main__":
    sys.exit(main())
