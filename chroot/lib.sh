# shellcheck shell=bash
# lib.sh - shared helpers for chroot-manager.sh, shell.sh and enter.sh.
#
# Callers set BASE_DIR before sourcing this file, or pass CHROOT_BASE in the
# environment. Root commands go through rsh(); enter.sh replaces rsh() with a
# local runner because it already executes as root.

BASE_DIR="${BASE_DIR:-${CHROOT_BASE:-/data/local/chroots}}"
BASE_DIR="${BASE_DIR%/}"
CHROOT_LIB_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)

if ! declare -F rsh >/dev/null 2>&1; then
    rsh() { su -c "$1"; }
fi

# ---------- helpers ----------
# Messages go to stderr so they never get captured by $(...) command substitution.

c_red()    { printf '\033[31m%s\033[0m\n' "$*" >&2; }
c_green()  { printf '\033[32m%s\033[0m\n' "$*" >&2; }
c_yellow() { printf '\033[33m%s\033[0m\n' "$*" >&2; }
c_blue()   { printf '\033[34m%s\033[0m\n' "$*" >&2; }

# Quote a value for the /system/bin/sh command line used by su -c.
shq() { printf "'%s'" "${1//\'/\'\\\'\'}"; }

require_su() {
    if ! rsh "id -u" 2>/dev/null | grep -q '^0$'; then
        c_red "Root access not granted. Enable Termux in your KernelSU/Magisk manager and retry."
        exit 1
    fi
}

valid_name() {
    [[ "$1" =~ ^[a-zA-Z0-9_-]+$ ]]
}

instance_path() { printf '%s/%s\n' "$BASE_DIR" "$1"; }

instance_exists() {
    rsh "[ -d $(shq "$(instance_path "$1")") ]"
}

path_exists() {
    local p
    p=$(instance_path "$1")
    rsh "[ -e $(shq "$p") ] || [ -L $(shq "$p") ]"
}

is_mountpoint() {
    rsh "mountpoint -q $(shq "$1") 2>/dev/null || grep -qF $(shq " $1 ") /proc/mounts"
}

is_mounted() {
    is_mountpoint "$(instance_path "$1")/proc"
}

mounts_left() {
    local dest m
    dest=$(instance_path "$1")
    for m in usr/bin/sudo sdcard sys/fs/cgroup sys proc dev/shm dev/pts dev data/local/tmp; do
        is_mountpoint "$dest/$m" && return 0
    done
    return 1
}

# ---------- dns ----------

# Android does not keep a usable /etc/resolv.conf for chroots: DNS lives in
# netd, and many devices rewrite or block direct UDP/53 (VPN/Tailscale DNS,
# carrier filters). Discover the resolvers of the active network instead of
# hardcoding public ones, then verify resolution inside the chroot and fall
# back to TCP-only DNS when UDP is redirected.

dns_candidates() {
    local iface gw seen="" s
    iface=$(rsh "ip route get 1.1.1.1 2>/dev/null | sed -n 's/.* dev \\([^ ]*\\).*/\\1/p'" | head -n1)
    gw=$(rsh "ip route get 1.1.1.1 2>/dev/null | sed -n 's/.* via \\([0-9][0-9.]*\\).*/\\1/p'" | head -n1)
    {
        # Prefer the DNS of the interface that carries the default route.
        if [ -n "$iface" ]; then
            rsh "/system/bin/dumpsys connectivity 2>/dev/null | sed -n 's/.*InterfaceName: $iface .*DnsAddresses: \\[\\([^]]*\\)\\].*/\\1/p' | tr ',' '\\n'"
        fi
        # The default gateway is usually a working resolver too.
        [ -n "$gw" ] && printf '%s\n' "$gw"
        # Then every DNS server Android knows about (wifi + mobile).
        rsh "/system/bin/dumpsys connectivity 2>/dev/null | grep -oE 'DnsAddresses: \\[[^]]*\\]' | tr ',{}[] ' '\\n'"
        printf '8.8.8.8\n1.1.1.1\n'
    } | tr -d ' ' | sed 's#^/##' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' \
      | while IFS= read -r s; do
            case " $seen " in *" $s "*) continue ;; esac
            seen="$seen $s"
            printf '%s\n' "$s"
        done | head -n 6
}

# Pick a resolver client that exists inside the instance.
dns_probe_tool() {
    local dest="$1" p
    for p in /usr/bin/getent /bin/getent; do
        if rsh "[ -x $(shq "$dest$p") ]"; then
            printf '%s hosts example.com' "$p"
            return 0
        fi
    done
    for p in /usr/bin/nslookup /bin/nslookup; do
        if rsh "[ -x $(shq "$dest$p") ]"; then
            printf '%s example.com' "$p"
            return 0
        fi
    done
    if rsh "[ -x $(shq "$dest/bin/busybox") ]"; then
        printf '/bin/busybox nslookup example.com'
        return 0
    fi
    return 1
}

# write_resolv DEST USE_VC SERVER...
write_resolv() {
    local dest="$1" vc="$2" content s have=0
    shift 2
    if [ "$vc" = 1 ]; then
        content=$'options use-vc timeout:2 attempts:1\n'
    else
        content=$'options timeout:2 attempts:1\n'
    fi
    for s in "$@"; do
        [ -n "$s" ] || continue
        content+="nameserver $s"$'\n'
        have=1
    done
    [ "$have" = 1 ] || content+=$'nameserver 8.8.8.8\n'
    rsh "rm -f $(shq "$dest/etc/resolv.conf")"
    rsh "printf '%s' $(shq "$content") > $(shq "$dest/etc/resolv.conf")"
}

dns_probe() {
    local dest="$1" probe="$2" tmo=""
    rsh "command -v timeout >/dev/null 2>&1" && tmo="timeout 6"
    rsh "$tmo chroot $(shq "$dest") $probe" >/dev/null 2>&1
}

# Called after the instance is mounted, so the test uses the same /proc,
# /dev and resolver the shell will get.
configure_dns() {
    local name="$1" dest servers probe redir order vc s
    dest=$(instance_path "$name")
    servers=$(dns_candidates)
    [ -n "$servers" ] || servers=$'8.8.8.8\n1.1.1.1'

    if ! probe=$(dns_probe_tool "$dest"); then
        write_resolv "$dest" 0 $servers
        return 0
    fi

    # If Android rewrites UDP/53, plain UDP queries never reach the server.
    redir=0
    rsh "iptables -t nat -S OUTPUT 2>/dev/null | grep -q 'dport 53.*DNAT'" && redir=1
    [ "$redir" = 1 ] && order="1 0" || order="0 1"

    # Try each candidate until one actually answers; prefer TCP when UDP is
    # intercepted. A single working server avoids multi-server timeouts.
    for vc in $order; do
        while IFS= read -r s; do
            [ -n "$s" ] || continue
            write_resolv "$dest" "$vc" "$s"
            dns_probe "$dest" "$probe" && return 0
        done <<< "$servers"
    done

    write_resolv "$dest" 0 $servers
    c_yellow "Could not verify DNS inside '$name'; kept fallback resolvers."
    return 1
}

# ---------- mounts ----------

CHROOT_MADE_MOUNTS=()

# Mount $2 over $1 only when it is not already a mountpoint. New mounts are
# recorded so a failed setup can be rolled back without touching mounts that
# existed before this call.
mount_new() {
    local target="$1" cmd="$2"
    is_mountpoint "$target" && return 0
    rsh "$cmd" || return 1
    CHROOT_MADE_MOUNTS+=("$target")
    return 0
}

mount_rollback() {
    local i
    for ((i = ${#CHROOT_MADE_MOUNTS[@]} - 1; i >= 0; i--)); do
        rsh "umount $(shq "${CHROOT_MADE_MOUNTS[i]}") 2>/dev/null || umount -l $(shq "${CHROOT_MADE_MOUNTS[i]}") 2>/dev/null || true"
    done
    CHROOT_MADE_MOUNTS=()
}

# Android mounts /data with nosuid, which disables setuid sudo inside the
# chroot. Bind a tmpfs copy over usr/bin/sudo so it can still elevate.
shim_sudo() {
    local dest b shim
    dest=$(instance_path "$1")
    b="$dest/usr/bin/sudo"
    rsh "[ -f $(shq "$b") ]" || return 0
    is_mountpoint "$b" && return 0
    shim="$BASE_DIR/.shim"
    rsh "mkdir -p $(shq "$shim")" || return 0
    is_mountpoint "$shim" || rsh "mount -t tmpfs tmpfs $(shq "$shim")" 2>/dev/null || return 0
    rsh "cp -af $(shq "$b") $(shq "$shim/$1-sudo") && chmod 4755 $(shq "$shim/$1-sudo")" || return 0
    rsh "mount -o bind $(shq "$shim/$1-sudo") $(shq "$b")" 2>/dev/null || true
}

# Mount everything an instance needs. This is idempotent: existing mounts are
# reused instead of stacked, so entering the same instance from several shells
# cannot pile mounts on top of each other.
mount_instance() {
    local name="$1" dest
    dest=$(instance_path "$name")
    CHROOT_MADE_MOUNTS=()

    rsh "mkdir -p $(shq "$dest/dev/pts") $(shq "$dest/dev/shm") $(shq "$dest/proc") $(shq "$dest/sys") $(shq "$dest/sys/fs/cgroup") $(shq "$dest/data/local/tmp") $(shq "$dest/sdcard")" || return 1

    if ! mount_new "$dest/dev" "mount -o bind /dev $(shq "$dest/dev")"; then
        c_red "bind /dev failed"
        mount_rollback
        return 1
    fi
    # Bind the host devpts instead of mounting a fresh one. A new devpts
    # instance does not contain the terminal's pty node, so /dev/tty cannot be
    # opened inside the chroot and sudo cannot prompt for a password.
    mount_new "$dest/dev/pts" "mount -o bind /dev/pts $(shq "$dest/dev/pts")" \
        || c_yellow "Could not bind /dev/pts (terminal may be limited)."
    if ! mount_new "$dest/proc" "mount -t proc proc $(shq "$dest/proc")"; then
        c_red "proc mount failed"
        mount_rollback
        return 1
    fi
    if ! mount_new "$dest/sys" "mount -t sysfs sys $(shq "$dest/sys")"; then
        c_red "sysfs mount failed"
        mount_rollback
        return 1
    fi
    # /dev/shm: containers and several daemons need a writable shared memory
    # mount; Android's /dev has none.
    mount_new "$dest/dev/shm" "mount -t tmpfs tmpfs $(shq "$dest/dev/shm")" \
        || c_yellow "Could not mount /dev/shm."
    # cgroup v2 is a separate mount, so a fresh sysfs does not show it. Bind
    # the host hierarchy so dockerd/systemd can see the controllers.
    mount_new "$dest/sys/fs/cgroup" "mount -o bind /sys/fs/cgroup $(shq "$dest/sys/fs/cgroup")" \
        || c_yellow "Could not bind /sys/fs/cgroup."
    # runc writes its per-process spec to /data/local/tmp, which exists only
    # on the Android side; without it "docker exec" cannot find the file.
    mount_new "$dest/data/local/tmp" "mount -o bind /data/local/tmp $(shq "$dest/data/local/tmp")" \
        2>/dev/null || true
    mount_new "$dest/sdcard" "mount -o bind /sdcard $(shq "$dest/sdcard")" 2>/dev/null || true

    shim_sudo "$name"
    configure_dns "$name"
    return 0
}

# Android's toybox umount has no -l; try plain first, then lazy as a fallback.
unmount_instance() {
    local dest m
    dest=$(instance_path "$1")
    for m in usr/bin/sudo sdcard data/local/tmp sys/fs/cgroup dev/shm sys proc dev/pts dev; do
        rsh "umount $(shq "$dest/$m") 2>/dev/null || umount -l $(shq "$dest/$m") 2>/dev/null || true"
    done
    # The sudo shim is shared by instances, so only remove it when nothing
    # else has it busy.
    rsh "umount $(shq "$BASE_DIR/.shim") 2>/dev/null || true"
    ! mounts_left "$1"
}

# ---------- enter ----------

# Enter an instance in a private mount namespace. Each shell gets its own
# copy of /dev, /proc, /sys and the sudo shim, so concurrent shells (and the
# manager's explicit mount state) cannot unmount or stack on each other.
# Interactive shells also run on a real controlling pty so /dev/tty works.
# Everything is cleaned up automatically when the shell exits.
# If COMMAND is given, run it with /bin/sh instead of starting a shell.
enter_instance() {
    local name="$1" command="${2:-}" dest shell_bin login bash_bin ns
    valid_name "$name" || { c_red "Invalid instance name."; return 1; }
    path_exists "$name" || { c_red "Instance '$name' not found."; return 1; }

    dest=$(instance_path "$name")
    if rsh "[ -x $(shq "$dest/bin/bash") ]"; then
        shell_bin=/bin/bash
        login=--login
    elif rsh "[ -x $(shq "$dest/bin/sh") ]"; then
        shell_bin=/bin/sh
        login=
    else
        c_red "No /bin/bash or /bin/sh found in '$name'."
        return 1
    fi

    if [ -n "$command" ] && ! rsh "[ -x $(shq "$dest/bin/sh") ]"; then
        c_red "No /bin/sh found in '$name'."
        return 1
    fi

    bash_bin="${BASH:-$(command -v bash)}"
    ns=
    if rsh "unshare -m true >/dev/null 2>&1"; then
        ns="unshare -m"
    else
        c_yellow "Mount namespaces are unavailable; this shell will share the mount table."
    fi

    if [ -n "$command" ]; then
        c_blue "Running command in '$name'..."
    else
        c_blue "Entering '$name' (type 'exit' to return)..."
    fi

    local runner="CHROOT_BASE=$(shq "$BASE_DIR") $ns $(shq "$bash_bin") $(shq "$CHROOT_LIB_DIR/enter.sh") $(shq "$name") $(shq "$shell_bin") $(shq "$login") $(shq "${TERM:-xterm}") $(shq "$command")"

    # Magisk/KernelSU su gives the child a tty on stdin but no controlling
    # terminal, so /dev/tty cannot be opened. sudo (and anything else that
    # prompts via /dev/tty) then fails with "a terminal is required".
    # Run interactive shells under script(1) to give them a real controlling
    # pty. Commands stay non-interactive and are run directly.
    if [ -z "$command" ]; then
        local script_bin
        script_bin=$(command -v script 2>/dev/null || true)
        if [ -n "$script_bin" ]; then
            su -c "$(shq "$script_bin") -q -e -c $(shq "$runner") /dev/null"
            return
        fi
        c_yellow "Install util-linux (pkg install util-linux) to enable sudo password prompts."
    fi

    su -c "$runner"
}
