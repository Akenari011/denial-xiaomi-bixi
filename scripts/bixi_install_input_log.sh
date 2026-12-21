#!/system/bin/sh
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
ROOT=/data/local/tmp/d
trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }
mkdir -p "$ROOT/usr/local/bin"
cat > "$ROOT/usr/local/bin/bixi-input-log.py" <<'EOF'
#!/usr/bin/env python3
import glob, os, select, struct, time
OUT = '/var/log/bixi-input.log'
FORMAT = 'llHHi'
SIZE = struct.calcsize(FORMAT)
def log(text):
    with open(OUT, 'a', buffering=1) as f:
        f.write(text + '\n')
def device_name(path):
    node = os.path.basename(path)
    try:
        with open('/sys/class/input/%s/device/name' % node) as f:
            return f.read().strip().replace(' ', '_')
    except OSError:
        pass
    try:
        with open('/sys/class/input/%s/name' % node) as f:
            return f.read().strip().replace(' ', '_')
    except OSError:
        return 'unknown'
fds = {}
def scan():
    for path in sorted(glob.glob('/dev/input/event*')):
        if path in fds: continue
        try:
            fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK)
            name = device_name(path)
            fds[path] = (fd, name)
            log('opened %s %s' % (path, name))
        except OSError as e:
            log('open failed %s: %s' % (path, e))
try:
    with open('/proc/bus/input/devices') as f:
        for line in f:
            if line.startswith(('N: ', 'H: ', 'P: ')):
                log('device ' + line.strip())
except OSError:
    pass
log('started pid=%d' % os.getpid())
scan()
while True:
    if not fds:
        scan(); time.sleep(2); continue
    try:
        ready, _, _ = select.select([p[0] for p in fds.values()], [], [], 2.0)
    except OSError:
        ready = []
    for fd in ready:
        path = next((p for p, (f, n) in fds.items() if f == fd), None)
        if path is None: continue
        name = fds[path][1]
        try:
            data = os.read(fd, SIZE * 64)
        except OSError as e:
            log('%s read error %s' % (name, e)); continue
        for off in range(0, len(data) - SIZE + 1, SIZE):
            sec, usec, typ, code, val = struct.unpack_from(FORMAT, data, off)
            if typ in (1, 5):
                log('%s %s t=%.6f type=%d code=%d value=%d' % (path, name, sec + usec / 1e6, typ, code, val))
    scan()
EOF
chmod 755 "$ROOT/usr/local/bin/bixi-input-log.py"
cat > "$ROOT/etc/systemd/system/bixi-input-log.service" <<'EOF'
[Unit]
Description=Log bixi power/lid/touch input events
After=systemd-udevd.service
Wants=systemd-udevd.service

[Service]
Type=simple
ExecStart=/usr/bin/python3 /usr/local/bin/bixi-input-log.py
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF
mkdir -p "$ROOT/etc/systemd/system/multi-user.target.wants"
ln -sf /etc/systemd/system/bixi-input-log.service "$ROOT/etc/systemd/system/multi-user.target.wants/bixi-input-log.service"
rm -f "$ROOT/var/log/bixi-input.log"
sync
umount "$ROOT"
echo "INSTALL_INPUT_LOG_OK"
