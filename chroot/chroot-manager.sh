#!/data/data/com.termux/files/usr/bin/bash
# chroot-manager.sh - Interactive chroot instance manager for Termux (rooted, KernelSU/Magisk)
# Requires: root via su, curl
# Default base dir: /data/local/chroots (internal storage, not /sdcard)

set -u

BASE_DIR="${CHROOT_BASE:-/data/local/chroots}"
BASE_DIR="${BASE_DIR%/}"

# Rootfs URLs are resolved from the release indexes, so they don't go stale.
UBUNTU_INDEX="https://cdimage.ubuntu.com/ubuntu-base/releases/24.04/release/"
ALPINE_INDEX="https://dl-cdn.alpinelinux.org/alpine/latest-stable/releases/aarch64/"
LXC_INDEX="https://images.linuxcontainers.org/meta/1.0/index-system"

ROOTFS_CACHE="$BASE_DIR/.rootfs-cache"
ROOTFS_KIND=""
ROOTFS_URL=""
NAME=""

# ---------- helpers ----------
# Messages go to stderr so they never get captured by $(...) command substitution.

c_red()    { printf '\033[31m%s\033[0m\n' "$*" >&2; }
c_green()  { printf '\033[32m%s\033[0m\n' "$*" >&2; }
c_yellow() { printf '\033[33m%s\033[0m\n' "$*" >&2; }
c_blue()   { printf '\033[34m%s\033[0m\n' "$*" >&2; }

# Quote a value for the /system/bin/sh command line used by su -c.
shq() { printf "'%s'" "${1//\'/\'\\\'\'}"; }

pause() { read -rp "Press Enter to continue..." _ || true; }

confirm() {
    local ans
    read -rp "$1 [y/N]: " ans || return 1
    [[ "$ans" =~ ^[Yy]$ ]]
}

require_su() {
    if ! su -c "id -u" 2>/dev/null | grep -q '^0$'; then
        c_red "Root access not granted. Enable Termux in your KernelSU/Magisk manager and retry."
        exit 1
    fi
}

# Run a command as root
rsh() { su -c "$1"; }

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
    for m in usr/bin/sudo sdcard sys proc dev/pts dev; do
        is_mountpoint "$dest/$m" && return 0
    done
    return 1
}

list_instances() {
    local found=0 d status size
    rsh "mkdir -p $(shq "$BASE_DIR")"
    while IFS= read -r d; do
        [[ -z "$d" || "$d" == .* ]] && continue
        rsh "[ -d $(shq "$BASE_DIR/$d") ]" || continue
        found=1
        status="unmounted"
        if is_mounted "$d"; then status="mounted"; fi
        size=$(rsh "du -shx $(shq "$BASE_DIR/$d") 2>/dev/null | cut -f1")
        printf '  %-20s %-10s %s\n' "$d" "$size" "$status"
    done < <(rsh "ls -1 $(shq "$BASE_DIR") 2>/dev/null")
    [ "$found" -eq 0 ] && c_yellow "  (no instances yet)"
    return 0
}

pick_instance() {
    list_instances
    echo
    read -rp "Instance name: " NAME || return 1
    if ! valid_name "$NAME"; then
        c_red "Invalid name. Use letters, numbers, - and _ only."
        return 1
    fi
    if ! instance_exists "$NAME"; then
        c_red "Instance '$NAME' not found."
        return 1
    fi
    return 0
}

# ---------- rootfs ----------

# Find the newest matching file in an Apache-style directory index.
latest_file_url() {
    local index="$1" pattern="$2" file
    file=$(curl -fsSL --max-time 30 "$index" 2>/dev/null | grep -oE "$pattern" | sort -V | tail -n 1)
    [ -n "$file" ] || return 1
    printf '%s%s\n' "$index" "$file"
}

# Resolve the newest Debian arm64 rootfs published by the LXC image server.
debian_rootfs_url() {
    local line path
    line=$(curl -fsSL --max-time 30 "$LXC_INDEX" 2>/dev/null \
        | awk -F';' '$1=="debian" && $2=="bookworm" && $3=="arm64" && $4=="default"' \
        | sort -t';' -k5,5 | tail -n 1)
    [ -n "$line" ] || return 1
    path=$(printf '%s\n' "$line" | cut -d';' -f6)
    [ -n "$path" ] || return 1
    printf 'https://images.linuxcontainers.org%srootfs.tar.xz\n' "$path"
}

choose_rootfs() {
    local c
    echo "Select a rootfs source:"
    echo "  1) Ubuntu base (arm64)"
    echo "  2) Debian bookworm (arm64, LXC rootfs)"
    echo "  3) Alpine minirootfs (arm64)"
    echo "  4) Custom tarball path or URL"
    read -rp "Choice [1-4]: " c || return 1
    case "$c" in
        1) ROOTFS_KIND=ubuntu ;;
        2) ROOTFS_KIND=debian ;;
        3) ROOTFS_KIND=alpine ;;
        4) ROOTFS_KIND=custom
           read -rp "Path to tarball: " ROOTFS_URL || return 1
           [ -n "$ROOTFS_URL" ] || { c_red "No path given."; return 1; } ;;
        *) c_red "Invalid choice"; return 1 ;;
    esac
    return 0
}

# Prints the path of the local archive to stdout; everything else goes to stderr.
fetch_rootfs() {
    local kind="$1" src="${2:-}" fname="" url="" dir cached tmp
    case "$kind" in
        ubuntu) fname="ubuntu-base-arm64.tar.gz" ;;
        debian) fname="debian-bookworm-arm64-rootfs.tar.xz" ;;
        alpine) fname="alpine-minirootfs-arm64.tar.gz" ;;
        custom)
            if [[ "$src" == http://* || "$src" == https://* ]]; then
                url="$src"
                fname="${src##*/}"
                fname="${fname%%\?*}"
            else
                [ -f "$src" ] || { c_red "No such file: $src"; return 1; }
                dir=$(cd "$(dirname "$src")" && pwd) || return 1
                printf '%s/%s\n' "$dir" "$(basename "$src")"
                return 0
            fi
            ;;
        *) c_red "Unknown rootfs source."; return 1 ;;
    esac
    [ -n "$fname" ] || { c_red "Could not derive a cache name from: $src"; return 1; }
    cached="$ROOTFS_CACHE/$fname"
    rsh "mkdir -p $(shq "$ROOTFS_CACHE")" || return 1
    if rsh "[ -f $(shq "$cached") ] && [ -s $(shq "$cached") ]"; then
        c_green "Using cached $fname"
        printf '%s\n' "$cached"
        return 0
    fi
    # Only resolve the URL on a cache miss, so cached rootfs works offline.
    case "$kind" in
        ubuntu) url=$(latest_file_url "$UBUNTU_INDEX" 'ubuntu-base-[0-9.]+-base-arm64\.tar\.gz') \
                    || { c_red "Could not resolve the Ubuntu rootfs URL."; return 1; } ;;
        debian) url=$(debian_rootfs_url) \
                    || { c_red "Could not resolve the Debian rootfs URL."; return 1; } ;;
        alpine) url=$(latest_file_url "$ALPINE_INDEX" 'alpine-minirootfs-[0-9.]+-aarch64\.tar\.gz') \
                    || { c_red "Could not resolve the Alpine rootfs URL."; return 1; } ;;
    esac
    tmp=$(mktemp "${TMPDIR:-${HOME:-/tmp}}/chroot-rootfs.XXXXXX") || {
        c_red "Could not create a temporary file."
        return 1
    }
    c_blue "Downloading $fname ..."
    if ! curl -fL --retry 3 --connect-timeout 15 -o "$tmp" "$url" || [ ! -s "$tmp" ]; then
        c_red "Download failed."
        rm -f "$tmp"
        return 1
    fi
    # Feed the file to root on stdin, so root never has to read Termux's private tmp.
    if ! rsh "cat > $(shq "$cached.part") && mv -f $(shq "$cached.part") $(shq "$cached")" < "$tmp"; then
        c_red "Could not save the download into $ROOTFS_CACHE."
        rm -f "$tmp"
        rsh "rm -f $(shq "$cached.part")"
        return 1
    fi
    rm -f "$tmp"
    printf '%s\n' "$cached"
}

# ---------- mounts ----------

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
    rsh "mount --bind $(shq "$shim/$1-sudo") $(shq "$b")" 2>/dev/null || true
}

mount_instance() {
    local dest
    dest=$(instance_path "$1")
    if is_mounted "$1"; then
        shim_sudo "$1"
        return 0
    fi
    # Clear leftovers from a partially mounted instance.
    if ! unmount_instance "$1"; then
        c_red "Could not clear previous mounts."
        return 1
    fi
    rsh "mkdir -p $(shq "$dest/dev/pts") $(shq "$dest/proc") $(shq "$dest/sys") $(shq "$dest/sdcard")" || return 1
    rsh "mount -o bind /dev $(shq "$dest/dev")" || { c_red "bind /dev failed"; return 1; }
    rsh "mount -t devpts devpts $(shq "$dest/dev/pts")" 2>/dev/null \
        || c_yellow "devpts not mounted (terminal may be limited)"
    rsh "mount -t proc proc $(shq "$dest/proc")" || {
        c_red "proc mount failed"
        unmount_instance "$1"
        return 1
    }
    rsh "mount -t sysfs sys $(shq "$dest/sys")" || {
        c_red "sysfs mount failed"
        unmount_instance "$1"
        return 1
    }
    rsh "mount -o bind /sdcard $(shq "$dest/sdcard")" 2>/dev/null || true
    shim_sudo "$1"
    return 0
}

# Android's toybox umount has no -l; try plain first, then lazy as a fallback.
unmount_instance() {
    local dest m
    dest=$(instance_path "$1")
    for m in usr/bin/sudo sdcard sys proc dev/pts dev; do
        rsh "umount $(shq "$dest/$m") 2>/dev/null || umount -l $(shq "$dest/$m") 2>/dev/null || true"
    done
    ! mounts_left "$1"
}

# ---------- actions ----------

action_create() {
    local name archive dest xflag
    read -rp "New instance name: " name || return
    if ! valid_name "$name"; then
        c_red "Invalid name."
        return
    fi
    if path_exists "$name"; then
        c_red "Instance '$name' already exists."
        return
    fi
    choose_rootfs || return
    archive=$(fetch_rootfs "$ROOTFS_KIND" "$ROOTFS_URL") || return

    dest=$(instance_path "$name")
    c_blue "Extracting into $dest ..."
    case "$archive" in
        *.tar.gz|*.tgz)   xflag=z ;;
        *.tar.xz|*.txz)   xflag=J ;;
        *.tar.bz2|*.tbz2) xflag=j ;;
        *)                xflag= ;;
    esac
    if ! rsh "mkdir -p $(shq "$dest") && tar -x${xflag}f $(shq "$archive") -C $(shq "$dest") --numeric-owner"; then
        c_red "Extraction failed."
        rsh "rm -rf $(shq "$dest")"
        return
    fi
    if ! rsh "[ -d $(shq "$dest/etc") ]"; then
        c_red "Archive did not contain a usable rootfs (missing /etc)."
        rsh "rm -rf $(shq "$dest")"
        return
    fi

    # Remove first: resolv.conf can be a symlink into the host.
    rsh "rm -f $(shq "$dest/etc/resolv.conf") $(shq "$dest/etc/hosts")"
    rsh "printf 'nameserver 8.8.8.8\nnameserver 1.1.1.1\n' > $(shq "$dest/etc/resolv.conf")"
    rsh "printf '127.0.0.1 localhost\n::1 localhost\n' > $(shq "$dest/etc/hosts")"
    rsh "mkdir -p $(shq "$dest/proc") $(shq "$dest/sys") $(shq "$dest/dev/pts") $(shq "$dest/sdcard") $(shq "$dest/tmp") $(shq "$dest/run")"
    rsh "chmod 1777 $(shq "$dest/tmp")"

    c_green "Instance '$name' created."
}

action_mount() {
    pick_instance || return
    if is_mounted "$NAME"; then
        c_yellow "Already mounted."
        return
    fi
    if mount_instance "$NAME"; then
        c_green "Mounted '$NAME'."
    else
        c_red "Mount failed."
    fi
}

action_unmount() {
    pick_instance || return
    if unmount_instance "$NAME"; then
        c_green "Unmounted '$NAME'."
    else
        c_red "Unmount failed; something may still be using '$NAME'."
    fi
}

action_enter() {
    pick_instance || return
    local dest shell login envcmd
    dest=$(instance_path "$NAME")
    mount_instance "$NAME" || { c_red "Could not mount '$NAME'."; return; }
    if rsh "[ -x $(shq "$dest/bin/bash") ]"; then
        shell=/bin/bash
        login=--login
    elif rsh "[ -x $(shq "$dest/bin/sh") ]"; then
        shell=/bin/sh
        login=
    else
        c_red "No /bin/bash or /bin/sh found in '$NAME'."
        return
    fi
    c_blue "Entering '$NAME' (type 'exit' to return)..."
    if rsh "[ -x $(shq "$dest/usr/bin/env") ]"; then
        envcmd="/usr/bin/env -i HOME=/root TERM=$(shq "${TERM:-xterm}") PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
        su -c "chroot $(shq "$dest") $envcmd $(shq "$shell") $login"
    else
        su -c "chroot $(shq "$dest") $(shq "$shell") $login"
    fi
}

action_run() {
    pick_instance || return
    local dest cmd
    read -rp "Command to run: " cmd || return
    [ -n "$cmd" ] || return
    dest=$(instance_path "$NAME")
    mount_instance "$NAME" || { c_red "Could not mount '$NAME'."; return; }
    su -c "chroot $(shq "$dest") /bin/sh -c $(shq "$cmd")"
    echo
    pause
}

action_info() {
    pick_instance || return
    local dest os
    dest=$(instance_path "$NAME")
    os=$(rsh "grep -m1 '^PRETTY_NAME=' $(shq "$dest/etc/os-release") 2>/dev/null | cut -d= -f2- | tr -d '\"'")
    printf 'Path:    %s\n' "$dest"
    printf 'Size:    %s\n' "$(rsh "du -shx $(shq "$dest") 2>/dev/null | cut -f1")"
    printf 'OS:      %s\n' "${os:-unknown}"
    if is_mounted "$NAME"; then echo "Mounted: yes"; else echo "Mounted: no"; fi
}

action_delete() {
    pick_instance || return
    local dest
    dest=$(instance_path "$NAME")
    if mounts_left "$NAME"; then
        c_yellow "Instance has mounted filesystems. Unmounting first..."
        if ! unmount_instance "$NAME"; then
            c_red "Could not unmount '$NAME'; refusing to delete."
            return
        fi
    fi
    if mounts_left "$NAME"; then
        c_red "Still mounted; refusing to delete."
        return
    fi
    if confirm "Permanently delete '$NAME' at $dest?"; then
        if rsh "rm -rf $(shq "$dest")"; then
            c_green "Deleted '$NAME'."
        else
            c_red "Delete failed."
        fi
    else
        echo "Cancelled."
    fi
}

action_clean_cache() {
    if confirm "Clear rootfs download cache at $ROOTFS_CACHE?"; then
        if rsh "rm -rf $(shq "$ROOTFS_CACHE")"; then
            c_green "Cache cleared."
        else
            c_red "Could not clear the cache."
        fi
    fi
}

# ---------- menu ----------

main_menu() {
    while true; do
        clear 2>/dev/null || true
        c_blue "=== Chroot Manager ==="
        echo "Base: $BASE_DIR"
        echo
        list_instances
        echo
        echo "  1) Create instance"
        echo "  2) Enter instance (shell)"
        echo "  3) Run a command in instance"
        echo "  4) Mount instance filesystems"
        echo "  5) Unmount instance filesystems"
        echo "  6) Show instance info"
        echo "  7) Delete instance"
        echo "  8) Clear rootfs cache"
        echo "  0) Exit"
        echo
        read -rp "Select: " opt || { echo; exit 0; }
        echo
        case "$opt" in
            1) action_create; pause ;;
            2) action_enter ;;
            3) action_run ;;
            4) action_mount; pause ;;
            5) action_unmount; pause ;;
            6) action_info; pause ;;
            7) action_delete; pause ;;
            8) action_clean_cache; pause ;;
            0) c_green "Bye."; exit 0 ;;
            *) c_red "Invalid option"; sleep 1 ;;
        esac
    done
}

# ---------- entry ----------

if [[ "$BASE_DIR" != /* || "$BASE_DIR" == "/" || "$BASE_DIR" == *$'\n'* ]]; then
    c_red "CHROOT_BASE must be an absolute path other than /."
    exit 1
fi

command -v curl >/dev/null 2>&1 || {
    c_red "curl is required. Install it with: pkg install curl"
    exit 1
}
command -v su >/dev/null 2>&1 || {
    c_red "su is required (rooted device with KernelSU/Magisk)."
    exit 1
}

require_su
rsh "mkdir -p $(shq "$BASE_DIR")"
main_menu
