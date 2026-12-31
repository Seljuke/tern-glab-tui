"""Keep the native log streams, never their free text or parameters."""
import re

# The GUI, daemon, compositor and subprocesses can all print arbitrary command
# lines, addresses, filenames, session IDs or application data. Redacting only
# known URL formats cannot protect them. Emit a fixed diagnostic vocabulary in
# original order with one output row per input row, even for unclassified rows.
WORDS = frozenset('''
trace debug info message notice warn warning critical err error fatal panic
abort aborted crash crashed failure fail failed fails denied forbidden
unsupported invalid missing disabled enabled unavailable refused cannot unknown
not no found such file directory read write permission permissions access
timeout timed out skipped cancelled blocked stop stopped close closed opening
open opened load loaded loading unloading unload fallback
start started starting shutdown shutting down signal terminate terminating
terminated killed exit exited status received ready listening connecting connect
connected disconnected disconnect connection lost reset retry broken pipe
send receive sent bound bind binding address already in use
unexpected argument command process operation child spawn spawned run
running allocation allocate memory leak detected fault trap interrupt
frame render rendering renderer pixman backend module output input seat protocol
shell graphical display compositor socket server client bus session transport
sandbox sandboxed helper portal proxy gpu graphics device monitor context cache
cpu driver vulkan drm opengl egl gl hardware software acceleration adapter
service daemon control window plugin plugins block agent pane layout focus resize
swarm viewer authorization subscription bundle stale runtime remote delayed heartbeat
camera browser page view web event navigation request response
extension registration registered reload reloads host worker timer
tern weston headless native stencil wayland gtk gtk3 gdk glib dbus dbus-daemon
webkit webkitgtk webkitwebprocess webkitnetworkprocess webkitgpu
bwrap bubblewrap luau lua jit ipc tsp network node application
assertion assertionerror exception syntax stack traceback interpreter desktop
config settings read-only locked eof slow lag dropped ignored interrupted
sigterm sigint sigkill sigsegv sigabrt eacces enoent epipe econnrefused einval
'''.split())
TOKEN = re.compile(r'[a-z0-9-]+')


def export(box, output):
    root = output / 'native'
    root.mkdir(mode=0o700)
    sources = {name: box / name for name in ['session.log', 'weston.log', 'window.log']}
    folder = box / 'logs'
    for path in sorted(folder.iterdir()):
        # Only fixed names ever leave the disposable installation.
        name = path.name if path.name in ('tern.log', 'tern-daemon.log', 'tern-ctl.log') else f'extra-{len(sources)}.log'
        sources[name] = path
    counts = {}
    for name, path in sources.items():
        if path.is_symlink() or not path.is_file():
            continue
        count = 0
        with path.open(errors='replace') as src, (root / name).open('x') as dst:
            for count, line in enumerate(src, 1):
                words = []
                for token in TOKEN.findall(line.lower()):
                    if token in WORDS:
                        words.append(token)
                    elif not words or words[-1] != '[redacted]':
                        words.append('[redacted]')
                print(' '.join(words), file=dst)
        counts[name] = count
    return counts
