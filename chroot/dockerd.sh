#!/data/data/com.termux/files/usr/bin/bash
# dockerd.sh - run the Docker daemon for a chroot instance on Android.
#
# Usage: ./dockerd.sh start|stop|status [instance]
#
# Three Android quirks shape this file:
#
#  1. netd installs rules with Android-only extensions (xt_IDLETIMER, xt_TAG).
#     A chroot's iptables must re-serialise the whole table on every commit
#     and fails with "No chain/target/match by that name", so dockerd runs
#     with --iptables=false and docker-net.sh does NAT with Android's own
#     iptables.
#  2. Android's policy routing has no "lookup main" rule, so a bridge route
#     in the main table is never used and containers cannot even reach their
#     gateway. docker-net.sh adds table 100 with preference-90 rules.
#  3. runc needs the instance root to be a mount point (it remounts "/"), and
#     containerd looks up /proc/self/mountinfo for its directories. Both are
#     satisfied by running the daemon in its own private mount namespace with
#     those paths bind-mounted onto themselves.
#
# The daemon keeps that namespace alive; that is why start detaches with
# setsid instead of running dockerd in the calling shell.

set -u

SELF_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
SELF="$SELF_DIR/$(basename -- "${BASH_SOURCE[0]}")"
# shellcheck source=lib.sh
. "$SELF_DIR/lib.sh"

CMD=${1:-start}
NAME=${2:-${CHROOT_NAME:-ubuntu}}

valid_name "$NAME" || { echo "Invalid instance name: '$NAME'" >&2; exit 1; }
path_exists "$NAME" || { echo "No such instance: $(instance_path "$NAME")" >&2; exit 1; }

DEST=$(instance_path "$NAME")
LOG="$DEST/var/log/dockerd.log"

daemon_pids() {
    rsh "ps -A -o PID,NAME 2>/dev/null | awk '\$2 ~ /^(dockerd|containerd|containerd-shim)/ {print \$1}'"
}

wait_socket() {
    local i
    for i in $(seq 1 40); do
        rsh "[ -S $(shq "$DEST/run/docker.sock") ]" && return 0
        sleep 1
    done
    return 1
}

start_in_ns() {
    # Running inside the private mount namespace now.
    local py=/data/data/com.termux/files/usr/bin/python3

    # Keep dockerd's own mounts out of the phone's mount table.
    "$py" -c 'import ctypes; ctypes.CDLL(None, use_errno=True).mount(None, b"/", None, 0x44000, None)' 2>/dev/null

    rsh "mkdir -p $(shq "$DEST/dev/pts") $(shq "$DEST/dev/shm") $(shq "$DEST/proc") \
        $(shq "$DEST/sys/fs/cgroup") $(shq "$DEST/data/local/tmp") $(shq "$DEST/var/log") \
        $(shq "$DEST/var/lib/docker") $(shq "$DEST/run")"

    # The instance root must be a mount point: runc remounts "/" while
    # extracting layers and gets EINVAL otherwise.
    rsh "mount -o bind $(shq "$DEST") $(shq "$DEST")" || return 1
    rsh "mount -t proc proc $(shq "$DEST/proc")" || return 1
    rsh "mount -t sysfs sys $(shq "$DEST/sys")" || return 1
    rsh "mount -o rbind /dev $(shq "$DEST/dev")" || c_yellow "Could not bind /dev."
    rsh "mount -o bind /dev/pts $(shq "$DEST/dev/pts")" 2>/dev/null || true
    rsh "mount -t tmpfs tmpfs $(shq "$DEST/dev/shm")" || c_yellow "Could not mount /dev/shm."
    rsh "mount -o bind /sys/fs/cgroup $(shq "$DEST/sys/fs/cgroup")" || c_yellow "Could not bind /sys/fs/cgroup."
    rsh "mount -o bind /data/local/tmp $(shq "$DEST/data/local/tmp")" 2>/dev/null || true
    # containerd resolves its root through /proc/self/mountinfo; these paths
    # must therefore be mount points themselves.
    rsh "mount -o bind $(shq "$DEST/var/lib/docker") $(shq "$DEST/var/lib/docker")" 2>/dev/null || true
    rsh "mount -o bind $(shq "$DEST/run") $(shq "$DEST/run")" 2>/dev/null || true

    rsh "sh $(shq "$SELF_DIR/docker-net.sh") up" || c_yellow "Docker host networking setup failed."

    exec chroot "$DEST" /usr/bin/env -i \
        HOME=/root PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
        /usr/bin/dockerd \
        --exec-opt native.cgroupdriver=cgroupfs \
        --iptables=false --ip6tables=false --ip-masq=false \
        --data-root /var/lib/docker
}

case "$CMD" in
start)
    if [ "$(id -u)" != 0 ]; then
        exec su -c "$(shq "${BASH:-bash}") $(shq "$SELF") start $(shq "$NAME")"
    fi
    if [ "${DOCKERD_IN_NS:-0}" != 1 ]; then
        require_su
        old=$(daemon_pids)
        [ -n "$old" ] && { c_yellow "Docker is already running (pid $old)."; exit 0; }
        setsid unshare -m env DOCKERD_IN_NS=1 "$BASH" "$SELF" start "$NAME" \
            </dev/null >>"$LOG" 2>&1 &
        disown 2>/dev/null || true
        if wait_socket; then
            # Networks that already exist need their routes/FORWARD rules;
            # run it again here, after dockerd has recreated them.
            rsh "sh $(shq "$SELF_DIR/docker-net.sh") up" >/dev/null 2>&1 || true
            c_green "Docker is up for '$NAME'."
            rsh "chroot $(shq "$DEST") /usr/bin/docker info --format '{{.ServerVersion}}' 2>/dev/null" || true
        else
            c_red "Docker did not start; tail of $LOG:"
            tail -n 15 "$LOG" >&2 || true
            exit 1
        fi
        exit 0
    fi
    start_in_ns
    ;;
stop)
    pids=$(daemon_pids)
    if [ -z "$pids" ]; then
        c_yellow "Docker is not running."
    else
        for p in $pids; do rsh "kill $p" 2>/dev/null || true; done
        sleep 4
        for p in $(daemon_pids); do rsh "kill -9 $p" 2>/dev/null || true; done
        c_green "Docker stopped."
    fi
    rsh "sh $(shq "$SELF_DIR/docker-net.sh") down" >/dev/null 2>&1 || true
    ;;
status)
    if [ -n "$(daemon_pids)" ] && rsh "[ -S $(shq "$DEST/run/docker.sock") ]"; then
        c_green "running"
        rsh "chroot $(shq "$DEST") /usr/bin/docker ps --format '{{.Names}} {{.Status}}' 2>/dev/null"
    else
        c_red "stopped"
        exit 1
    fi
    ;;
*)
    echo "Usage: $0 start|stop|status [instance]" >&2
    exit 2
    ;;
esac
