#!/data/data/com.termux/files/usr/bin/bash
# enter.sh - prepare an instance and exec its shell.
#
# Normally started by enter_instance() through `unshare -m`, so every mount
# made here belongs to a private namespace and disappears when the shell
# exits. If the device has no unshare, the mounts are made normally and stay
# behind for the manager to unmount.
#
# Usage: enter.sh NAME SHELL LOGIN TERM [COMMAND]

set -u

if [ "$(id -u)" != 0 ]; then
    echo "enter.sh must run as root." >&2
    exit 1
fi

if [ "$#" -lt 4 ]; then
    echo "Usage: enter.sh NAME SHELL LOGIN TERM [COMMAND]" >&2
    exit 1
fi

NAME=$1
SHELL_BIN=$2
LOGIN=$3
TERM_NAME=${4:-xterm}
COMMAND=${5:-}

CHROOT_LIB_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)

# Already root: run root commands directly instead of asking su again.
rsh() { "$BASH" -c "$1"; }

# shellcheck source=lib.sh
. "$CHROOT_LIB_DIR/lib.sh"

DEST=$(instance_path "$NAME")

mount_instance "$NAME" || {
    c_red "Could not prepare '$NAME'."
    exit 1
}

ARGS=("$SHELL_BIN")
if [ -n "$COMMAND" ]; then
    ARGS=(/bin/sh -c "$COMMAND")
elif [ -n "$LOGIN" ]; then
    ARGS+=("$LOGIN")
fi

if [ -x "$DEST/usr/bin/env" ]; then
    exec chroot "$DEST" /usr/bin/env -i \
        HOME=/root TERM="$TERM_NAME" \
        PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
        "${ARGS[@]}"
else
    exec chroot "$DEST" "${ARGS[@]}"
fi
