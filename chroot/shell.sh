#!/data/data/com.termux/files/usr/bin/bash
# shell.sh - enter a chroot instance created by chroot-manager.sh
# Usage: ./shell.sh [name]   (default: $CHROOT_NAME, then "ubuntu")
#
# The shell gets a private mount namespace, so its /dev, /proc, /sys and sudo
# shim cannot collide with other chroot shells. Everything is removed
# automatically when the shell exits.

set -u

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=lib.sh
. "$SCRIPT_DIR/lib.sh"

NAME="${1:-${CHROOT_NAME:-ubuntu}}"

valid_name "$NAME" || {
    echo "Invalid instance name: '$NAME'" >&2
    exit 1
}
path_exists "$NAME" || {
    echo "No such instance: $(instance_path "$NAME")" >&2
    exit 1
}

require_su
enter_instance "$NAME"
