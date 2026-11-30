"""Records the input devices of a kde-vm run and the events of known
gestures, for the evdev reader's tests (US-121, US-130).

Run through `zig build session -- kde-vm exec -- python3 -I
tests/linux/golden/evdev/capture.py > tests/linux/golden/evdev/vm.json`.
Every node's udev data and key bits come from udev's database and sysfs,
which anyone may read; only the pointers the udev rule grants are opened,
to record their absolute ranges and the events the launcher's hand sends
through QEMU.
"""
import base64, fcntl, glob, json, os, select, socket, struct, sys, time

def ioc(d, nr, size):
    return (d << 30) | (size << 16) | (ord('E') << 8) | nr

def eviocgabs(axis):
    return ioc(2, 0x40 + axis, 24)

def main():
    port = int(open('/run/nc/hand').read().strip())
    devices = []
    readable = {}
    for path in sorted(glob.glob('/dev/input/event*'), key=lambda p: int(p[len('/dev/input/event'):])):
        node = os.path.basename(path)
        st = os.stat(path)
        minor = os.minor(st.st_rdev)
        try:
            udev = open('/run/udev/data/c13:%d' % minor).read()
        except OSError:
            udev = ''
        name = open('/sys/class/input/%s/device/name' % node).read().strip()
        keys = open('/sys/class/input/%s/device/capabilities/key' % node).read().strip()
        d = {'node': node, 'name': name, 'udev': udev, 'key_caps': keys}
        try:
            fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK)
        except OSError:
            d['readable'] = False
        else:
            d['readable'] = True
            for axis, key in ((0, 'abs_x'), (1, 'abs_y')):
                buf = bytearray(24)
                try:
                    fcntl.ioctl(fd, eviocgabs(axis), buf)
                    d[key] = list(struct.unpack('6i', buf))
                except OSError:
                    pass
            readable[node] = (fd, name)
        devices.append(d)
    hand = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
    hand.connect((2, port))
    def ask(line):
        hand.sendall((line + '\n').encode())
        reply = b''
        while not reply.endswith(b'\n'):
            reply += hand.recv(64)
        assert reply.startswith(b'ok'), reply
        time.sleep(0.05)
    # Drop anything queued before the gestures.
    for fd, _ in readable.values():
        try:
            while os.read(fd, 4096):
                pass
        except BlockingIOError:
            pass
    for line in ('move 100 100', 'move 200 150', 'button 272 1', 'button 272 0',
                 'rel 5 -3', 'rel 9 0', 'button 273 1', 'button 273 0'):
        ask(line)
    time.sleep(0.2)
    events = {}
    for node, (fd, name) in readable.items():
        data = b''
        while True:
            r, _, _ = select.select([fd], [], [], 0)
            if not r:
                break
            try:
                chunk = os.read(fd, 4096)
            except BlockingIOError:
                break
            if not chunk:
                break
            data += chunk
        if data:
            events[node] = base64.b64encode(data).decode()
    json.dump({'gestures': ['move 100 100', 'move 200 150', 'button 272 1', 'button 272 0', 'rel 5 -3', 'rel 9 0', 'button 273 1', 'button 273 0'],
               'devices': devices, 'events': events}, sys.stdout, indent=1)
    sys.stdout.write('\n')

main()
