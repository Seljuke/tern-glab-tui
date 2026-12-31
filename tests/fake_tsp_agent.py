#!/usr/bin/env python3
"""Fake TSP agent for E2E: chat surface with a sendable editor.

Protocol (tern docs protocol/{handshake,surfaces,input,documents}):
- On startup, send hello query (features:["send"]) + DA1.
- Wait for the hello reply (tsp;r) before opening a surface.
- Open an inline chat surface (chat:true), add main + dock regions,
  dock holds an editor with sendable:true.
- On a `send` event: record the text exactly once, clear the editor,
  report done (sendable stays true).
- Record every input chunk (raw bytes) so Enter counts are observable.
- Log JSON lines: {kind, argv, cwd, env, text, cr, sends, ...}
"""
import json
import os
import sys
import termios
import tty

ESC = "\x1b"
ST = ESC + "\\"
APC = ESC + "_"

def apc(verb, body):
    return f"{APC}tsp;{verb};{json.dumps(body, separators=(',', ':'))}{ST}"

def read_apc(fd):
    """Read one APC string or one plain byte. Returns ('apc', body) or ('raw', bytes).

    Plain bytes (keystrokes typed into the focused editor) are returned one
    at a time so the editor text can be updated promptly; an ESC followed
    by '_' starts an APC string, read until the ST terminator.
    """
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

def main():
    log = os.environ.get("FAKE_TSP_LOG", os.path.expanduser("~/.fake-tsp.log"))
    argv = sys.argv[1:]
    cwd = os.getcwd()
    env = {k: v for k, v in os.environ.items() if k.startswith("TERN_")}

    def record(entry):
        entry.setdefault("argv", argv)
        entry.setdefault("cwd", cwd)
        entry.setdefault("env", env)
        try:
            with open(log, "a", encoding="utf-8") as f:
                f.write(json.dumps(entry) + "\n")
        except OSError:
            pass
    record({"kind": "start"})

    # Raw mode so we can read APC strings byte by byte.
    fd = 0
    old = termios.tcgetattr(fd)
    tty.setraw(fd)
    try:
        # hello query + DA1
        os.write(1, (APC + 'tsp;q;{"q":"hello","v":[1],"app":"fake-tsp","ver":"1.0","features":["send"]}' + ST + ESC + "[c").encode())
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
        os.write(1, apc("o", {"id": "fake", "mode": "inline", "title": "Fake TSP", "chat": True, "role": "omp.session"}).encode())
        # Frame 1: regions + sendable editor in dock.
        frame = {
            "sf": "fake", "s": 1,
            "ops": [
                ["add", "main", "fake", None, {"id": "main", "k": "col", "c": [
                    {"id": "welcome", "k": "text", "p": {"text": "Fake TSP agent ready."}},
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
        while True:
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

if __name__ == "__main__":
    main()
