"""Signal the launcher alone after its private Tern and WebKit are active."""
import json
import os
from pathlib import Path
import select
import signal
import subprocess as sp
import sys
import tempfile
import time


def interrupt(sig, evidence):
    env = dict(os.environ, SWARM_GUI_CASE='one', SWARM_GUI_EVIDENCE=str(evidence))
    with sp.Popen(['/bin/bash', sys.argv[1]], env=env, stdout=sp.PIPE, stderr=sp.DEVNULL) as runner:
        if not select.select([runner.stdout], [], [], 55)[0]:
            raise SystemExit('private desktop startup timeout')
        first = runner.stdout.readline()
        if not first or not json.loads(first).get('restricted_node'):
            raise SystemExit('private desktop not ready')
        started = time.monotonic()
        # Popen owns an unreaped child; never signal its group or infer a PID.
        runner.send_signal(sig)
        output, _ = runner.communicate(timeout=180)
        elapsed = time.monotonic() - started
        if runner.returncode != 128 + sig or elapsed >= 10 or b'PASS' in output:
            raise SystemExit('launcher did not interrupt and reap in time')
        rows = [json.loads(line) for line in output.splitlines()]
        if not any(row.get('reaped') for row in rows) or not rows[-1].get('removed'):
            raise SystemExit('missing descendant or socket cleanup')
        logs = evidence / 'one' / 'native'
        if not all((logs / name).is_file() for name in ['weston.log', 'window.log', 'tern.log', 'tern-daemon.log']):
            raise SystemExit('missing native diagnostics on cancellation')
        print(json.dumps(dict(signal=sig.name, exit=runner.returncode, elapsed=round(elapsed, 3),
                              reaped=True, removed=True, diagnostics=True)), flush=True)


with tempfile.TemporaryDirectory() as scratch:
    out = Path(os.environ.get('SWARM_GUI_EVIDENCE') or scratch)
    for message in (signal.SIGTERM, signal.SIGINT):
        interrupt(message, out / message.name)
