"""Real Tern desktop, private compositor and native pages. No DOM writes."""
import base64
import ctypes
from contextlib import contextmanager
from io import BytesIO
import json
import os
from pathlib import Path
import re
import select
import signal
import subprocess as sp
import sys
import time

from PIL import Image, ImageChops
import diagnostics

BOX = Path(os.environ['GOAL_BOX'])
RUNTIME = Path(os.environ['XDG_RUNTIME_DIR'])
CTL = RUNTIME / 'ctl'
VIEWER_DIST = (BOX / 'package/omp/swarm/viewer/dist').resolve()
PLUGIN_DATA = Path(os.environ['TERN_CONFIG_DIR']) / 'plugin-data' / 'tern-glab-tui'
NODE_EXE = Path('/usr/bin/node').resolve()
REOPEN_TITLE = 'GitLab: Reabrir fluxo do Swarm'
REOPEN_KEY = 'Ctrl+Alt+Shift+j'
OUT = Path(sys.argv[1])
CASE = sys.argv[2]
COUNT = {'reload': 2, 'hot-reload': 2, 'six': 6, 'eight': 8, 'recovery': 8, 'twentyfour': 24}.get(CASE, 1)
OUT.mkdir(mode=0o700, exist_ok=False)
MEASURE = Path(__file__).with_name('measure.js').read_text()
MOTION = Path(__file__).with_name('motion.js').read_text()
if ctypes.CDLL(None).prctl(36, 1, 0, 0, 0):  # PR_SET_CHILD_SUBREAPER: own the private daemon too
    raise RuntimeError('no process isolation')


def record(**fields):
    with (OUT / 'receipts.jsonl').open('a') as file:
        print(json.dumps(fields, ensure_ascii=False), file=file, flush=True)
    print(json.dumps(fields, ensure_ascii=False), flush=True)


def require(ok, why):
    if not ok:
        raise RuntimeError(why)


def stage():
    path = BOX / 'stage'
    value = path.read_text() if path.exists() else None
    if value and value.startswith('error:'):
        raise RuntimeError(value)
    return value


def until(read, why, timeout=10):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        result = read()
        if result:
            return result
        stage()
        time.sleep(.08)
    raise RuntimeError(why)


def ctl(*args, optional=False, timeout=8):
    try:
        run = sp.run(['tern', 'ctl', '--control', CTL, *args], stdout=sp.PIPE, stderr=sp.DEVNULL, timeout=timeout)
    except sp.TimeoutExpired:
        raise RuntimeError('control timeout: ' + args[0]) from None
    reply = json.loads(run.stdout) if run.stdout.startswith(b'{') else {}
    if not reply.get('ok'):
        if optional:
            return None
        raise RuntimeError('control: ' + args[0])
    return reply


def plugin(name, **options):
    return ctl('plugins', 'run', 'plugin.tern-glab-tui.' + name, **options)


def palette_reopen():
    ctl('palette', REOPEN_TITLE)
    ctl('key', 'Enter')


def inspect():
    plugin('inspect')
    return json.loads((BOX / 'panes').read_text())


def pane(kind, state=None):
    panes = (state or inspect())['panes']
    matching = [p for p in panes if kind in (p['kind'], p.get('block'))]
    require(len(matching) <= 1, 'duplicate ' + kind)
    return matching[0] if matching else None


def close_docked_browser(agent):
    browser = pane('browser')['pane']
    plugin('page')
    require(inspect()['focused'] == browser, 'manual close did not target the Browser')
    plugin('close_page')

    def closed():
        state = inspect()
        return state if not pane('browser', state) and state['focused'] == agent else None

    return until(closed, 'manual close did not return to the CLI')


def web(operation, optional=False):
    return ctl('webcall', '.kit-web-page', json.dumps(operation, separators=(',', ':')), optional=optional)


def observe(script=MEASURE):
    reply = web({'op': 'eval', 'world': 'isolated', 'function': script}, optional=True)
    return reply and reply.get('value')


def measured(condition=lambda _: True, label='scene', feed='live'):
    def settled():
        view = observe()
        if not view or view['feed'] != feed or not condition(view):
            return None
        require(view['safe'], 'unsafe viewer')
        require(not view['failures'], 'geometry: ' + ', '.join(view['failures'][:3]))
        require({'goal', 'finalizer', 'human'} <= set(view['cards']) and view['edges'] and view['samples'], 'empty flow')
        return view
    return until(settled, label)


def screenshot(view, dest):
    image = web({'op': 'capture'})
    data = base64.b64decode(image['data'], validate=True)
    require(data.startswith(b'\x89PNG\r\n\x1a\n') and len(data) > 10000, 'empty native capture')
    require(image['width'] == view['width'] and image['height'] == view['height'], 'capture dimensions')
    dest.write_bytes(data)
    return data


def capture(name):
    view = measured()
    screenshot(view, OUT / (name + '.png'))
    (OUT / (name + '.json')).write_text(json.dumps(view, ensure_ascii=False, indent=2))
    record(capture=name, width=view['width'], height=view['height'], zoom=view['camera'][2], seq=view['seq'], active=view['active'],
           lanes=view['lanes'], cards=len(view['cards']), edges=len(view['edges']), samples=view['samples'])


def motion(agent, name, view, moving=False):
    focus = (BOX / 'focus').read_bytes()
    require(ctl('state')['focused']['id'] == agent, 'CLI not focused during motion')
    def sample(n):
        state = observe(MOTION)
        require(state and state['feed'] == view['feed'] and not state['failures'], 'invalid motion style')
        raw = screenshot(view, OUT / f'{name}-{n}.png')
        return state, Image.open(BytesIO(raw)).convert('RGB')
    first, image = sample(1)
    time.sleep(.31)
    last, second = sample(2)
    require(focus == (BOX / 'focus').read_bytes(), 'focus event while observing motion')
    elapsed = last['time'] - first['time']
    require(elapsed > 250, 'motion samples too close')
    diff = ImageChops.difference(image, second)
    box = diff.getbbox()
    record(motion=name, elapsed_ms=round(elapsed), cli=agent, changed=box, lights=len(first['traces']),
           halos=len(first['halos']), reduced=first['reduced'])
    if not moving:
        require(not any(s['traces'] or s['halos'] for s in (first, last)) and not box, 'still frame changed')
        return
    require(box and first['halos'] and first['halos'] != last['halos'], 'stationary halo')
    evidence = {}
    for key, trace in first['traces'].items():
        stroke = trace['stroke']
        red, green, blue = [int(n) for n in re.findall(r'\d+', trace['hue'])[:3]]
        if trace['amber']:
            require(red > blue and green > blue, 'not amber')
            color = 'return'
        elif green > red and blue > red:
            color = 'cyan'
        else:
            continue
        # Dash offsets decrease: the painted points advance in SVG path
        # order. Account for wrapping, verify movement in actual PNG pixels
        # within two CSS pixels of the measured path, not just a CSS clock.
        other = last['traces'][key]
        advance = (trace['offset'] - other['offset']) % 96
        expected = (elapsed / 1000 * 96 / trace['duration']) % 96
        require(min((advance - expected) % 96, (expected - advance) % 96) < 8 and advance > 2,
                'beads not advancing toward work')
        pixels = diff.load()
        hits = sum(max(pixels[x, y]) > 22 for x, y in trace['points'])
        # A short line may spend the entire sample between two lights (96px).
        if color not in evidence or hits > evidence[color]['hits']:
            evidence[color] = {'edge': key, 'advance': round(advance, 2), 'hits': hits,
                               'light': stroke, 'hue': trace['hue']}
    record(direction=evidence)
    require({'cyan', 'return'} <= set(evidence) and any(e['hits'] >= 3 for e in evidence.values()), 'no painted moving lights')
    require(evidence['cyan']['light'] != evidence['return']['light'], 'missing distinct return lights')


def frames(agent, view):
    if os.environ['SWARM_GUI_FRAMES'] != '1':
        return
    folder = OUT / 'frames'
    folder.mkdir()
    focus = (BOX / 'focus').read_bytes()
    require(ctl('state')['focused']['id'] == agent and view['verdict'] and view['active'], 'recording inactive')
    times = []
    start = time.monotonic()
    # Unaltered lossless native captures. Pair each with both request and
    # reply clocks; timestamp conversion/interpolation never runs in-page.
    while time.monotonic() - start < 4.95 and len(times) < 160:
        t = time.monotonic() - start
        filename = f'{len(times):04}.png'
        screenshot(view, folder / filename)
        times.append({'file': filename, 'start': t, 'end': time.monotonic() - start})
    after = measured()
    require(focus == (BOX / 'focus').read_bytes() and view['origin'] == after['origin']
            and view['cards'] == after['cards'] and after['verdict'], 'recording disturbed')
    (folder / 'times.json').write_text(json.dumps(times, indent=2))
    require(len(times) > 4 and 3 <= times[-1]['start'] <= 6, 'insufficient native sequence')
    record(frames=len(times), seconds=round(times[-1]['end'], 3), cli=agent)


def resize(width, height=1280):
    # Only request a desktop size. The assertion uses the actual WebKit
    # frame, not the requested Tern viewport or a simulated webview report.
    ctl('resize', str(width * 2 + 8), str(height + 81))
    def ready(v):
        return v['width'] == width and v['height'] == height
    # Native frame resize precedes ResizeObserver and ReactFlow's next commit.
    view = measured(ready, 'resize ' + str(width))
    def stable(v):
        nonlocal view
        same = ready(v) and view['cards'] == v['cards'] and view['camera'] == v['camera']
        view = v
        return same
    return measured(stable, 'settled resize')


def click(button):
    controls = measured(lambda v: button in v['controls'], 'visible ' + button)['controls']
    x, y = controls[button]
    web({'op': 'input', 'events': [{'type': 'mouse', 'action': a, 'x': x, 'y': y} for a in ('move', 'down', 'up')]})


def key(name):
    web({'op': 'input', 'events': [{'type': 'key', 'action': a, 'key': name} for a in ('down', 'up')]})


def source():
    flags = (BOX / 'flags').read_text().splitlines()
    state = Path(flags[flags.index('--swarm-state') + 1])
    require(state.resolve().is_relative_to(BOX) and re.fullmatch('[a-f0-9]{32}', state.stem), 'projection ownership')
    return state.with_suffix('.goal-v1.json')


def projection():
    path = source()
    data = path.read_bytes()
    require(path.stat().st_mode & 0o777 == 0o600 and len(data) <= 192 * 1024, 'unbounded or exposed projection')
    return json.loads(data)


def standalone_record(agent):
    base = PLUGIN_DATA / 'standalone' / 'swarm'
    path = base / f'pane-{agent}.json'
    require(path.is_file(), 'chat: standalone observer record missing under TERN_CONFIG_DIR plugin data')
    require(path.stat().st_mode & 0o777 == 0o600, 'chat: observer record must be private 0600')
    require((base.stat().st_mode & 0o077) == 0 and (base.parent.stat().st_mode & 0o077) == 0,
        'chat: standalone observer directories must be private 0700')
    data = path.read_bytes()
    require(len(data) < 4096, 'chat: observer record is oversized')
    rec = json.loads(data)
    require(set(rec) == {'v', 'id', 'pane', 'pid', 'start', 'window'}, 'chat: observer record fields')
    require(rec['v'] == 1 and type(rec['pane']) is int and rec['pane'] == agent and agent > 0, 'chat: observer pane')
    require(isinstance(rec['id'], str) and re.fullmatch(r'[a-f0-9]{32}', rec['id']), 'chat: observer id')
    require(type(rec['pid']) is int and rec['pid'] > 0, 'chat: observer pid')
    require(isinstance(rec['start'], str) and re.fullmatch(r'[0-9]+', rec['start']), 'chat: observer start')
    require(isinstance(rec['window'], str) and re.fullmatch(r'[0-9]{0,16}', rec['window']), 'chat: observer window')
    raw = Path(f"/proc/{rec['pid']}/stat").read_text()
    actual = raw[raw.rfind(') ') + 2:].split()[19]
    require(actual == rec['start'], 'chat: observer start does not match the CLI process')
    return rec


def standalone_projection(rec, ready=None):
    path = PLUGIN_DATA / 'standalone' / 'swarm' / f"{rec['id']}.goal-v1.json"
    if not path.is_file():
        return None
    data = path.read_bytes()
    require(path.stat().st_mode & 0o777 == 0o600 and len(data) <= 192 * 1024,
        'chat: standalone projection must be private 0600 and bounded')
    frame = json.loads(data)
    if ready is not None and not ready(frame):
        return None
    return path, frame


def step(command):
    n = 1 + len(list(BOX.glob('step-*')))
    tmp = BOX / 'command'
    tmp.write_text(command)
    tmp.rename(BOX / f'step-{n}')
    until(lambda: stage() == command, 'lifecycle ' + command, 20)


def type_into_cli(agent):
    require(ctl('state')['focused']['id'] == agent, 'input no longer targets CLI')
    plugin('type')
    step('input')
    record(pty_input=True, cli=agent)


def listed(view, agent):
    """The stage whose card shows this agent now, or counts it in the "+N" row."""
    return next((id for id, card in view['cards'].items() if agent in card['agents']), None)


def event(command, active, total, edge=None):
    before = projection()
    step(command)
    def changed():
        frame = projection()
        counts = frame['summary']['spawns']
        return frame if frame['seq'] > before['seq'] and counts['active'] == active and counts['total'] == total else None
    frame = until(changed, 'missing actor update: ' + command)
    if edge:
        require(any(e == {'kind': 'child', 'from': edge[0], 'to': edge[1]} for e in frame['edges']), 'uncorrelated child')
    def observed(v):
        return (v['seq'] >= frame['seq'] and (v['active'], v['total']) == (active, total)
                and (not edge or listed(v, edge[1]) == (edge[0] if edge[0][0] == 'p' else listed(v, edge[0]))))
    view = measured(observed, 'agent not shown live: ' + command)
    require(view['coverage'] == 'complete' and view['queued'] == 0, 'incomplete confirmed tree')
    record(event=command, source=frame['seq'], rendered=view['seq'], active=active, total=total, edge=edge,
           bytes=source().stat().st_size, samples=view['samples'])
    return view


def anchor(before, after, *cards):
    require(before['origin'] == after['origin'] and before['camera'] == after['camera'], 'viewport jumped')
    for card in cards:
        a, b = before['cards'][card]['at'], after['cards'][card]['at']
        require(a == b, f'moved {card}: {a} to {b}')


def reference():
    # Tern snapshot refs are stable isolated-world DOM identities. No injected
    # property, observer, MutationObserver or script persists between reads.
    path = BOX / 'reference'
    def sample():
        path.unlink(missing_ok=True)
        plugin('reference')
        result = until(lambda: path.exists() and path.read_text(), 'native snapshot reply', 3)
        return None if result == '!not_found' else result
    start = time.monotonic()
    ref = until(sample, 'missing native card reference', 12)
    require(not ref.startswith('!'), 'missing native control ' + ref)
    record(passive_card='p2', elapsed_ms=round((time.monotonic() - start) * 1000))
    return ref


def cli_focused_after_30s_keeps_receiving_real_descendants(agent):
    before = resize(586)
    require([before['cards'][f'p{i}']['kind'] for i in (1, 2, 3)] == ['stage', 'stage', 'gate'] and not before['active'], 'plan shape')
    identity = reference()
    changes = (BOX / 'focus').read_bytes()
    start = time.monotonic()
    probes = 0
    # No browser calls, input, clicks, scripts, timers in the page or focus
    # commands during this interval. The app's normal session heartbeat runs.
    while CASE == 'one' and time.monotonic() - start <= 30.5:
        require(ctl('state')['focused']['id'] == agent, 'CLI lost focus')
        probes += 1
        time.sleep(.45)
    idle = time.monotonic() - start
    first = event('inspect', 1, 1, ('p1', 's1'))
    anchor(before, first, 'goal', 'p1', 'p2', 'p3', 'finalizer')
    event('complete', 0, 1)
    build = event('build', 1, 2, ('p2', 's2'))
    anchor(before, build, 'goal', 'p1', 'p2', 'p3', 'finalizer')
    child = event('child', 2, 3, ('s2', 's3'))
    grand = event('grandchild', 3, 4, ('s3', 's4'))
    anchor(child, grand, 'goal', 'p1', 'p2')
    card = grand['cards']['p2']
    require(card['agents'] == ['s2', 's3', 's4'] and card['indent'] == [0, 1, 2] and reference() == identity, 'remounted flow')
    require((BOX / 'focus').read_bytes() == changes and ctl('state')['focused']['id'] == agent, 'focus event during proof')
    type_into_cli(agent)
    if CASE == 'controls':
        record(geometry='first live agents verified', same_card=True)
        return
    require(idle > 30 and before['seq'] < first['seq'] < child['seq'] < grand['seq'], 'no new post-30s update')
    record(test='cli_focused_after_30s_keeps_receiving_real_descendants', seconds=round(idle, 3), probes=probes,
           cli=agent, focus=json.loads(changes), unchanged=True, seq=[before['seq'], first['seq'], child['seq'], grand['seq']],
           same_card=True, generation=3, width=grand['width'])


def one(agent):
    cli_focused_after_30s_keeps_receiving_real_descendants(agent)
    resize(964, 1040)
    capture('one-wide')
    whole = resize(356, 1040)
    capture('one-narrow')
    plugin('page')
    click('Aumentar zoom')
    zoom = measured(lambda v: v['camera'][2] > whole['camera'][2], 'zoom input')
    web({'op': 'input', 'events': [{'type': 'wheel', 'x': 10, 'y': 360, 'dy': 72}]})
    panned = measured(lambda v: v['camera'][1] != zoom['camera'][1], 'pan input')
    sibling = event('sibling', 4, 5)
    anchor(panned, sibling, 'goal', 'p1', 'p2')
    settled = event('settle', 3, 5)
    anchor(sibling, settled, 'goal', 'p1', 'p2')
    require(not listed(settled, 's4') and settled['cards']['p2']['agents'] == ['s2', 's3', 's5'], 'finished agent still listed')
    record(zoom=zoom['camera'], pan=panned['camera'], anchor='goal p1 p2', status_only='stable')
    click('Mostrar o fluxo inteiro')
    measured(lambda v: v['camera'] == whole['camera'], 'reset')
    click('card-p2')
    measured(lambda v: v['summary'] and v.get('focus') == 'p2', 'stage details')
    capture('one-details')
    key('Escape')
    measured(lambda v: not v['summary'] and v['camera'] == whole['camera'], 'keyboard close')
    click('details-button')
    measured(lambda v: v['summary'] and v['summaryCapacity'], 'effective capacity')
    key('Escape')
    measured(lambda v: not v['summary'], 'keyboard close')
    key('Home')
    measured(lambda v: v.get('focus') == 'goal', 'keyboard home')
    key('ArrowDown')
    measured(lambda v: v.get('focus') == 'p1', 'keyboard navigation')
    plugin('cli')
    return measured()


def six(agent):
    first = resize(1096, 1400)
    require(first['lanes'] == 6 and [first['cards'][f'p{i}']['kind'] for i in (1, 2, 3)] == ['stage', 'stage', 'gate'], 'typed stages')
    event('inspect', 1, 1, ('p1', 's1'))
    event('complete', 0, 1)
    event('build', 1, 2, ('p2', 's2'))
    event('child', 2, 3, ('s2', 's3'))
    both = event('parallel', 4, 6)
    capture('six-wide')
    event('settle', 3, 6)
    event('reject', 2, 6)
    rejection = measured(lambda v: v.get('back') == 'requested', 'judge opinion for the lead')
    require(rejection['reason'] == 'off-standard' and rejection['action'] == 'decide' and rejection['judge'] == 'rejected'
            and rejection['verdict'], 'missing reason or action')
    stage_ = rejection['cards']['p2']
    require(stage_['state'] == 'deciding' and stage_['back'] == 'requested' and 'return-p2' in rejection['edges'], 'missing return')
    require(rejection['cards']['p5']['state'] == 'active', 'lost independent front')
    anchor(both, rejection, *(f'p{i}' for i in range(1, 19)))
    record(judge='rejected', reason=rejection['reason'], action=rejection['action'], seq=rejection['seq'])
    capture('six-judge')
    frames(agent, rejection)
    motion(agent, 'moving', rejection, moving=True)
    step('redo-build')
    accepted = measured(lambda v: v['cards']['p2'].get('back') == 'accepted', 'decision of the lead')
    require(accepted['cards']['p2']['round'] == '2' and accepted.get('action') == 'dispatch', 'decision not shown')
    restarted = event('retry', 3, 7, ('p2', 's7'))
    require(restarted['cards']['p2']['back'] == 'started' and not restarted.get('back'), 'new round not shown')
    anchor(both, restarted, *(f'p{i}' for i in range(1, 19)))
    require(restarted['cards']['p2']['agents'] == ['s7'], 'previous round still listed')
    capture('six-redo')
    resize(356, 1160)
    capture('six-narrow')
    extra = event('more', 8, 12)
    require(extra['cards']['p2']['more'] == 2 and len(extra['cards']['p2']['agents']) == 4, 'missing agents or count')
    capture('six-crowd')
    plugin('page')
    click('details-button')
    measured(lambda v: v['summary'], 'missing summary')
    key('Escape')
    plugin('cli')
    return measured(lambda v: not v['summary'])


def resolved(agent):
    initial = resize(964, 1040)
    event('inspect', 1, 1, ('p1', 's1'))
    event('complete', 0, 1)
    event('build', 1, 2, ('p2', 's2'))
    event('reject', 0, 2)
    rejected = measured(lambda v: v.get('back') == 'requested' and v['verdict'], 'opinion for the lead')
    require(rejected['reason'] == 'off-standard' and rejected['action'] == 'decide'
            and rejected['cards']['p2']['state'] == 'deciding', 'missing visible opinion')
    step('redo-build')
    planned = measured(lambda v: v['cards']['p2'].get('back') == 'accepted' and v.get('action') == 'dispatch', 'decision of the lead')
    require(planned['cards']['p2']['starts'] == '0', 'the decision invented a start')
    event('retry', 1, 3, ('p2', 's3'))
    started = measured(lambda v: v['cards']['p2'].get('back') == 'started', 'physical restart')
    require(started['cards']['p2']['agents'] == ['s3'], 'first round still listed')
    event('approve', 0, 3)
    approved = measured(lambda v: v['cards']['p2']['state'] == 'accepted' and not v.get('back'), 'second round approved')
    event('verify', 1, 4, ('p3', 's4'))
    event('complete', 0, 4)
    step('finalize')

    def ready(v):
        return (v['finalize'] == 'ready' and not v.get('back') and not v.get('reason')
                and not any(edge.startswith('return-') for edge in v['edges'])
                and not any(card.get('back') for card in v['cards'].values()) and not v['pulses'])

    final = measured(lambda v: ready(v) and v['readyLabel'], 'ready without an open question')
    require(initial['seq'] < rejected['seq'] < planned['seq'] < started['seq'] < approved['seq'] < final['seq'],
            'missing distinct live resolution transitions')
    require(ctl('state')['focused']['id'] == agent, 'resolution lost CLI focus')
    capture('resolved-ready')
    plugin('page')
    click('details-button')
    measured(lambda v: v['summary'] and v['history'], 'explicit resolved history')
    key('Escape')
    plugin('cli')
    with revocation():
        step('end')
    last = measured(lambda v: v['terminal'] == 'true' and ready(v), 'resolved terminal delivery', feed='terminal')
    require(last['seq'] > final['seq'], 'lost resolved attempt at exit')
    step('exit')
    record(resolved=True, judge='off-standard', ready=True, outstanding=False, history=True,
           seq=[rejected['seq'], planned['seq'], started['seq'], approved['seq'], final['seq'], last['seq']])


def twentyfour():
    resize(1096, 1250)
    for i, (operation, parent) in enumerate(zip(('inspect', 'child', 'grandchild', 'deep'), ('p1', 's1', 's2', 's3')), 1):
        view = event(operation, i, i, (parent, f's{i}'))
    require(view['lanes'] == 24 and view['cards']['p1']['indent'] == [0, 1, 2, 3], 'missing generation below Triple')
    capture('twentyfour-deep')
    burst = event('burst', 64, 64)
    require(burst['cards']['p1']['more'] == 60 and burst['cards']['p1']['live'] == 64, 'missing live count')
    capture('twentyfour-wide')
    resize(356, 1160)
    capture('twentyfour-narrow')
    plugin('page')
    key('End')
    measured(lambda v: v['cards']['finalizer']['shown'], 'final review out of reach')
    plugin('cli')
    return measured()


def node():
    # The renamed process title overwrites argv. Only inspect descendants of
    # this subreaper with the fixture executable, title and working directory.
    todo = [str(os.getpid())]
    seen = set()
    listener = None
    while todo:
        pid = todo.pop()
        if pid in seen:
            continue
        seen.add(pid)
        proc = Path('/proc') / pid
        try:
            for children in proc.glob('task/*/children'):
                todo.extend(children.read_text().split())
            if not re.fullmatch(r'v[0-9a-f]{14}\n', (proc / 'comm').read_text(errors='replace')):
                continue
            if os.readlink(proc / 'exe') != str(NODE_EXE) or os.readlink(proc / 'cwd') != str(VIEWER_DIST):
                continue
        except (FileNotFoundError, ProcessLookupError):
            continue
        require((VIEWER_DIST / 'a73bd4e1.mjs').is_file(), 'fixture observer entry missing')
        require(listener is None, 'duplicate fixture observer')
        listener = int(pid)
    return listener


@contextmanager
def observer_pidfd():
    pid = node()
    require(pid is not None, 'observer already gone')
    fd = os.pidfd_open(pid)
    try:
        require(node() == pid, 'not the fixture observer')
        yield pid, fd
    finally:
        os.close(fd)


@contextmanager
def revocation():
    with observer_pidfd() as (_, fd):
        yield fd
        require(select.select([fd], [], [], 8)[0] and not node(), 'observer service not revoked')


def owner_lost(agent, prior):
    original = inspect()
    browser = pane('browser', original)
    focus = (BOX / 'focus').read_bytes()
    pid = node()
    require(pid and pane('tern-glab-tui.fixture', original), 'missing origin or live observer')
    plugin('close_origin')
    until(lambda: not pane('tern-glab-tui.fixture'), 'GitLab origin did not close')
    active = event('child', 2, 2, ('s1', 's2'))
    state = inspect()
    require(active['origin'] == prior['origin'] and active['seq'] > prior['seq']
            and pane('browser', state) == browser and state['browser_opens'] == original['browser_opens']
            and node() == pid and (BOX / 'focus').read_bytes() == focus, 'origin close replaced or focused the DAG')
    record(origin_closed=True, observer_unchanged=True, active=active['active'], seq=active['seq'])

    repaired = repair(agent, active)
    advanced = event('grandchild', 3, 3, ('s2', 's3'))
    require(advanced['origin'] == repaired['origin'] and advanced['seq'] > repaired['seq'],
            'repaired DAG stopped receiving updates')

    def reopen(prior, invoke, method):
        with revocation():
            closed = close_docked_browser(agent)
        focus = (BOX / 'focus').read_bytes()
        invoke()
        view = measured(lambda v: v['origin'] != prior['origin'] and v['seq'] >= prior['seq']
                        and (v['active'], v['total']) == (prior['active'], prior['total']), 'no fresh DAG via ' + method)
        state = inspect()
        require(pane('browser', state) and node() and state['browser_opens'] == closed['browser_opens'] + 1
                and (BOX / 'focus').read_bytes() == focus, 'reopen duplicated or focused the Browser')
        check_dock(state['panel'])
        record(reopened=method, seq=view['seq'], cli=agent)
        return view

    via_palette = reopen(advanced, palette_reopen, 'palette')
    sibling = event('sibling', 4, 4)
    require(sibling['origin'] == via_palette['origin'], 'palette DAG was replaced')
    via_key = reopen(sibling, lambda: ctl('key', REOPEN_KEY), 'shortcut')
    dock = inspect()
    pid = node()
    focus = (BOX / 'focus').read_bytes()
    ctl('key', REOPEN_KEY)
    settled = event('settle', 3, 4)
    state = inspect()
    require(settled['origin'] == via_key['origin'] and pane('browser', state) == pane('browser', dock)
            and state['browser_opens'] == dock['browser_opens'] and node() == pid
            and (BOX / 'focus').read_bytes() == focus, 'repeated shortcut duplicated or focused the DAG')
    type_into_cli(agent)
    terminal(agent, settled)

    def cli_exited():
        cli = pane('agent')
        return not cli or cli['exited']

    until(cli_exited, 'CLI did not exit')
    reject_reopen()
    record(exited=True, reopened=False, duplicate=False)


def check_dock(panel, focused=True):
    expected = 'Browser' if CASE in ('eight', 'recovery', 'standalone-external') or CASE.startswith('panel-') else 'Tern'
    require(panel and panel['right'] and not panel['floating'], 'not beside the original CLI')
    require(panel['links'] == expected and panel['focused'] == focused, 'changed link preference or focus')
    record(dock=panel)


def standalone():
    links = until(lambda: (BOX / 'links').exists() and (BOX / 'links').read_text(), 'effective link setting')
    record(control=CTL.is_socket(), links=links)
    require(not CTL.exists() and links == ('Browser' if CASE == 'standalone-external' else 'Tern'), 'standalone setup')
    until(lambda: stage() == 'plan', 'CLI plan', 20)
    until((BOX / 'card').is_file, 'no live React Flow plan in regular desktop')
    check_dock(json.loads((BOX / 'card').read_text()))
    require(node(), 'no private listener')
    step('end')
    step('exit')


def chat():
    plugin('chat')
    state = until(lambda: (lambda s: s if pane('agent', s) else None)(inspect()),
        'chat: local normal agent pane did not open', 20)
    agent = pane('agent', state)['pane']
    require(state['host']['kind'] == 'local' and not pane('tern-glab-tui.fixture', state),
        'chat: not a normal local agent pane')
    require(not (BOX / 'flags').exists(), 'chat: agent launch unexpectedly passed Swarm flags')
    until(lambda: ctl('state')['focused']['id'] == agent, 'chat: local agent pane did not take focus')
    record_path = PLUGIN_DATA / 'standalone' / 'swarm' / f'pane-{agent}.json'
    until(record_path.is_file, 'chat: standalone observer record not published under plugin data', 20)
    rec = standalone_record(agent)
    until(lambda: stage() == 'before-plan', 'chat: real extension did not arm standalone /swarm on', 20)
    require(not (BOX / 'flags').exists(), 'chat: agent launch unexpectedly passed Swarm flags')
    found = until(lambda: standalone_projection(rec, lambda f: f.get('phase') == 'planning' and not f.get('cards')),
        'chat: standalone projection did not enter planning', 15)
    _, planning = found
    require(planning['summary']['goal'] == 'standalone'
        and planning['summary']['issues'].get('admitted') == 0
        and planning['summary']['issues'].get('verifyOnly') == 0,
        'chat: projection is not an empty standalone goal')
    def planning_page():
        view = observe(r"""() => {
            const v = document.querySelector('#viewer[data-phase="planning"][data-feed="live"]');
            const flow = document.querySelector('.react-flow__viewport');
            if (!v || !v.dataset.seq || !flow) return null;
            const root = document.querySelector('#viewer');
            return { seq: +v.dataset.seq, origin: performance.timeOrigin,
                safe: location.hash === '' && location.search === '' && location.hostname === '127.0.0.1'
                    && !/https?:|\/(?:tmp|var|home)\/|[a-f0-9]{32}|jsonl/i.test(root.innerText) };
        }""")
        return view if view and view['safe'] else None
    planning_view = until(planning_page, 'chat: Swarm viewer did not show the real planning phase', 20)
    def docked():
        current = inspect()
        browser = pane('browser', current)
        return current if browser and current['panel'] else None
    docked_state = until(docked, 'chat: Browser not docked beside the agent', 20)
    require(docked_state['focused'] == agent and docked_state['panel']['focused'],
        'chat: auto-dock did not retain CLI focus')
    check_dock(docked_state['panel'])
    require(docked_state['browser_opens'] == 1, 'chat: duplicate Browser during auto-dock')
    require(pane('browser', docked_state)['tab'] == pane('agent', docked_state)['tab'], 'chat: Browser docked in another tab')
    require(node(), 'chat: no live viewer listener beside the CLI')
    record(chat_stage='planning', cli=agent, browser=pane('browser', docked_state)['pane'],
        seq=planning_view['seq'], observer=True, docked=True, browser_opens=1)
    (BOX / 'before-plan').touch()
    until(lambda: stage() == 'plan', 'chat: real swarm_plan did not finish', 25)
    def staged(frame):
        cards = frame.get('cards') or []
        return len(cards) >= 2 and all(card.get('kind') == 'plan' for card in cards)
    _, frame = until(lambda: standalone_projection(rec, staged),
        'chat: real swarm_plan stages missing from standalone projection', 15)
    cards = frame['cards']
    require(frame['summary']['goal'] == 'standalone'
        and frame['summary']['issues'].get('admitted') == 0
        and frame['summary']['issues'].get('verifyOnly') == 0, 'chat: planned goal changed')
    require({card.get('title') for card in cards}
        == {'Entender o pedido', 'Aplicar a correção', 'Conferir o resultado'},
        'chat: projection stages do not match the real swarm_plan')
    require(all(card['state'] == 'pending' and card['starts'] == 0 for card in cards),
        'chat: planning invented stage work')
    plan_ids = {card['id'] for card in cards}
    def shows_plan(view):
        return all(view['cards'].get(key, {}).get('shown') and view['cards'][key]['kind'] in ('stage', 'gate')
                   for key in plan_ids)
    planned = measured(shows_plan, 'chat: real swarm_plan stages not visible in React Flow')
    require(planned['coverage'] == 'complete' and planned['queued'] == 0, 'chat: incomplete coverage')
    state = inspect()
    require(pane('browser', state) and pane('agent', state) and state['browser_opens'] == 1 and node(),
        'chat: duplicate pane or lost listener after plan')
    check_dock(state['panel'])
    capture('chat-plan')
    record(plan_cards=len(cards), stages=len(plan_ids), seq=planned['seq'], cli=agent)
    prior = planned
    with revocation():
        closed = close_docked_browser(agent)
    require(closed['focused'] == agent and not pane('browser', closed), 'chat: closing Browser did not return to CLI')
    def move_chat(command='move_chat'):
        old = pane('agent')['tab']
        plugin(command)
        until(lambda: pane('agent')['tab'] != old and inspect()['focused'] == agent, 'chat: CLI did not move tabs')
    # Tern doesn't move a tab's only block to a new tab. Join an existing tab first.
    move_chat('join_terminal')
    ctl('wait', '1200')
    require(not node() and not pane('browser'), 'chat: moving the CLI undid manual dismissal')
    move_chat()
    palette_reopen()
    reopened = measured(lambda v: v['origin'] != prior['origin'] and shows_plan(v),
        'chat: explicit reopen did not show fresh authorized stages')
    state = until(docked, 'chat: explicit reopen did not dock beside the agent', 15)
    require(state['focused'] == agent and state['panel']['focused'],
        'chat: explicit reopen did not retain CLI focus')
    check_dock(state['panel'])
    require(state['browser_opens'] == closed['browser_opens'] + 1,
        'chat: explicit reopen duplicated or reused the Browser')
    require(node(), 'chat: explicit reopen has no viewer listener')
    require(reopened['seq'] >= prior['seq'], 'chat: reopened stages missing')
    capture('chat-reopen')
    record(reopened=True, seq=reopened['seq'], cli=agent, browser=pane('browser', state)['pane'])
    with observer_pidfd() as (_, old_listener):
        move_chat()
        require(select.select([old_listener], [], [], 8)[0], 'chat: stale listener after moving CLI')
    moved = measured(lambda v: v['origin'] != reopened['origin'] and shows_plan(v), 'chat: moved CLI did not regain the plan')
    updated = inspect()
    require(pane('browser', updated) and updated['browser_opens'] == state['browser_opens'] + 1
            and pane('browser', updated)['tab'] == pane('agent', updated)['tab']
            and updated['focused'] == agent, 'chat: stale or duplicate Browser after moving CLI')
    check_dock(updated['panel'])
    record(moved=True, seq=moved['seq'], cli=agent)
    step('off')
    until(lambda: not node(), 'chat: /swarm off did not release the viewer listener', 15)
    until(lambda: not record_path.exists(), 'chat: /swarm off left the observer record', 8)
    projection_path = PLUGIN_DATA / 'standalone' / 'swarm' / f"{rec['id']}.goal-v1.json"
    until(lambda: not projection_path.exists(), 'chat: /swarm off left the standalone projection', 8)
    final_state = inspect()
    require(final_state['focused'] == agent, 'chat: /swarm off moved focus away from the CLI')
    until(lambda: not pane('browser'), 'chat: /swarm off did not close its Browser')
    reject_reopen()
    record(off=True, listener_released=True, record_removed=True, projection_removed=True, cli=agent)
    step('end')
    step('exit')


def panel_race(agent):
    until(lambda: not (BOX / 'race').exists() and not node(), 'did not revoke interrupted open')
    state = inspect()
    page = pane('browser', state)
    if CASE == 'panel-reused':
        require(page and state['panel']['floating'] and state['panel']['blank'], 'reclaimed a user page')
        plugin('close_page')
    else:
        require(not page, 'closed panel returned')
    require(state['focused'] == agent, 'interrupted open stole CLI focus')
    plugin('swarm_flow')
    measured(label='retry after interrupted open')
    check_dock(inspect()['panel'])
    type_into_cli(agent)
    record(interrupted=CASE, recovered=True)
    step('end')
    step('exit')


def reload_panel():
    # Invoke Tern's native F5 action. A synthetic `ctl key F5` can go to
    # the focused WebKit content without invoking the browser's keymap.
    def subscribed():
        return observe("""() => {
            const v = document.querySelector('#viewer[data-subscribed="true"]');
            return v && !location.hash && !location.search && v.dataset.feed !== 'disconnected'
                && {origin: performance.timeOrigin, feed: v.dataset.feed};
        }""")

    first = until(subscribed, 'initial subscription before session_start', 20)
    plugin('page')
    state = inspect()
    agent, panel = pane('agent', state)['pane'], pane('browser', state)['pane']
    require(state['focused'] == panel, 'not focused on the browser')
    pid = node()
    plugin('reload_page')
    require(stage() == 'before-session' and not source().exists(), 'missed cold launch')
    def new_document():
        return observe("""() => {
            const v = document.querySelector('#viewer');
            return v && {origin: performance.timeOrigin,
                reload: performance.getEntriesByType('navigation')[0]?.type === 'reload'};
        }""")
    doc = until(lambda: (v := new_document()) and v['origin'] != first['origin'] and v,
                'F5 did not replace the WebKit document')
    require(doc['reload'], 'not a native reload')
    cold = until(lambda: (v := subscribed()) and v['origin'] == doc['origin'] and v,
                 'F5 at open did not reconnect the waiting React Flow document')
    require(cold['feed'] == 'connecting' and pid and node() == pid, 'cold F5 replaced the observer')
    record(f5='before session_start', connected=True, cli=agent, browser=panel)
    (BOX / 'before-session').touch()
    until(lambda: stage() == 'plan', 'CLI plan after F5', 20)
    view = event('inspect', 1, 1)
    require(view['origin'] == cold['origin'], 'unexpected navigation after launch')
    for n in range(2):
        plugin('reload_page')
        before = view
        view = measured(lambda v: v['origin'] != before['origin'] and v['seq'] >= before['seq']
                        and v['active'] == 1 and v['total'] == 1, 'F5 during work')
        state = inspect()
        require(new_document()['reload'] and not state['panel']['back'] and not state['panel']['forward'],
                'reload added browser history or navigated elsewhere')
        require(node() == pid and pane('agent', state)['pane'] == agent and pane('browser', state)['pane'] == panel
                and state['focused'] == panel and not (BOX / 'repair').exists(), 'F5 restarted or moved the launch')
        record(f5=n + 2, same_service=True, seq=view['seq'], active=view['active'])
    plugin('cli')
    prior = event('child', 2, 2)
    require(prior['origin'] == view['origin'] and prior['seq'] > view['seq'], 'no live data after F5')
    capture('after-f5')
    type_into_cli(agent)

    # One real transport loss produces a Back entry via Tern's own goto.
    # F5 still belongs to this same launch, but Back must relinquish control.
    repaired = repair(agent, prior)
    pid = node()
    plugin('page')
    plugin('reload_page')
    after = measured(lambda v: v['origin'] != repaired['origin'] and v['seq'] >= repaired['seq']
                     and v['active'] == 2, 'F5 after hard repair')
    require(new_document()['reload'] and node() == pid and pane('browser')['pane'] == panel
            and pane('agent')['pane'] == agent and inspect()['panel']['back'], 'F5 replaced repaired service')
    with revocation():
        plugin('back')
    until(lambda: (p := inspect()['panel'])['forward'] and not p['driven'], 'Back did not release observer')
    plugin('cli')
    step('sibling')
    until(lambda: projection()['summary']['spawns']['active'] == 3, 'Back stopped orchestration')
    record(f5='after repair', seq=after['seq'], same_service=True, back_released=True, cli_active=3)
    step('end')
    step('exit')


def managed_resume(agent):
    prior = event('inspect', 1, 1, ('p1', 's1'))
    plugin('close_origin')
    until(lambda: not pane('tern-glab-tui.fixture'), 'origin still open')
    with revocation():
        plugin('close_page')
    until(lambda: not pane('browser') and inspect()['focused'] == agent, 'CLI not alone')
    lease = until(lambda: next((BOX / 'home/.tern-glab/managed').glob('*/.use.json'), None), 'no managed unit')
    launch = source().name.split('.')[0]
    until(lambda: json.loads(lease.read_text())['leases'][launch].get('agentPane') == agent, 'unbound lease')
    plugin('other_tab')
    elsewhere = until(lambda: (p := inspect()['focused']) != agent and p, 'could not switch away from the CLI')
    # An upgrade from a version that discarded the observer when the origin
    # closed has no hot-handoff records. Keep the CLI and its lease intact.
    require(Path(os.environ['TERN_DAEMON_SOCKET']) == RUNTIME / 'daemon'
            and Path(os.environ['TERN_CONFIG_DIR']) == BOX / 'cfg', 'not the disposable daemon')

    def change_registry(action, target):
        result = sp.run(['tern', 'plugin', action, target], stdout=sp.DEVNULL, stderr=sp.DEVNULL, timeout=8)
        require(result.returncode == 0, 'private plugin ' + action)

    def inspector_loaded():
        # The control endpoint acknowledges dispatch even for a missing action.
        snapshot = BOX / 'panes'
        snapshot.unlink(missing_ok=True)
        plugin('inspect', optional=True)
        return snapshot.is_file()

    def replace_without_grants(legacy):
        change_registry('unlink', 'tern-glab-tui')
        until(lambda: not inspector_loaded(), 'old plugin still active')
        directory = source().parent
        for record_file in directory.glob('viewer-*'):
            if record_file.name.startswith(('viewer-window-', 'viewer-host-')):
                record_file.unlink()
        if legacy:
            (directory / (launch + '.viewer-closed')).unlink(missing_ok=True)
        change_registry('link', BOX / 'package')
        until(inspector_loaded, 'replacement plugin not loaded')

    replace_without_grants(legacy=True)
    background = until(lambda: (p := inspect().get('panel')) and p['right'] and p, 'managed DAG did not dock in background')
    check_dock(background, focused=False)
    require(inspect()['focused'] == elsewhere, 'recovery took focus from another tab')
    plugin('cli')
    view = measured(lambda v: v['seq'] >= prior['seq'] and v['active'] == 1, 'managed CLI not recovered')
    current = inspect()
    require(view['origin'] != prior['origin'] and node() and pane('agent', current)['pane'] == agent
            and current['focused'] == agent and not pane('tern-glab-tui.fixture', current), 'wrong managed owner')
    check_dock(current['panel'])
    child = event('child', 2, 2, ('s1', 's2'))
    capture('managed-resume')
    with revocation():
        close_docked_browser(agent)
    replace_without_grants(legacy=False)
    until(lambda: projection()['seq'] > child['seq'] + 1, 'missing managed CLI heartbeat', 18)
    require(not node() and not pane('browser'), 'intentional close was undone by plugin reload')
    ctl('key', REOPEN_KEY)
    measured(lambda v: v['active'] == 2, 'closed orphan could not be reopened explicitly')
    record(managed_resume=True, same_cli=True, live_after_recovery=child['active'], dismissal_preserved=True)
    step('end')
    step('exit')


def hot_reload():
    until(lambda: stage() == 'before-plan', 'no planning interval', 20)
    first = measured(lambda v: v['phase'] == 'planning', 'no initial document')
    agent, panel, pid = pane('agent')['pane'], pane('browser')['pane'], node()
    address = observe('() => location.origin')
    require(pid and address and not first['total'], 'no original service')

    def replace_plugin(sequence, before):
        # Touch only the private linked package, once before and once after
        # task dispatch. Wait for the actual block init in the replacement VM.
        (BOX / 'hot-reload').write_text(str(sequence))
        (BOX / 'package' / 'change.txt').write_text(str(sequence))
        restored = BOX / 'restored'
        until(lambda: restored.exists() and restored.read_text() == str(sequence), 'watch did not reload the plugin')
        require(node() == pid, 'plugin unload killed the subscriber')
        after = measured(lambda v: v['seq'] > before['seq'], 'no heartbeat after plugin reload')
        require(after['origin'] == first['origin'] and node() == pid and observe('() => location.origin') == address,
                'plugin reload replaced the server or the document')
        state = inspect()
        require(pane('agent', state)['pane'] == agent and pane('browser', state)['pane'] == panel
                and state['focused'] == agent and state['panel']['driven'], 'lost dock ownership')
        record(hot_reload=sequence, seq=after['seq'], active=after['active'], same_listener=True, same_document=True)
        return after

    planning = replace_plugin(1, first)
    require(planning['phase'] == 'planning', 'CLI did not stay in planning')
    (BOX / 'before-plan').touch()
    until(lambda: stage() == 'plan', 'no plan after reload', 20)
    active = event('two-investigations', 2, 2, ('p1', 's1'))
    require(listed(active, 's2') == 'p4' and active['cards']['p4']['state'] == 'active', 'second independent investigator missing')
    after = replace_plugin(2, active)
    require(after['active'] == 2 and after['pulses'], 'live workers lost during reload')
    plugin('page')
    plugin('reload_page')
    refreshed = measured(lambda v: v['origin'] != first['origin'] and v['seq'] >= after['seq']
                         and v['active'] == 2, 'F5 after two plugin reloads')
    require(node() == pid and observe('() => location.origin') == address, 'F5 changed listener')
    plugin('cli')
    child = event('child', 3, 3, ('s2', 's3'))
    require(child['seq'] > refreshed['seq'], 'no new worker after F5')
    capture('hot-reload-live')
    record(f5=True, two_workers=True, live_after_f5=child['active'], same_listener=True)
    terminal(agent, child)


def slow_start():
    until(lambda: stage() == 'before-session', 'cold CLI', 25)
    sender = until(lambda: (BOX / 'sender').exists() and json.loads((BOX / 'sender').read_text()), 'viewer request')
    record(sender=sender)
    require(sender == dict(window='string', client='number', challenge=True, proof=True),
            'local daemon proof not exchanged')
    def waiting():
        return observe("""() => {
            const root = document.querySelector('#viewer[data-feed="connecting"]');
            if (!root || root.dataset.seq || location.hash || location.search ||
                !root.querySelector('.empty')?.innerText.includes('Aguardando') ||
                root.querySelector('[data-card]')) return null;
            return {origin: performance.timeOrigin, width: innerWidth, height: innerHeight};
        }""")
    initial = until(waiting, 'no visible Browser before session_start', 4)
    # Several identical WebKit samples may still be the floating page.
    # Request a distinct split size and wait for the page to actually fill it.
    until(lambda: (p := inspect().get('panel')) and p['right'] and not p['floating'], 'not docked', 4)
    width, height = 964, 1040
    ctl('resize', str(width * 2 + 8), str(height + 81))
    def settled():
        current = waiting()
        if not current:
            return None
        require(current['origin'] == initial['origin'], 'docking reloaded the app')
        return current if current['width'] == width and current['height'] == height else None
    started = until(settled, 'waiting panel did not fill the right split', 4)
    check_dock(inspect()['panel'])
    record(waiting=[started['width'], started['height']], same_document=True)
    agent = pane('agent')['pane']
    until(lambda: ctl('state')['focused']['id'] == agent, 'waiting stole CLI focus')
    pid = node()
    require(pid and not source().exists(), 'not a cold start')
    screenshot(started, OUT / 'eight-waiting.png')
    # Keep the real CLI cold beyond the previous 6/8/10 second deadlines.
    before = time.monotonic()
    time.sleep(10.5)
    require(waiting() == started and node() == pid and not source().exists(), 'lost waiting observer')
    (BOX / 'before-session').touch()
    until(lambda: stage() == 'before-plan' and source().exists(), 'first projection')
    first = projection()
    require(first['phase'] == 'planning' and not first['cards'], 'fabricated work')
    def planning():
        return observe("""() => {
            const v = document.querySelector('#viewer[data-phase="planning"][data-feed="live"]');
            return v && {origin: performance.timeOrigin, seq: +v.dataset.seq};
        }""")
    seen = until(planning, 'unseen planning frame')
    latest = until(lambda: (v := planning()) and v['seq'] > seen['seq'] and v, 'planning heartbeat')
    require(latest['origin'] == started['origin'] and ctl('state')['focused']['id'] == agent, 'cold start remounted')
    record(cold_seconds=round(time.monotonic() - before, 2), planning=[seen['seq'], latest['seq']],
           auto_open=True, same_document=True, cli=agent)
    (BOX / 'before-plan').touch()
    return started['origin']


def eight(agent, origin):
    resize(1270, 1350)
    active = event('five', 5, 5)
    require(active['origin'] == origin and active['pulses'] and active['motion'] == 'true', 'lost live graph')
    frame = projection()
    cards = {c['id']: c for c in frame['cards']}
    cross = [e for e in frame['edges'] if e['kind'] == 'dependency'
             and cards[e['from']]['front'] != cards[e['to']]['front']]
    require(len(frame['edges']) == 17 and len(cross) == 1 and frame['summary']['issues']['admitted'] == 8,
            'missing real cross-front dependencies')
    capture('eight-active')
    type_into_cli(agent)
    # The last front and final review must remain reachable below a short viewport.
    resize(586, 640)
    plugin('page')
    click('card-goal')
    measured(lambda v: v['summary'], 'missing objective summary')
    key('Escape')
    measured(lambda v: not v['summary'], 'summary stayed open')
    key('End')
    measured(lambda v: v['cards']['finalizer']['shown'], 'final review out of reach')
    key('Home')
    measured(lambda v: v['cards']['goal']['shown'], 'goal out of reach')
    plugin('cli')
    record(fronts=5, plan=14, dependencies=12, cross_front=len(cross), active=5, navigable=True)
    return observer_loss(agent, active)


def repair(agent, before):
    # No plugin command, input or page navigation may be needed after loss.
    # Observe the actual WebKit document, not just the Node restart.
    original = inspect()
    panel = pane('browser', original)
    focus = (BOX / 'focus').read_bytes()
    with observer_pidfd() as (pid, fd):
        signal.pidfd_send_signal(fd, signal.SIGKILL)
        require(select.select([fd], [], [], 3)[0], 'fixture observer still alive')
    after = measured(lambda v: v['origin'] != before['origin'] and v['seq'] >= before['seq']
                     and (v['active'], v['total']) == (before['active'], before['total']),
                     'observer did not recover in place')
    current = inspect()
    listener = node()
    require(pane('browser', current) == panel and current['browser_opens'] == original['browser_opens']
            and current['focused'] == agent and listener and listener != pid
            and (BOX / 'focus').read_bytes() == focus, 'replaced the panel, CLI or focus')
    require((BOX / 'repair').exists() and current['panel']['scrubbed'], 'no fresh proof or exposed fragment')
    check_dock(current['panel'])
    record(recovered=True, fresh_document=True, same_panel=panel['pane'], focus_unchanged=True,
           prior_seq=before['seq'], current_seq=after['seq'])
    return after


def recovery():
    until(lambda: stage() == 'before-plan', 'CLI planning', 25)
    agent = pane('agent')['pane']
    before = measured(lambda v: v['phase'] == 'planning' and not v['total'], 'no planning graph')
    pid = node()
    check_dock(inspect()['panel'])
    (BOX / 'before-plan').touch()
    until(lambda: stage() == 'blocked', 'CLI did not block')
    plugin('origin')
    (BOX / 'refresh').touch()
    until(lambda: (BOX / 'refreshed').exists(), 'Issues refresh and cancel')
    # Keep the actual app offscreen beyond the former process and source
    # watchdogs. The fixture is blocked, not generating fake snapshots.
    def delayed():
        if node() != pid:
            raise RuntimeError('planning gap killed the observer')
        return any('Swarm viewer: delayed' in log.read_text(errors='replace') for log in (BOX / 'logs').glob('tern*.log'))
    until(delayed, 'no late projection signal', 26)
    plugin('cli')
    waiting = measured(feed='delayed')
    require(waiting['origin'] == before['origin'] and waiting['motion'] == 'false'
            and not waiting['pulses'] and waiting['seq'] >= before['seq'], 'not a frozen graph')
    screenshot(waiting, OUT / 'projection-delayed.png')
    (BOX / 'unblock').touch()
    until(lambda: stage() == 'plan', 'CLI plan', 25)
    plan = measured(lambda v: v['seq'] > waiting['seq'] and 'p2' in v['cards'], 'planning did not resolve')
    frame = projection()
    require(len(frame['fronts']) == 5 and len(frame['cards']) == 20 and len(frame['edges']) == 19,
            'wrong independent plan')
    require(node() == pid and before['origin'] == plan['origin'], 'replaced a recoverable subscription')
    active = event('recover-five', 5, 5)
    require(active['motion'] == 'true' and active['pulses'], 'no live flow')
    capture('twenty-live')
    def timeline():
        return observe("""() => {
            const lights = [...document.querySelectorAll('g[data-edge] path.bead')];
            const starts = lights.map(path => path.getAnimations()[0]?.startTime);
            if (!starts.length || starts.some(start => !Number.isFinite(start))) return null;
            return {seq: +document.querySelector('#viewer').dataset.seq, starts};
        }""")
    previous = until(timeline, 'no active CSS timelines')
    updated = until(lambda: (tick := timeline()) and tick['seq'] > previous['seq'] and tick, 'heartbeat')
    require(updated['starts'] == previous['starts'], 'unchanged heartbeat restarted animation')
    record(heartbeat_animated=True, seq=[previous['seq'], updated['seq']], active_lights=len(previous['starts']))
    # A judge that cannot be reached is a question for the lead, not a stop.
    event('outage', 4, 5)
    outage = measured(lambda v: v.get('reason') == 'judge-unavailable' and v['action'] == 'decide', 'missing question after the outage')
    require(outage['phase'] == 'running' and outage['motion'] == 'true' and outage['cards']['p1']['state'] == 'deciding', 'outage stopped the others')
    capture('twenty-outage')
    step('keep')
    kept = measured(lambda v: v['cards']['p1']['state'] == 'accepted' and not v.get('reason'), 'decision of the lead not shown')
    require(kept['cards']['p1']['kept'] and kept['origin'] == before['origin'] and node() == pid, 'lost the original observer')
    record(issues=8, fronts=5, plans=20, dependencies=19, workers=5, refreshed=True, background=True,
           same_observer=True, seq=[v['seq'] for v in [before, waiting, plan, active, outage, kept]])
    repaired = repair(agent, kept)
    require(repaired['pulses'] and 'p2' in repaired['cards'], 'repaired only the shell')
    capture('twenty-recovered')
    def amber():
        observed = observe(MOTION)
        require(observed and not observed['failures'], 'unreliable feedback animation')
        return any(trace['amber'] for trace in observed['traces'].values())
    for n, restart in enumerate(('attempt-two', 'attempt-three'), 1):
        event('concern', 3, n + 4)
        rejected = measured(lambda v: v.get('back') == 'requested' and v.get('reason') == 'unsupported', 'missing opinion for the lead')
        require(rejected['action'] == 'decide' and rejected['judge'] == 'rejected' and rejected['phase'] == 'running'
                and amber(), 'inactive return')
        capture('twenty-return-' + str(n))
        step('redo')
        accepted = measured(lambda v: v['cards']['p3'].get('back') == 'accepted', 'decision not shown')
        require(accepted['pulses'] and accepted['active'] == 3 and accepted['cards']['p3']['round'] == str(n + 1), 'other fronts stopped')
        third = event(restart, 4, n + 5)
        require(third['origin'] == repaired['origin'] and third['cards']['p3']['back'] == 'started',
                'did not restart in the same document')
        record(request=n, automatic=True, other_active=3)
    event('approve', 3, 7)
    accepted = measured(lambda v: v['cards']['p3']['state'] == 'accepted' and not v['cards']['p3'].get('back'),
                        'corrected delivery not approved with the original observation')
    require(not amber() and accepted['phase'] == 'running' and accepted['origin'] == repaired['origin'],
            'stale approval retained')
    require(ctl('state')['focused']['id'] == agent, 'recovery stole CLI focus')
    capture('twenty-approved')
    original = pane('browser')['pane']
    require(inspect()['panel']['back'], 'no prior scrubbed history entry')
    with revocation():
        plugin('back')
    until(lambda: (p := inspect()['panel'])['forward'] and not p['driven'], 'back retained browser automation')
    current = inspect()
    require(current['panel']['scrubbed'] and not node() and pane('browser', current)['pane'] == original
            and current['focused'] == agent, 'back exposed the old grant, replaced the panel or took focus')
    record(back_scrubbed=True, back_grant=False, undriven=True, panel=original, cli=agent)
    step('end')
    step('exit')


def observer_loss(agent, prior):

    def close():
        plugin('close_page')
        until(lambda: not pane('browser'), 'browser stayed after close')

    def reopen():
        palette_reopen()
        v = measured(lambda v: v['total'] == prior['total'], 'fresh authorized view')
        until(lambda: ctl('state')['focused']['id'] == agent, 'manual reopen focus')
        require(v['origin'] != prior['origin'] and node(), 'old document reused')
        check_dock(inspect()['panel'])
        return v

    if CASE == 'one':
        with revocation():
            plugin('reuse')
        until(lambda: inspect()['panel']['blank'], 'not on replacement page')
        until(lambda: not inspect()['panel']['driven'], 'retained user navigation')
        require(inspect()['panel']['blank'] and not node() and not (BOX / 'repair').exists(), 'overwrote user navigation')
        record(repurposed=True, untouched=True, undriven=True)
        close()
    else:
        with revocation():
            close()
    before = reopen()
    record(explicit_reopen=before['seq'], document_changed=True, cli=agent)
    before = repair(agent, before)
    time.sleep(2.25)
    # Kill only the verified observer subprocess belonging to this fixture.
    # Check EOF preserves the last real view rather than success.
    with revocation() as fd:
        signal.pidfd_send_signal(fd, signal.SIGKILL)
    lost = measured(feed='disconnected')
    motion(agent, 'disconnected', lost)
    require(lost['lost'] and lost['seq'] >= before['seq'] and not lost['pulses']
            and lost['total'] == prior['total'] and lost['finalize'] != 'ready', 'lost transport misreported')
    time.sleep(2.25)
    require(pane('agent')['pane'] == agent and not node(), 'transport loss replaced CLI')
    until(lambda: not inspect()['panel']['driven'], 'permanent loss retained Browser automation')
    close()
    restored = reopen()
    record(loss=lost['seq'], reopened=restored['seq'], cli=agent)
    return restored


def reject_reopen():
    prior = inspect()
    require(not pane('browser', prior) and not node(), 'terminal still had a live observer')
    palette_reopen()
    ctl('key', 'Escape')
    ctl('key', REOPEN_KEY)
    ctl('wait', '2250')
    state = inspect()
    require(not node() and not pane('browser', state) and state['browser_opens'] == prior['browser_opens']
            and state.get('focused') == prior.get('focused'), 'reopened terminal or changed focus')


def terminal(agent, prior):
    with revocation():
        step('cancel' if COUNT == 24 else 'end')
    last = measured(lambda v: v['terminal'] == 'true', 'terminal delivery', feed='terminal')
    require(last['seq'] > prior['seq'] and last['finalize'] != 'ready' and last['pulses'] == 0, 'false terminal success')
    if COUNT == 24:
        require(last['phase'] == 'cancelled' and not last['active'] and last['unconfirmed'] == 64,
                'cancel conflated with confirmed stop')
        step('end')
    # Wait for the host status pass, not an input that reactivates the page.
    time.sleep(2.25)
    until(lambda: not inspect()['panel']['driven'], 'terminal retained Browser automation')
    frozen = measured(feed='terminal')
    motion(agent, 'terminal', frozen)
    require(last['seq'] == frozen['seq'] and frozen['cards'] == last['cards'], 'terminal not frozen')
    close_docked_browser(agent)
    reject_reopen()
    record(terminal=frozen['phase'], seq=frozen['seq'], retained=frozen['total'], frozen=True, revoked=True)
    step('exit')


def prepare():
    repo = BOX / 'repo'
    repo.mkdir()
    def git(*args):
        return sp.check_output(['git', *args], cwd=repo, stderr=sp.DEVNULL, text=True).strip()
    git('init', '-b', 'main')
    (repo / 'tracked').write_text('local_only=true\n' if CASE == 'recovery' else 'fixture\n')
    git('add', 'tracked')
    git('-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid', 'commit', '-m', 'base')
    git('branch', 'dev')
    git('clone', '--bare', '.', '../remote.git')
    git('remote', 'add', 'upstream', str(BOX / 'remote.git'))
    git('fetch', 'upstream', 'dev:refs/remotes/upstream/dev')
    git('worktree', 'add', '-b', 'issue/7', '../repo.worktrees/issue-7', 'upstream/dev')
    (BOX / 'base').write_text(git('rev-parse', 'upstream/dev'))
    if CASE == 'chat':
        chat = BOX / 'chat'
        chat.mkdir()
        for name in ('alpha', 'beta'):
            child = chat / name
            child.mkdir()
            (child / 'tracked').write_text(name + '\n')
            for args in (('init', '-b', 'main'), ('add', 'tracked'),
                    ('-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid', 'commit', '-m', 'base')):
                sp.check_output(['git', *args], cwd=child, stderr=sp.DEVNULL)


def delayed_take():
    until((BOX / 'held').exists, 'successful consumed take', 20)
    initial = inspect()
    loading = pane('tern-glab-tui.loading', initial)
    origin = pane('tern-glab-tui.fixture', initial)
    require(loading and origin and not pane('agent', initial), 'bad handoff setup')
    target = 'loading' if CASE == 'late-loading' else 'origin'
    closing = loading if target == 'loading' else origin
    plugin('close_' + target)
    until(lambda: not pane(closing['block']), 'close ' + target)
    (BOX / 'release').touch()
    until((BOX / 'delivered').exists, 'delayed success delivery')
    until((BOX / 'result').exists, 'matching failure notification')
    result = (BOX / 'result').read_text()
    after = inspect()
    record(take='consumed success', closed=target, result=result, agent=bool(pane('agent', after)))
    require(result == 'agent_start_failed' and not pane('agent', after) and not pane('browser', after)
            and not (BOX / 'flags').exists() and not node(), 'launched despite closed ' + target)
    require(not pane('tern-glab-tui.loading', after), 'stale Preparing pane')
    require((target == 'origin' or pane('tern-glab-tui.fixture', after)['pane'] == origin['pane'])
            and pane('terminal', after)['pane'] == pane('terminal', initial)['pane'], 'closed unrelated pane')


def desktop():
    prepare()
    display = 'private'
    with (BOX / 'session.log').open('wb') as log:
        bus = sp.Popen(['/usr/bin/dbus-daemon', '--nofork', '--config-file=' + str(BOX / 'session.conf')],
                       stdout=log, stderr=log)
    until(lambda: (RUNTIME / 'dbus').is_socket(), 'private session bus', 4)
    with (BOX / 'weston.log').open('wb') as log:
        weston = sp.Popen(['weston', '--backend=headless', '--renderer=pixman', '--socket=' + display,
                           '--no-config', '--width=2800', '--height=1800', '--idle-time=0'], stdout=log, stderr=log)
    until(lambda: (RUNTIME / display).is_socket(), 'private Weston', 4)
    os.environ['WAYLAND_DISPLAY'] = display
    version = sp.check_output(['tern', '--version'], text=True, stderr=sp.DEVNULL)
    release = re.search(r'\b(\d+)\.(\d+)\.(\d+)\b', version)
    require(release and tuple(map(int, release.groups())) >= (1, 0, 6), 'Tern 1.0.6 or newer required')
    (BOX / 'count').write_text(str(COUNT))
    if CASE == 'hot-reload':
        (BOX / 'hot-case').touch()
    if CASE == 'recovery':
        (BOX / 'recovery').touch()
    if CASE.startswith('late-'):
        (BOX / 'delay').touch()
    require(bus.poll() is None, 'session bus exited')
    if CASE.startswith('standalone'):
        (BOX / 'standalone').touch()
        with (BOX / 'window.log').open('wb') as log:
            sp.Popen(['tern', str(BOX / 'home')], stdout=log, stderr=log)
        standalone()
        return
    if CASE == 'chat':
        with (BOX / 'window.log').open('wb') as log:
            app = sp.Popen(['tern', '--control', CTL, str(BOX / 'home')], stdout=log, stderr=log)
        until(lambda: CTL.is_socket() and ctl('state', optional=True), 'Tern desktop startup', 25)
        chat()
        require(weston.poll() is None and app.poll() is None, 'desktop exited')
        return
    with (BOX / 'window.log').open('wb') as log:
        app = sp.Popen(['tern', '--control', CTL, str(BOX / 'home')], stdout=log, stderr=log)
    until(lambda: CTL.is_socket() and ctl('state', optional=True), 'Tern desktop startup', 25)
    if COUNT == 24 or CASE == 'reduced':
        (BOX / 'race').write_text('agent' if COUNT == 24 else 'browser')
    if CASE.startswith('panel-'):
        (BOX / 'race').write_text(CASE)
    if CASE in ('eight', 'recovery'):
        require(inspect()['links'] == 'Browser', 'external links not configured')
        width, height = ('1568', '1000') if CASE == 'recovery' else ('1154', '770')
        ctl('resize', width, height)
    plugin('fixture')
    for index in range(0 if COUNT == 1 else 1, 3):
        until(lambda: ctl('state')['picker'], 'picker ' + str(index))
        if not index:
            ctl('type', 'Swarm')
            until(lambda: ctl('state')['picker']['query'] == 'Swarm', 'mode picker')
        ctl('key', 'Enter')
    if CASE.startswith('late-'):
        delayed_take()
        return
    if CASE == 'recovery':
        recovery()
        return
    if CASE == 'reload':
        reload_panel()
        return
    if CASE == 'hot-reload':
        hot_reload()
        return
    if CASE == 'eight':
        document = slow_start()
    until(lambda: stage() == 'plan', 'CLI plan', 25)
    state = inspect()
    cli = pane('agent', state)
    require(cli and not cli['exited'] and state['host']['kind'] == 'local', 'no local CLI')
    agent = cli['pane']
    if COUNT == 24:
        origin = pane('tern-glab-tui.fixture', state)['pane']
        require(state['focused'] == origin and pane('browser', state) is None and node() is None, 'late auto-dock after focus change')
        record(race='user left CLI at launch', focus=origin, cli=agent, skipped=True)
        plugin('cli')
        plugin('swarm_flow')
    if CASE.startswith('panel-'):
        panel_race(agent)
        return
    if CASE == 'unavailable':
        def missing():
            return (BOX / 'logs/tern.log').read_text(errors='replace').count('Swarm viewer: bundle')
        until(lambda: missing() == 1, 'missing bundle not reported')
        require(state['focused'] == agent and not node() and not pane('browser'), 'missing bundle changed CLI')
        step('inspect')
        until(lambda: projection()['summary']['spawns']['active'] == 1, 'missing bundle cancelled Swarm')
        # Do not reinstall the watched package: Tern would reload the plugin
        # and deliberately revoke the original launch, not retry its view.
        plugin('swarm_flow')
        until(lambda: missing() == 2, 'retry did not report missing bundle')
        require(pane('agent')['pane'] == agent and not node() and not pane('browser'), 'retry replaced CLI')
        type_into_cli(agent)
        record(missing_bundle=True, retry=True, cli=agent, active=1)
        step('end')
        step('exit')
        return
    initial = measured(lambda v: 'p2' in v['cards'], 'missing real Browser beside CLI')
    check_dock(inspect()['panel'], focused=CASE != 'reduced')
    if CASE == 'reduced':
        # The user switched away from this specific Browser while opening.
        # No late focus restoration is allowed, including after layout settles.
        origin = pane('tern-glab-tui.fixture')['pane']
        require(not (BOX / 'race').exists() and ctl('state')['focused']['id'] == origin, 'stole focus after manual switch')
        record(race='user left Browser', focus=origin, cli=agent, respected=True)
        plugin('cli')
    until(lambda: ctl('state')['focused']['id'] == agent, 'CLI focus not restored')
    browser = pane('browser')
    require(browser and browser['tab'] == cli['tab'], 'dock ownership')
    require(node(), 'no dedicated Node child')
    frame = projection()
    expected_depth = 3 if COUNT == 1 else 4
    fronts, plans = (5, 14) if COUNT == 8 else (COUNT, 3 * COUNT)
    require(len(frame['fronts']) == fronts and len(frame['cards']) == plans, 'plan shape')
    require(frame['capacity'] == {'depth': expected_depth, 'concurrency': 64}, 'profile')
    record(desktop='Tern ' + release[0], issues=COUNT, plans=len(frame['cards']), capacity=frame['capacity'],
           cli=agent, browser=browser['pane'], tab=cli['tab'], fixture_node=True, seq=initial['seq'])
    if CASE == 'reduced':
        prior = event('inspect', 1, 1, ('p1', 's1'))
        require(prior['reduced'] and not prior['pulses'], 'reduced motion ignored')
        record(reduced=True, pulses=prior['pulses'])
        motion(agent, 'reduced', prior)
        owner_lost(agent, prior)
        return
    if CASE == 'managed-resume':
        managed_resume(agent)
        return
    if CASE == 'resolved':
        resolved(agent)
        require(weston.poll() is None and app.poll() is None, 'desktop exited')
        return
    prior = one(agent) if COUNT == 1 else six(agent) if COUNT == 6 else eight(agent, document) if COUNT == 8 else twentyfour()
    if COUNT == 1:
        prior = observer_loss(agent, prior)
    terminal(agent, prior)
    require(weston.poll() is None and app.poll() is None, 'desktop exited')


def cleanup():
    if CTL.is_socket():
        try:
            ctl('quit', optional=True, timeout=2)
        except (RuntimeError, ValueError, OSError):
            pass
    # Also reap processes disassociated from their groups, without looking
    # up names, foreign sessions or any pre-existing socket.
    children = Path('/proc/self/task') / str(os.getpid()) / 'children'
    for sig in [signal.SIGTERM] * 8 + [signal.SIGKILL] * 12:
        try:
            while os.waitpid(-1, os.WNOHANG)[0]:
                pass
        except ChildProcessError:
            return
        for pid in children.read_text().split():
            try:
                os.kill(int(pid), sig)
            except ProcessLookupError:
                pass
        time.sleep(.05)
    raise RuntimeError('failed to reap isolated children')


def stop(sig, _):
    raise SystemExit(124 if sig == signal.SIGALRM else 128 + sig)


for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGALRM):
    signal.signal(sig, stop)
signal.alarm(180)
try:
    desktop()
except Exception as error:
    failure = str(error) if isinstance(error, RuntimeError) else type(error).__name__
    trace = error.__traceback__
    while trace.tb_next:
        trace = trace.tb_next
    record(failure=failure, line=trace.tb_lineno, case=CASE)
    if CTL.is_socket():
        try:
            record(**inspect())
            if (BOX / 'flags').exists():
                record(listener=bool(node()), projection=source().is_file())
            if (BOX / 'reload-status').exists():
                record(reload_status=json.loads((BOX / 'reload-status').read_text()))
            view = observe()
            if not view and pane('browser'):
                record(page=observe("""() => {
                    const v = document.querySelector('#viewer');
                    return { app: !!v, layout: !!document.querySelector('.react-flow__viewport'),
                        waiting: v?.dataset.feed === 'connecting', disconnected: v?.dataset.feed === 'disconnected',
                        subscribed: v?.dataset.subscribed === 'true', pending: !!v?.dataset.reload,
                        reload: performance.getEntriesByType('navigation')[0]?.type === 'reload',
                        active: Number(v?.dataset.active), cards: document.querySelectorAll('[data-card]').length,
                        sameOrigin: location.hostname === '127.0.0.1', hashGone: !location.hash };
                }"""))
            if view and view['safe']:
                (OUT / 'diagnostic.json').write_text(json.dumps(view, ensure_ascii=False, indent=2))
                record(seq=view['seq'], feed=view['feed'], active=view['active'], camera=view['camera'],
                       size=[view['width'], view['height']], failures=view['failures'][:5])
        except (sp.TimeoutExpired, RuntimeError):
            pass
    raise SystemExit(1)
finally:
    signal.alarm(0)
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    signal.signal(signal.SIGINT, signal.SIG_IGN)
    try:
        cleanup()
        record(reaped=True)
    finally:
        counts = diagnostics.export(BOX, OUT)
        record(native_lines=counts)
    if sys.exc_info()[0] is None:
        require({'weston.log', 'window.log', 'tern.log', 'tern-daemon.log'} <= counts.keys(),
                'missing desktop logs')
