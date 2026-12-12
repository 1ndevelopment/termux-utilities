import io, sys, os

p = os.path.expanduser("~/workspace/termux-utilities/chroot/lib.sh")
s = io.open(p, encoding="utf-8").read()
orig = s

s = s.replace(
"    for m in usr/bin/sudo sdcard sys proc dev/pts dev; do\n        is_mountpoint \"$dest/$m\" && return 0\n    done",
"    for m in usr/bin/sudo sdcard sys/fs/cgroup sys proc dev/shm dev/pts dev data/local/tmp; do\n        is_mountpoint \"$dest/$m\" && return 0\n    done")

s = s.replace(
'    rsh "mkdir -p $(shq "$dest/dev/pts") $(shq "$dest/proc") $(shq "$dest/sys") $(shq "$dest/sdcard")" || return 1',
'    rsh "mkdir -p $(shq "$dest/dev/pts") $(shq "$dest/dev/shm") $(shq "$dest/proc") $(shq "$dest/sys") $(shq "$dest/sys/fs/cgroup") $(shq "$dest/data/local/tmp") $(shq "$dest/sdcard")" || return 1')

old_sdcard = '    mount_new "$dest/sdcard" "mount -o bind /sdcard $(shq "$dest/sdcard")" 2>/dev/null || true'
new_block = '''    # /dev/shm: containers and several daemons need a writable shared memory
    # mount; Android's /dev has none.
    mount_new "$dest/dev/shm" "mount -t tmpfs tmpfs $(shq "$dest/dev/shm")" \\
        || c_yellow "Could not mount /dev/shm."
    # cgroup v2 is a separate mount, so a fresh sysfs does not show it. Bind
    # the host hierarchy so dockerd/systemd can see the controllers.
    mount_new "$dest/sys/fs/cgroup" "mount -o bind /sys/fs/cgroup $(shq "$dest/sys/fs/cgroup")" \\
        || c_yellow "Could not bind /sys/fs/cgroup."
    # runc writes its per-process spec to /data/local/tmp, which exists only
    # on the Android side; without it "docker exec" cannot find the file.
    mount_new "$dest/data/local/tmp" "mount -o bind /data/local/tmp $(shq "$dest/data/local/tmp")" \\
        2>/dev/null || true
''' + old_sdcard

if old_sdcard not in s:
    print("sdcard anchor missing")
    sys.exit(1)
s = s.replace(old_sdcard, new_block)

s = s.replace(
'    for m in usr/bin/sudo sdcard sys proc dev/pts dev; do\n        rsh "umount $(shq "$dest/$m") 2>/dev/null || umount -l $(shq "$dest/$m") 2>/dev/null || true"\n    done',
'    for m in usr/bin/sudo sdcard data/local/tmp sys/fs/cgroup dev/shm sys proc dev/pts dev; do\n        rsh "umount $(shq "$dest/$m") 2>/dev/null || umount -l $(shq "$dest/$m") 2>/dev/null || true"\n    done')

if s == orig:
    print("nothing changed")
    sys.exit(1)
io.open(p, "w", encoding="utf-8").write(s)
print("lib.sh patched: dev/shm=%d cgroup=%d tmp=%d" % (
    s.count("/dev/shm"), s.count("sys/fs/cgroup"), s.count("data/local/tmp")))
