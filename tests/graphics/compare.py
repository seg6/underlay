"""One-variable Wayland tests on an isolated APFS clone. See README.md."""
import argparse
from collections import deque
import ctypes as c
import json
import os
from pathlib import Path
import socket
import struct
import subprocess as sp
import tempfile
import threading
import time

lib = c.CDLL(None)
lib.clock_gettime_nsec_np.restype = c.c_uint64
PERIOD = round(1e9 / 60)


def now():
    return lib.clock_gettime_nsec_np(8)  # CLOCK_UPTIME_RAW


def packet(kind, data=b''):
    return struct.pack('<IHH', len(data), kind, 0) + data


def refreshes(clock, rows):
    # The receiver polls after each Mach message or timeout. A callback
    # can arrive after newer frames, so preserve the actual vsync time.
    if clock is None:
        tick = now() + PERIOD
        while True:
            t = now()
            if t < tick:
                yield ()
            else:
                tick += ((t - tick) // PERIOD) * PERIOD
                yield ((tick, PERIOD),)
                tick += PERIOD
    os.set_blocking(clock.stdout.fileno(), False)
    data = b""
    while clock.poll() is None:
        data += clock.stdout.read() or b""
        ready = []
        while b"\n" in data:
            line, data = data.split(b"\n", 1)
            tick, target, emitted = map(int, line.split())
            rows.append(['link', now(), tick, target, emitted])
            ready.append((tick, target - tick))
        yield ready
    raise RuntimeError('Display clock stopped')


def present(port, conn, rows, stopped, reader, clock):
    # Mach header, cursor metadata, maximum BGRA sprite and trailer.
    buf = c.create_string_buffer(24 + 20 + 128 * 128 * 4 + 64)
    pending = deque()
    ticks = refreshes(clock, rows)
    while not stopped.is_set():
        rc = lib.mach_msg(buf, 0x102, 0, len(buf), port, 1, 0)
        t = now()
        for tick, period in next(ticks):
            shown = None
            while pending and pending[0][0] <= tick:
                _, shown = pending.popleft()
            if shown:
                slot, generation, index, seq, *sample = shown
                conn.sendall(packet(3, struct.pack('<IIIIQQ', slot, generation, index, period, seq, tick)))
                rows.append(['vsync', now(), generation, seq, tick, *sample])
        if rc == 0x10004003:  # MACH_RCV_TIMED_OUT
            continue
        if rc:
            raise OSError(hex(rc))
        kind, = struct.unpack_from('<I', buf, 20)
        if kind == 0x5502:
            frame = struct.unpack_from('<IIIIQQIIIIQI', buf, 24)
            rows.append(['frame', t, *frame])
            next_frame = frame[0], frame[1], frame[2], frame[4]
            if reader:
                next_frame += reader.sample(frame[2]), t
            pending.append((t, next_frame))
        elif kind == 0x5505:
            rows.append(['move', t, *struct.unpack_from('<Iii', buf, 24)])
        elif kind == 0x5504:
            rows.append(['shape', t, *struct.unpack_from('<IIIII', buf, 24)])
        elif kind in (0x5501, 0x5503):
            pending.clear()
            if reader:
                reader.reset(buf if kind == 0x5501 else None)
            if kind == 0x5501:
                rows.append(['ring', t, *struct.unpack_from('<IIII', buf, 76)])
        lib.mach_msg_destroy(buf)


def workload(vm, args, guest, conn, rows):
    for _ in range(120):
        if vm.poll() is not None:
            raise RuntimeError(vm.returncode)
        desktop = guest("pgrep -u 1000 -x -l 'plasmashell|gnome-shell|Hyprland'", False)
        if desktop.returncode == 0:
            (args.out / 'desktop.txt').write_text(desktop.stdout)
            break
        time.sleep(.25)
    else:
        raise TimeoutError('Desktop did not start')
    flags = guest('cd /sys/module/virtio_gpu/parameters; cat host_vblank cursor_hotspot').stdout.split()
    print('host_vblank, cursor_hotspot', flags, flush=True)
    if flags != ['N' if args.variant == 'guest' else 'Y', 'Y' if args.variant == 'hotspot' else 'N']:
        raise RuntimeError('Kernel options did not apply')
    # A non-master client only enumerates planes. No modesets.
    planes = guest("""python3 - <<'END'
import fcntl, os, struct
fd = os.open('/dev/dri/card0', os.O_RDWR)
if open('/sys/module/virtio_gpu/parameters/cursor_hotspot').read().strip() == 'N':
    for cap in [8, 9]:  # DRM_CAP_CURSOR_WIDTH, DRM_CAP_CURSOR_HEIGHT
        res = fcntl.ioctl(fd, 0xc010640c, struct.pack('QQ', cap, 0))  # DRM_IOCTL_GET_CAP
        assert struct.unpack_from('Q', res, 8)[0] == 128, 'HiDPI cursor plane unavailable'
for cap in [3, 6]:  # DRM_CLIENT_CAP_ATOMIC, DRM_CLIENT_CAP_CURSOR_PLANE_HOTSPOT
    try:
        fcntl.ioctl(fd, 0x4010640d, struct.pack('QQ', cap, 1))
    except OSError as e:
        print(cap, e.errno)
        continue
    res = fcntl.ioctl(fd, 0xc01064b5, bytes(16))  # DRM_IOCTL_MODE_GETPLANERESOURCES
    print(cap, 'planes', struct.unpack_from('I', res, 8)[0])
END""")
    (args.out / 'planes.txt').write_text(planes.stdout)
    print(planes.stdout, flush=True)
    (args.out / 'variant.txt').write_text(f'{args.variant} {flags}\n')
    time.sleep(3)
    wayland = guest('for s in /run/user/1000/wayland-*; do if test -S "$s"; then basename "$s"; break; fi; done').stdout.strip()
    if not wayland.startswith('wayland-') or not wayland[8:].isdigit():
        raise RuntimeError(f"No Wayland socket for UID 1000: {wayland!r}")
    log = guest('journalctl -b _COMM=kwin_wayland -o cat | grep -i atomic || true')
    (args.out / 'atomic.txt').write_text(log.stdout)
    if args.app:
        from applications import measure
        return measure(args, guest, conn, rows, packet, now, wayland)
    if args.latency:
        from response import measure
        return measure(guest, wayland, conn, rows, packet, now, args.out)
    client = 'egl.py' if args.egl else 'animate.py'
    script = Path(__file__).with_name(client).read_text()
    workload = 'motion' if args.motion else args.variant
    if args.gl or args.egl:
        workload = 'egl' if args.egl else 'gl'
        script = Path(__file__).with_name('opengl.py').read_text() + '\n' + script
    if args.swap_stress:
        workload = 'swap-' + args.swap_stress
        (args.out / 'swap.txt').write_text(args.swap_stress)
    if args.patch:
        workload = 'patch'
        (args.out / 'patch.txt').write_text('128x128')
    if args.motion:
        # Keep the software cursor clear of the animation marker.
        conn.sendall(packet(2, struct.pack('<IHHIHHIHHI', 1, 3, 0, 10000, 3, 1, 10000, 0, 0, 0)))
        (args.out / 'motion.txt').write_text(str(args.motion))
    rows.append(['animation', now()])
    result = guest('runuser -u "$(id -nu 1000)" -- env XDG_RUNTIME_DIR=/run/user/1000 '
                   f'WAYLAND_DISPLAY={wayland} GDK_BACKEND=wayland python3 - '
                   + f"{workload} {args.motion}" + " <<'END'\n" + script + "\nEND")
    ticks = result.stdout
    if args.gl or args.egl:
        info, _, ticks = ticks.partition('\n')
        (args.out / 'renderer.txt').write_text(info)
        if not info.startswith('GL_RENDERER ') or 'venus' not in info.lower():
            raise RuntimeError(f'Missing Venus GL renderer: {info!r}')
    (args.out / 'ticks.txt').write_text(ticks)
    rows.append(['closed', now()])
    time.sleep(2)  # Keep closing effects out of the idle and pointer windows.
    rows.append(['idle', now()])
    time.sleep(1.4)
    rows.append(['pointer', now()])
    for i in range(120 * args.sweeps):
        # Reverse without repeating endpoints. The default 120 positions
        # stay identical to earlier traces.
        x = 5000 + (119 - abs(119 - i % 238)) * 120
        report = struct.pack('<IHHIHHIHHI', 1, 3, 0, x, 3, 1, 10000, 0, 0, 0)
        conn.sendall(packet(2, report))
        rows.append(['input', now(), x])
        time.sleep(.01)
    time.sleep(.2)
    rows.append(['done', now()])
    print('records', len(rows), flush=True)


def run(args):
    with tempfile.TemporaryDirectory(dir='/tmp', prefix='graphics-') as tmp, socket.socket(socket.AF_UNIX) as server:
        work = Path(tmp)
        port = c.c_uint()
        name = f'dev.underlay.test.{os.getpid()}'
        rc = lib.bootstrap_check_in(c.c_uint.in_dll(lib, 'bootstrap_port'), name.encode(), c.byref(port))
        if rc:
            raise OSError(rc)
        server.bind(str(work / 'control'))
        server.listen(1)
        server.settimeout(10)
        sp.run(['cp', '-c', args.base, work / 'disk'], check=True)
        cmdline = next(row.split('=', 1)[1] for row in Path(str(args.base) + '.conf').read_text().splitlines()
                       if row.startswith('arguments='))
        cmdline += f' virtio_gpu.host_vblank={int(args.variant != "guest")} virtio_gpu.cursor_hotspot={int(args.variant == "hotspot")}'
        env = dict(os.environ, UNDERLAY_EXEC=str(work / 'exec'), RUST_LOG='warn')
        args.out.mkdir(parents=True)
        (args.out / 'panel.txt').write_text(args.panel)
        (args.out / 'hz.txt').write_text(str(args.hz))
        reader = None
        if args.latency or args.motion or args.app:
            from response import Reader
            reader = Reader(motion=bool(args.motion), app=args.app)
        rows = []

        def guest(script, check=True):
            limit = 30 + 3 * args.motion / args.hz
            try:
                result = sp.run([args.cli, '-u', 'root', '--', 'sh', '-ec', script], env=env,
                                capture_output=True, timeout=limit, text=True)
            except sp.TimeoutExpired:
                # The command line can contain the entire embedded client.
                raise TimeoutError(f'{args.out}: guest command exceeded {limit:g}s') from None
            if check and result.returncode:
                raise RuntimeError(result.stdout + result.stderr)
            return result

        cmd = [args.vmm, '--disk', work / 'disk', '--kernel', args.kernel, '--cmdline',
               f'console=hvc0 {cmdline} rw quiet systemd.firstboot=off plymouth.enable=0',
               '--cpus', '4', '--memory', '4096', '--display', (f'3024x1964@{args.hz}/301x196' if args.panel == 'retina' else f'1920x1080@{args.hz}'),
               '--control', work / 'control', '--exec', work / 'exec', '--console', args.out / 'console',
               '--share-ro', f'underlay-kit={args.kit}', '--display-service', name]
        with (args.out / 'vm.log').open('w') as log, sp.Popen(cmd, env=env, stderr=log) as vm:
            try:
                with server.accept()[0] as conn:
                    conn.settimeout(10)
                    conn.sendall(packet(1, struct.pack('<II', 8, os.getpid())))
                    stop = threading.Event()
                    clock = None
                    if args.display_clock:
                        clock = sp.Popen([args.display_clock, str(args.hz)], stdout=sp.PIPE)
                    sink = threading.Thread(target=present, args=(port, conn, rows, stop, reader, clock), daemon=True)
                    sink.start()
                    try:
                        workload(vm, args, guest, conn, rows)
                        if not sink.is_alive():
                            raise RuntimeError('Frame receiver stopped')
                    finally:
                        stop.set()
                        sink.join(timeout=2)
                        if clock:
                            clock.terminate()
                            clock.wait(timeout=2)
                        if reader and not sink.is_alive():
                            reader.reset()
                        conn.sendall(packet(4))
            finally:
                (args.out / 'trace.json').write_text(json.dumps(rows, indent=None))
                try:
                    vm.wait(timeout=20)
                except sp.TimeoutExpired:
                    vm.kill()
                    raise
                if vm.returncode:
                    raise RuntimeError(vm.returncode)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ['base', 'kernel', 'kit', 'vmm', 'cli', 'out']:
        parser.add_argument('--' + key, type=Path, required=True)
    parser.add_argument('--variant', choices=['host', 'guest', 'hotspot', 'full'], default='host')
    parser.add_argument('--hz', type=int, choices=[60, 120], default=60)
    parser.add_argument('--display-clock', type=Path, help='compiled clock.swift helper')
    parser.add_argument('--panel', choices=['1080p', 'retina'], default='1080p')
    parser.add_argument('--sweeps', type=int, default=1, choices=range(1, 17), metavar='N')
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument('--latency', action='store_true')
    paint = parser.add_mutually_exclusive_group()
    paint.add_argument('--app', choices=['browser', 'editor'])
    paint.add_argument('--egl', action='store_true', help='pace OpenGL with Wayland EGL swaps')
    parser.add_argument('--swap-stress', choices=['sync', 'auto'],
                        help='resize and switch EGL swap intervals, with synchronous or default Venus presentation')
    paint.add_argument('--gl', action='store_true', help='draw --motion with OpenGL')
    paint.add_argument('--patch', action='store_true', help='animate only the marker during --motion')
    modes.add_argument('--motion', type=int, default=0, metavar='TICKS')
    args = parser.parse_args()
    if args.swap_stress and not args.egl:
        parser.error('swap stress requires --egl and --motion')
    if args.app == 'editor' and (args.motion or args.latency):
        parser.error('the editor test has its own fixed input sequence')
    if args.sweeps != 1 and (args.app or args.latency):
        parser.error('sweeps require a client that closes before pointer tests')
    if (args.patch or args.gl or args.egl or args.app == 'browser') and not args.motion:
        parser.error('paint options require motion')
    if args.motion and not 240 <= args.motion <= 14400:
        parser.error('motion needs 240 to 14400 ticks')
    if (args.latency or args.motion or args.app) and args.variant == 'full':
        parser.error('full only applies to the animation')
    PERIOD = round(1e9 / args.hz)
    run(args)
