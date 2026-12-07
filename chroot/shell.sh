#!/data/data/com.termux/files/usr/bin/bash
# shell.sh - enter a chroot instance created by chroot-manager.sh
# Usage: ./shell.sh [name]   (default: alpine, or $CHROOT_NAME)

set -u

NAME="${1:-${CHROOT_NAME:-alpine}}"
BASE_DIR="${CHROOT_BASE:-/data/local/chroots}"
BASE_DIR="${BASE_DIR%/}"
DEST="$BASE_DIR/$NAME"

case "$NAME" in
    ''|*[!a-zA-Z0-9_-]*)
        echo "Invalid instance name: '$NAME'" >&2
        exit 1 ;;
esac
[ -d "$DEST" ] || { echo "No such instance: $DEST" >&2; exit 1; }

if ! su -c "id -u" 2>/dev/null | grep -qx 0; then
    echo "Root access not granted." >&2
    exit 1
fi

shq() { printf "'%s'" "${1//\'/\'\\\'\'}"; }
D=$(shq "$DEST")

# mountpoint exists in toybox; /proc/mounts is the fallback.
is_mountpoint() {
    su -c "mountpoint -q $(shq "$1") 2>/dev/null || grep -qF $(shq " $1 ") /proc/mounts"
}

unmount_all() {
    local m target
    for m in usr/bin/sudo dev/pts sys proc dev; do
        target="$DEST/$m"
        is_mountpoint "$target" || continue
        # A plain retry is enough; Android's toybox umount has no -l.
        if ! su -c "umount $(shq "$target") 2>/dev/null || { sleep 0.5; umount $(shq "$target") 2>/dev/null; }"; then
            echo "warning: could not unmount $target" >&2
        fi
    done
}

shell=/bin/sh
login=
if su -c "[ -x $D/bin/bash ]"; then
    shell=/bin/bash
    login=--login
elif ! su -c "[ -x $D/bin/sh ]"; then
    echo "No /bin/sh or /bin/bash in $DEST" >&2
    exit 1
fi

if ! su -c "
    set -e
    for m in dev proc sys dev/pts; do
        t=$D/\$m
        mkdir -p \"\$t\"
        case \$m in
            dev)     mount -o bind /dev \"\$t\" ;;
            proc)    mount -t proc proc \"\$t\" ;;
            sys)     mount -t sysfs sys \"\$t\" ;;
            dev/pts) mount -t devpts devpts \"\$t\" 2>/dev/null ||
                         echo 'warning: devpts not mounted' >&2 ;;
        esac
    done
"; then
    echo "Mount failed; cleaning up." >&2
    unmount_all
    exit 1
fi

# /data is nosuid, so bind a tmpfs copy over sudo to keep setuid working.
SHIM="$BASE_DIR/.shim"
if su -c "[ -f $D/usr/bin/sudo ]"; then
    su -c "mkdir -p $(shq "$SHIM")" 2>/dev/null
    is_mountpoint "$SHIM" || su -c "mount -t tmpfs tmpfs $(shq "$SHIM")" 2>/dev/null || true
    su -c "cp -af $D/usr/bin/sudo $(shq "$SHIM/$NAME-sudo") && chmod 4755 $(shq "$SHIM/$NAME-sudo")" 2>/dev/null &&
        su -c "mount --bind $(shq "$SHIM/$NAME-sudo") $D/usr/bin/sudo" 2>/dev/null || true
fi

# Unmount on Ctrl-C, kill, or normal exit.
trap unmount_all EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

envcmd=
if su -c "[ -x $D/usr/bin/env ]"; then
    envcmd="/usr/bin/env -i HOME=/root TERM=$(shq "${TERM:-xterm}") PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
fi

su -c "chroot $D $envcmd $(shq "$shell") $login"
