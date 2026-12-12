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

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=lib.sh
. "$SCRIPT_DIR/lib.sh"

# ---------- helpers ----------

pause() { read -rp "Press Enter to continue..." _ || true; }

confirm() {
    local ans
    read -rp "$1 [y/N]: " ans || return 1
    [[ "$ans" =~ ^[Yy]$ ]]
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
    # Seed with the device's current resolvers; configure_dns refreshes and
    # verifies them every time the instance is mounted.
    write_resolv "$dest" 0 $(dns_candidates)
    rsh "printf '127.0.0.1 localhost\n::1 localhost\n' > $(shq "$dest/etc/hosts")"
    rsh "mkdir -p $(shq "$dest/proc") $(shq "$dest/sys") $(shq "$dest/dev/pts") $(shq "$dest/sdcard") $(shq "$dest/tmp") $(shq "$dest/run")"
    rsh "chmod 1777 $(shq "$dest/tmp")"

    c_green "Instance '$name' created."
}

action_mount() {
    pick_instance || return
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
    enter_instance "$NAME"
}

action_run() {
    pick_instance || return
    local cmd
    read -rp "Command to run: " cmd || return
    [ -n "$cmd" ] || return
    enter_instance "$NAME" "$cmd"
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
