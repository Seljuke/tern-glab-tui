#!/usr/bin/env bash
# Fake plain-terminal agent: records argv, cwd, TERN_* env and every byte
# received (counting Enter/CR), then idles. No TSP surface.
export FAKE_TERM_LOG="${FAKE_TERM_LOG:-/tmp/fake-term.log}"
export FAKE_TERM_CWD="$PWD"
python3 -c '
import json, os, sys, termios, tty
try:
    tty.setraw(0)
except Exception:
    pass
log = os.environ.get("FAKE_TERM_LOG", "/tmp/fake-term.log")
cwd = os.environ.get("FAKE_TERM_CWD", os.getcwd())
env = {k: v for k, v in os.environ.items() if k.startswith("TERN_")}
with open(log, "a", encoding="utf-8") as f:
    f.write(json.dumps({"kind": "start", "argv": sys.argv[1:], "cwd": cwd, "env": env, "pid": os.getpid()}) + "\n")
while True:
    b = sys.stdin.buffer.read(1)
    if not b:
        break
    with open(log, "a", encoding="utf-8") as f:
        f.write(json.dumps({"kind": "byte", "text": b.decode("utf-8", "replace"), "cr": b.count(b"\r"), "bytes": len(b)}) + "\n")
' "$@"
printf '\x1b]133;B\x1b\\\x1b]9;4;0\x1b\\> '
sleep 600
