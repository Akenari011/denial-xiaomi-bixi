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
import os, select, struct, time
DEVICES = [
    ('/dev/input/event0', 'pwrkey'),
    ('/dev/input/event2', 'gpio-keys'),
    ('/dev/input/event4', 'touch_inner'),
    ('/dev/input/event5', 'gesture_inner'),
    ('/dev/input/event6', 'touch_outer'),
    ('/dev/input/event7', 'gesture_outer'),
    ('/dev/input/event8', 'hinge_lid'),
]
OUT = '/var/log/bixi-input.log'
FORMAT = 'llHHi'
SIZE = struct.calcsize(FORMAT)
def log(text):
    with open(OUT, 'a', buffering=1) as f:
        f.write(text + '\n')
fds = {}
def open_all():
    for path, name in DEVICES:
        if path in fds: continue
        try:
            fds[path] = (os.open(path, os.O_RDONLY | os.O_NONBLOCK), name)
            log('opened %s %s' % (path, name))
        except OSError as e:
            log('open failed %s %s: %s' % (path, name, e))
open_all()
log('started pid=%d' % os.getpid())
while True:
    if not fds:
        open_all(); time.sleep(2); continue
    try:
        ready, _, _ = select.select([p[0] for p in fds.values()], [], [], 2.0)
    except OSError:
        ready = []
    if not ready:
        open_all(); continue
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
            if typ in (1, 5) or (typ == 3 and code in (0x35, 0x36, 0x39, 0x30, 0x31)):
                log('%s t=%.6f type=%d code=%d value=%d' % (name, sec + usec / 1e6, typ, code, val))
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
