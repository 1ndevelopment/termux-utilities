#!/data/data/com.termux/files/usr/bin/bash
#
# alpine-chroot-setup.sh
# Sets up a real chroot Alpine Linux environment on a ROOTED Termux device.
#
# Alpine is used here instead of Debian because:
#   - The rootfs tarball is tiny (~3 MB vs. Debian's few-hundred-MB bootstrap)
#   - No debootstrap dependency — just download + extract a tarball
#   - musl + busybox based, so it's much lighter weight on constrained
#     storage (like a slow SD card)
#
# Supports two install locations:
#   1. Internal storage (default)   - chroot lives directly at CHROOT_DIR
#   2. External SD card (exFAT/FAT) - exFAT/FAT can't hold Linux permissions,
#      symlinks, or device nodes, so a raw disk image file is created on the
#      SD card instead, formatted ext4, and loop-mounted at CHROOT_DIR. The
#      image file itself is just an opaque blob as far as exFAT is concerned,
#      so this works fine even though the card can't natively host a rootfs.
#
# Requirements:
#   - Termux, with the device rooted (su binary available)
#   - Internet connection
#   - For --sdcard mode: a kernel with loop device support (most rooted
#     devices have this, but some stock kernels strip it out). Note: sparse
#     files (truncate) can hang indefinitely on some SD cards' FUSE layer —
#     this script uses a real zero-filled dd instead for reliability.
#
# Usage:
#   bash alpine-chroot-setup.sh                     Install to internal storage
#   bash alpine-chroot-setup.sh --sdcard PATH        Install to SD card at PATH
#   bash alpine-chroot-setup.sh --sdcard PATH --size 8192   ...with an 8GB image
#   bash alpine-chroot-setup.sh --uninstall          Remove the installed chroot
#
# After install, launch the chroot with:
#   bash /data/data/com.termux/files/usr/bin/enter-alpine.sh
#   (or just: alpine   -- if you add the alias printed at the end)

set -euo pipefail

### ---- Configuration -------------------------------------------------------

ALPINE_BRANCH="latest-stable"             # Alpine's rolling "always current stable" alias
ALPINE_MIRROR="https://dl-cdn.alpinelinux.org/alpine"
CHROOT_DIR="/data/local/alpine"           # mount point / rootfs location
ENTER_SCRIPT="$PREFIX/bin/enter-alpine.sh"
CONFIG_FILE="$PREFIX/etc/alpine-chroot.conf"

# env -i wipes the environment before exec'ing into the chroot (needed so
# the chroot doesn't inherit Termux-specific vars), which also silently
# drops any proxy config the host shell has set. Capture it here so it can
# be re-injected explicitly wherever env -i is used.
PROXY_ENV=""
for v in http_proxy https_proxy no_proxy HTTP_PROXY HTTPS_PROXY NO_PROXY; do
    val="${!v:-}"
    [ -n "$val" ] && PROXY_ENV="$PROXY_ENV $v='$val'"
done

STORAGE_MODE="internal"                   # internal | sdcard
SD_PATH=""                                # e.g. /storage/EAE3-364C
IMG_NAME="alpine-rootfs.img"
IMG_SIZE_MB=4096                          # default 4GB image for sdcard mode
IMG_PATH=""                               # set once SD_PATH is known

### ---- Helpers --------------------------------------------------------------

log()  { echo -e "\e[1;32m[+]\e[0m $*"; }
warn() { echo -e "\e[1;33m[!]\e[0m $*"; }
die()  { echo -e "\e[1;31m[x]\e[0m $*" >&2; exit 1; }

# su -c drops into a root shell. Its PATH usually already has the system
# dirs (/system/bin etc.) needed for tools like `mount`, but Termux's own
# bin dir must come FIRST, not last: several tool names exist in both
# trees (dd, tar, ...) and Android's toybox/busybox builds accept a
# different, smaller flag set than Termux's coreutils builds (e.g. toybox
# dd rejects status=progress with "unknown status"). Prepending ensures
# Termux's versions win on name collisions, while system-only tools
# (mount, losetup, mkfs.ext4 if absent from Termux) are still found via
# the appended original PATH.
run_root() {
    su -c "export PATH=\"$PREFIX/bin:\$PATH\"; $*"
}

require_root() {
    if ! command -v su >/dev/null 2>&1; then
        die "No 'su' binary found. This script requires a rooted device."
    fi
    if ! su -c "id -u" 2>/dev/null | grep -q '^0$'; then
        die "Could not get root via 'su'. Grant Termux root access and try again."
    fi
}

# Alpine's arch naming differs from Debian's (aarch64/armv7/x86_64/x86)
detect_arch() {
    case "$(uname -m)" in
        aarch64) echo "aarch64" ;;
        armv7l|armv8l) echo "armv7" ;;
        x86_64) echo "x86_64" ;;
        i686|i386) echo "x86" ;;
        *) die "Unsupported architecture: $(uname -m)" ;;
    esac
}

save_config() {
    mkdir -p "$(dirname "$CONFIG_FILE")"
    cat > "$CONFIG_FILE" <<EOF
STORAGE_MODE="$STORAGE_MODE"
CHROOT_DIR="$CHROOT_DIR"
IMG_PATH="$IMG_PATH"
EOF
}

load_config() {
    if [ -f "$CONFIG_FILE" ]; then
        # shellcheck disable=SC1090
        source "$CONFIG_FILE"
    fi
}

find_loopdev_for_image() {
    # First match only. There should only ever be one, but see
    # detach_all_loopdevs_for_image for why that isn't guaranteed and why
    # nothing here should ever act on more than one line at a time.
    run_root "losetup -j '$IMG_PATH'" 2>/dev/null | cut -d: -f1 | head -n1
}

detach_all_loopdevs_for_image() {
    # A backing file can end up attached to more than one loop device if
    # a prior run crashed or failed mid-detach (losetup -f always grabs
    # the next free node rather than reusing an existing attachment, so
    # orphans accumulate silently instead of erroring). Detach every
    # match, not just the first. This runs as a single su -c script so
    # the multi-line 'losetup -j' output never has to survive a round
    # trip through the caller's own unquoted string interpolation ---
    # embedding a raw newline into a su -c argument silently splits it
    # into two shell statements, which previously caused the second loop
    # device path to be executed as a command instead of passed as an
    # argument to losetup -d.
    su -c "
        export PATH=\"$PREFIX/bin:\$PATH\"
        losetup -j '$IMG_PATH' 2>/dev/null | cut -d: -f1 | while IFS= read -r ld; do
            [ -n \"\$ld\" ] && losetup -d \"\$ld\"
        done
    "
}

### ---- Uninstall ------------------------------------------------------------

uninstall_chroot() {
    require_root
    load_config

    if [ ! -d "$CHROOT_DIR" ] && [ ! -f "$ENTER_SCRIPT" ] && [ ! -f "$CONFIG_FILE" ]; then
        log "Nothing installed — no chroot, launcher, or config found."
        exit 0
    fi

    warn "This will permanently remove:"
    echo "    - $CHROOT_DIR (chroot mount point / contents)"
    if [ "$STORAGE_MODE" = "sdcard" ] && [ -n "${IMG_PATH:-}" ]; then
        echo "    - $IMG_PATH (the disk image on the SD card — this IS your Alpine install)"
    fi
    echo "    - $ENTER_SCRIPT (launcher script)"
    echo "    - $CONFIG_FILE (saved config)"
    read -rp "Continue? [y/N] " ans
    if [[ ! "$ans" =~ ^[Yy]$ ]]; then
        log "Uninstall cancelled."
        exit 0
    fi

    log "Unmounting any active chroot mounts (safe to ignore 'not mounted' errors)..."
    su -c "
        umount '$CHROOT_DIR/dev/pts' 2>/dev/null
        umount '$CHROOT_DIR/dev' 2>/dev/null
        umount '$CHROOT_DIR/proc' 2>/dev/null
        umount '$CHROOT_DIR/sys' 2>/dev/null
    " || true

    if [ "$STORAGE_MODE" = "sdcard" ] && [ -n "${IMG_PATH:-}" ]; then
        log "Unmounting SD card image..."
        run_root "umount '$CHROOT_DIR'" 2>/dev/null || true
        detach_all_loopdevs_for_image

        read -rp "Also delete the image file at $IMG_PATH? [y/N] " ans2
        if [[ "$ans2" =~ ^[Yy]$ ]]; then
            log "Deleting $IMG_PATH..."
            run_root "rm -f '$IMG_PATH'"
        else
            log "Keeping $IMG_PATH on the SD card (not deleted)."
        fi

        if [ -d "$CHROOT_DIR" ]; then
            log "Removing mount point directory $CHROOT_DIR..."
            su -c "rmdir '$CHROOT_DIR'" 2>/dev/null || su -c "rm -rf '$CHROOT_DIR'"
        fi
    else
        if [ -d "$CHROOT_DIR" ]; then
            log "Removing $CHROOT_DIR..."
            su -c "rm -rf '$CHROOT_DIR'"
        fi
    fi

    [ -f "$ENTER_SCRIPT" ] && { log "Removing $ENTER_SCRIPT..."; rm -f "$ENTER_SCRIPT"; }
    [ -f "$CONFIG_FILE" ] && { log "Removing $CONFIG_FILE..."; rm -f "$CONFIG_FILE"; }

    log "Alpine chroot uninstalled."
    warn "If you added an alias (e.g. 'alias alpine=...') to your ~/.bashrc, remove that line manually."
    exit 0
}

### ---- Argument parsing ------------------------------------------------------

while [ $# -gt 0 ]; do
    case "$1" in
        --uninstall|-u|uninstall)
            uninstall_chroot
            ;;
        --sdcard)
            STORAGE_MODE="sdcard"
            SD_PATH="${2:-}"
            [ -n "$SD_PATH" ] || die "--sdcard requires a path, e.g. --sdcard /storage/EAE3-364C"
            shift
            ;;
        --size)
            IMG_SIZE_MB="${2:-}"
            [ -n "$IMG_SIZE_MB" ] || die "--size requires a value in MB, e.g. --size 8192"
            shift
            ;;
        --help|-h)
            echo "Usage: bash $(basename "$0") [--sdcard PATH [--size MB]] [--uninstall]"
            echo "  (no args)              Install to internal storage ($CHROOT_DIR)"
            echo "  --sdcard PATH          Install to SD card at PATH (e.g. /storage/EAE3-364C)"
            echo "                         via a loop-mounted ext4 image (exFAT-safe)"
            echo "  --size MB              Image size in MB for --sdcard mode (default: $IMG_SIZE_MB)"
            echo "  --uninstall            Remove the installed chroot"
            exit 0
            ;;
        *)
            die "Unknown argument: $1 (use --help for usage)"
            ;;
    esac
    shift
done

if [ "$STORAGE_MODE" = "sdcard" ]; then
    [ -d "$SD_PATH" ] || die "SD card path '$SD_PATH' doesn't exist or isn't mounted. Check with: ls /storage/"
    IMG_PATH="$SD_PATH/$IMG_NAME"
fi

### ---- Step 1: prerequisites -------------------------------------------------

log "Updating Termux packages..."
pkg update -y

PKGS="wget tar coreutils"
if [ "$STORAGE_MODE" = "sdcard" ]; then
    PKGS="$PKGS e2fsprogs util-linux"
fi

log "Installing prerequisites ($PKGS)..."
pkg install -y $PKGS

require_root
ARCH="$(detect_arch)"
log "Detected architecture: $ARCH"

### ---- Step 2: prepare the target (SD card image, or plain directory) -------

if [ "$STORAGE_MODE" = "sdcard" ]; then
    log "SD card mode: target image is $IMG_PATH ($IMG_SIZE_MB MB)"

    if [ -f "$IMG_PATH" ]; then
        warn "$IMG_PATH already exists."
        read -rp "Wipe and recreate it, or keep and continue with it as-is? [w]ipe / [k]eep / [a]bort: " ans
        case "$ans" in
            [Ww]*)
                run_root "umount '$CHROOT_DIR'" 2>/dev/null || true
                detach_all_loopdevs_for_image
                run_root "rm -f '$IMG_PATH'"
                CREATE_IMAGE=1
                ;;
            [Kk]*)
                log "Keeping existing image, skipping dd/mkfs..."
                CREATE_IMAGE=0
                ;;
            *)
                die "Aborting."
                ;;
        esac
    else
        CREATE_IMAGE=1
    fi

    if [ "$CREATE_IMAGE" = "1" ]; then
        # NOTE: sparse files (truncate) can hang indefinitely on some SD cards'
        # FUSE layer (ftruncate not implemented properly), so we use a real
        # zero-filled dd here instead. Slower, but reliable.
        #
        # status=progress is only supported by GNU coreutils dd, not by
        # toybox/busybox builds. run_root's PATH now prefers Termux's
        # coreutils dd (installed above), but probe for the flag rather
        # than assume it, so this still works if coreutils is ever missing
        # or replaced.
        DD_STATUS_FLAG=""
        if run_root "dd --help" 2>/dev/null | grep -q 'status='; then
            DD_STATUS_FLAG="status=progress"
        else
            warn "dd doesn't support status=progress on this system — zero-fill will run silently."
        fi

        log "Zero-filling $IMG_SIZE_MB MB image on the SD card (this can take a while)..."
        run_root "dd if=/dev/zero of='$IMG_PATH' bs=4M count=\$(( $IMG_SIZE_MB / 4 )) conv=fsync $DD_STATUS_FLAG"

        log "Formatting image as ext4..."
        run_root "mkfs.ext4 -F '$IMG_PATH'"
    fi

    log "Setting up loop device and mounting..."
    su -c "mkdir -p '$CHROOT_DIR'"
    LOOPDEV="$(find_loopdev_for_image || true)"
    if [ -n "$LOOPDEV" ]; then
        warn "Image is already attached to $LOOPDEV (from a prior run) — reusing it instead of attaching a duplicate."
    else
        LOOPDEV="$(run_root "losetup -f")"
        run_root "losetup '$LOOPDEV' '$IMG_PATH'"
    fi
    if ! run_root "mountpoint -q '$CHROOT_DIR'" 2>/dev/null; then
        run_root "mount -t ext4 '$LOOPDEV' '$CHROOT_DIR'" \
            || die "Failed to mount $LOOPDEV at $CHROOT_DIR. Check 'su -c dmesg | tail' for the kernel-side reason."
    fi

    log "Image mounted at $CHROOT_DIR via $LOOPDEV"
else
    if [ -d "$CHROOT_DIR" ] && [ "$(ls -A "$CHROOT_DIR" 2>/dev/null)" ]; then
        warn "$CHROOT_DIR already exists and is non-empty."
        read -rp "Wipe it and reinstall? [y/N] " ans
        if [[ "$ans" =~ ^[Yy]$ ]]; then
            su -c "rm -rf '$CHROOT_DIR'"
        else
            die "Aborting to avoid overwriting existing chroot."
        fi
    fi
    log "Creating chroot directory at $CHROOT_DIR..."
    su -c "mkdir -p '$CHROOT_DIR'"
fi

### ---- Step 3: download + extract the Alpine minirootfs ---------------------

log "Looking up latest Alpine minirootfs for $ARCH..."
LISTING_URL="$ALPINE_MIRROR/$ALPINE_BRANCH/releases/$ARCH/"
TARBALL_NAME="$(wget -qO- "$LISTING_URL" | grep -oE "alpine-minirootfs-[0-9.]+-$ARCH\.tar\.gz" | head -n1)"
[ -n "$TARBALL_NAME" ] || die "Could not find an Alpine minirootfs tarball at $LISTING_URL"
TARBALL_URL="$LISTING_URL$TARBALL_NAME"
log "Found: $TARBALL_NAME"

TMP_TARBALL="$PREFIX/tmp/$TARBALL_NAME"
mkdir -p "$PREFIX/tmp"
log "Downloading $TARBALL_URL..."
wget -O "$TMP_TARBALL" "$TARBALL_URL"

log "Extracting into $CHROOT_DIR..."
run_root "tar -xzf '$TMP_TARBALL' -C '$CHROOT_DIR' --numeric-owner"
rm -f "$TMP_TARBALL"

### ---- Step 4: basic in-chroot config -----------------------------------------

log "Writing resolv.conf and apk repositories into chroot..."
# Prefer the device's own configured DNS servers over hardcoded public
# ones: many networks (carrier, hotel/campus Wi-Fi, corporate) intercept
# or drop raw UDP:53 to 1.1.1.1/8.8.8.8 while still letting the device's
# own resolver work, since Android's normal DNS path goes through a
# stub/proxy rather than querying those IPs directly. If getprop yields
# nothing usable, fall back to public resolvers.
HOST_DNS="$(getprop net.dns1 2>/dev/null; getprop net.dns2 2>/dev/null)"
HOST_DNS="$(echo "$HOST_DNS" | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' || true)"

{
    if [ -n "$HOST_DNS" ]; then
        echo "$HOST_DNS" | while read -r ns; do echo "nameserver $ns"; done
    fi
    echo "nameserver 1.1.1.1"
    echo "nameserver 8.8.8.8"
} | su -c "cat > '$CHROOT_DIR/etc/resolv.conf'"

su -c "cat > '$CHROOT_DIR/etc/apk/repositories' <<EOF
$ALPINE_MIRROR/$ALPINE_BRANCH/main
$ALPINE_MIRROR/$ALPINE_BRANCH/community
EOF"

if [ -n "$PROXY_ENV" ]; then
    log "Proxy detected in host environment — persisting it into the chroot..."
    su -c "mkdir -p '$CHROOT_DIR/etc/profile.d'"
    {
        for v in http_proxy https_proxy no_proxy HTTP_PROXY HTTPS_PROXY NO_PROXY; do
            val="${!v:-}"
            [ -n "$val" ] && echo "export $v='$val'"
        done
        true
    } | su -c "cat > '$CHROOT_DIR/etc/profile.d/proxy.sh'"
    su -c "chmod +x '$CHROOT_DIR/etc/profile.d/proxy.sh'"
    # apk itself doesn't source profile.d — feed it the vars directly at
    # call time too (done below via PROXY_ENV in the env -i invocations).
fi

### ---- Step 5: mount + enter helper script ------------------------------------

log "Writing launcher script to $ENTER_SCRIPT..."

cat > "$ENTER_SCRIPT" <<EOF
#!/data/data/com.termux/files/usr/bin/bash
# Mounts required filesystems and chroots into Alpine.
# Run with: bash $ENTER_SCRIPT

CHROOT_DIR="$CHROOT_DIR"
STORAGE_MODE="$STORAGE_MODE"
IMG_PATH="$IMG_PATH"

if [ "\$STORAGE_MODE" = "sdcard" ]; then
    if ! su -c "mountpoint -q '\$CHROOT_DIR'" 2>/dev/null; then
        echo "[+] Mounting SD card image..."
        su -c "
            export PATH=\"$PREFIX/bin:\\\$PATH\"
            LOOPDEV=\\\$(losetup -j '\$IMG_PATH' | cut -d: -f1 | head -n1)
            if [ -z \"\\\$LOOPDEV\" ]; then
                LOOPDEV=\\\$(losetup -f)
                losetup \"\\\$LOOPDEV\" '\$IMG_PATH'
            fi
            if ! mount -t ext4 \"\\\$LOOPDEV\" '\$CHROOT_DIR'; then
                echo \"[x] Failed to mount \\\$LOOPDEV at '\$CHROOT_DIR' — aborting instead of chrooting into an empty directory.\" >&2
                exit 1
            fi
        " || exit 1
    fi
fi

su -c "
    mount -o bind /dev '\$CHROOT_DIR/dev'
    mount -o bind /dev/pts '\$CHROOT_DIR/dev/pts'
    mount -t proc proc '\$CHROOT_DIR/proc'
    mount -t sysfs sys '\$CHROOT_DIR/sys'
    chroot '\$CHROOT_DIR' /usr/bin/env -i \\
        HOME=/root \\
        TERM=\"\$TERM\" \\
        PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \\
        /bin/sh -l
"

echo "Exited chroot. Unmounting..."
su -c "
    umount '\$CHROOT_DIR/dev/pts' 2>/dev/null
    umount '\$CHROOT_DIR/dev' 2>/dev/null
    umount '\$CHROOT_DIR/proc' 2>/dev/null
    umount '\$CHROOT_DIR/sys' 2>/dev/null
"

if [ "\$STORAGE_MODE" = "sdcard" ]; then
    su -c "
        export PATH=\"$PREFIX/bin:\\\$PATH\"
        umount '\$CHROOT_DIR' 2>/dev/null
        losetup -j '\$IMG_PATH' 2>/dev/null | cut -d: -f1 | while IFS= read -r ld; do
            [ -n \"\\\$ld\" ] && losetup -d \"\\\$ld\"
        done
    "
fi
EOF

chmod +x "$ENTER_SCRIPT"

### ---- Step 6: bootstrap apk, install bash/shadow, set root password ---------

log "Bringing up temporary mounts to configure the chroot..."
su -c "
    mount -o bind /dev '$CHROOT_DIR/dev'
    mount -o bind /dev/pts '$CHROOT_DIR/dev/pts'
    mount -t proc proc '$CHROOT_DIR/proc'
    mount -t sysfs sys '$CHROOT_DIR/sys'
"

log "Running apk update and installing bash + shadow (for a nicer shell and password tools)..."
APK_OK=0
for attempt in 1 2 3; do
    if su -c "chroot '$CHROOT_DIR' /usr/bin/env -i PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin$PROXY_ENV /bin/sh -c 'apk update && apk add bash shadow'"; then
        APK_OK=1
        break
    fi
    warn "apk update/add failed (attempt $attempt/3)"
    [ "$attempt" -lt 3 ] && sleep 3
done
if [ "$APK_OK" -ne 1 ]; then
    if [ -n "$PROXY_ENV" ]; then
        warn "apk setup failed after 3 attempts, even with proxy env vars ($PROXY_ENV ) passed through."
        warn "Check the proxy actually permits CONNECT to $ALPINE_MIRROR, and that no_proxy isn't excluding it."
    else
        warn "apk setup failed after 3 attempts — no proxy vars were detected in your shell."
        warn "If you're behind a proxy, export http_proxy/https_proxy before running this script."
    fi
    warn "Debug with: su -c \"chroot '$CHROOT_DIR' /usr/bin/env -i PATH=/usr/bin:/bin$PROXY_ENV wget -O- https://dl-cdn.alpinelinux.org\""
    warn "and: su -c \"cat '$CHROOT_DIR/etc/resolv.conf'\""
    warn "Then retry manually inside the chroot with: apk update && apk add bash shadow"
fi

log "Setting root password (default: root — change this immediately)..."
su -c "chroot '$CHROOT_DIR' /usr/bin/env -i PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin /bin/sh -c 'echo root:root | chpasswd'" || \
    warn "Could not set root password automatically — set one manually inside the chroot with 'passwd'."

log "Tearing down temporary mounts..."
su -c "
    umount '$CHROOT_DIR/dev/pts' 2>/dev/null
    umount '$CHROOT_DIR/dev' 2>/dev/null
    umount '$CHROOT_DIR/proc' 2>/dev/null
    umount '$CHROOT_DIR/sys' 2>/dev/null
"

# If bash installed successfully, use it as the login shell going forward
if su -c "test -x '$CHROOT_DIR/bin/bash'"; then
    sed -i 's#/bin/sh -l#/bin/bash -l#' "$ENTER_SCRIPT"
fi

if [ "$STORAGE_MODE" = "sdcard" ]; then
    log "Unmounting SD image after setup (enter-alpine.sh will remount it on demand)..."
    if ! run_root "umount '$CHROOT_DIR'"; then
        warn "umount of $CHROOT_DIR failed — leaving it mounted rather than detaching the loop device out from under it."
    else
        detach_all_loopdevs_for_image
    fi
fi

### ---- Step 7: persist config for enter/uninstall -----------------------------

save_config

### ---- Done --------------------------------------------------------------------

log "Alpine chroot installed at: $CHROOT_DIR"
if [ "$STORAGE_MODE" = "sdcard" ]; then
    log "Backing image: $IMG_PATH"
fi
log "Enter it any time with:"
echo "    bash $ENTER_SCRIPT"
echo
log "Tip: add this alias to your ~/.bashrc for convenience:"
echo "    echo 'alias alpine=\"bash $ENTER_SCRIPT\"' >> \$HOME/.bashrc"
echo
warn "Default root password was set to 'root' — change it immediately with 'passwd' inside the chroot."
#!/data/data/com.termux/files/usr/bin/bash
#
# alpine-chroot-setup.sh
# Sets up a real chroot Alpine Linux environment on a ROOTED Termux device.
#
# Alpine is used here instead of Debian because:
#   - The rootfs tarball is tiny (~3 MB vs. Debian's few-hundred-MB bootstrap)
#   - No debootstrap dependency — just download + extract a tarball
#   - musl + busybox based, so it's much lighter weight on constrained
#     storage (like a slow SD card)
#
# Supports two install locations:
#   1. Internal storage (default)   - chroot lives directly at CHROOT_DIR
#   2. External SD card (exFAT/FAT) - exFAT/FAT can't hold Linux permissions,
#      symlinks, or device nodes, so a raw disk image file is created on the
#      SD card instead, formatted ext4, and loop-mounted at CHROOT_DIR. The
#      image file itself is just an opaque blob as far as exFAT is concerned,
#      so this works fine even though the card can't natively host a rootfs.
#
# Requirements:
#   - Termux, with the device rooted (su binary available)
#   - Internet connection
#   - For --sdcard mode: a kernel with loop device support (most rooted
#     devices have this, but some stock kernels strip it out). Note: sparse
#     files (truncate) can hang indefinitely on some SD cards' FUSE layer —
#     this script uses a real zero-filled dd instead for reliability.
#
# Usage:
#   bash alpine-chroot-setup.sh                     Install to internal storage
#   bash alpine-chroot-setup.sh --sdcard PATH        Install to SD card at PATH
#   bash alpine-chroot-setup.sh --sdcard PATH --size 8192   ...with an 8GB image
#   bash alpine-chroot-setup.sh --uninstall          Remove the installed chroot
#
# After install, launch the chroot with:
#   bash /data/data/com.termux/files/usr/bin/enter-alpine.sh
#   (or just: alpine   -- if you add the alias printed at the end)

set -euo pipefail

### ---- Configuration -------------------------------------------------------

ALPINE_BRANCH="latest-stable"             # Alpine's rolling "always current stable" alias
ALPINE_MIRROR="https://dl-cdn.alpinelinux.org/alpine"
CHROOT_DIR="/data/local/alpine"           # mount point / rootfs location
ENTER_SCRIPT="$PREFIX/bin/enter-alpine.sh"
CONFIG_FILE="$PREFIX/etc/alpine-chroot.conf"

# env -i wipes the environment before exec'ing into the chroot (needed so
# the chroot doesn't inherit Termux-specific vars), which also silently
# drops any proxy config the host shell has set. Capture it here so it can
# be re-injected explicitly wherever env -i is used.
PROXY_ENV=""
for v in http_proxy https_proxy no_proxy HTTP_PROXY HTTPS_PROXY NO_PROXY; do
    val="${!v:-}"
    [ -n "$val" ] && PROXY_ENV="$PROXY_ENV $v='$val'"
done

STORAGE_MODE="internal"                   # internal | sdcard
SD_PATH=""                                # e.g. /storage/EAE3-364C
IMG_NAME="alpine-rootfs.img"
IMG_SIZE_MB=4096                          # default 4GB image for sdcard mode
IMG_PATH=""                               # set once SD_PATH is known

### ---- Helpers --------------------------------------------------------------

log()  { echo -e "\e[1;32m[+]\e[0m $*"; }
warn() { echo -e "\e[1;33m[!]\e[0m $*"; }
die()  { echo -e "\e[1;31m[x]\e[0m $*" >&2; exit 1; }

# su -c drops into a root shell. Its PATH usually already has the system
# dirs (/system/bin etc.) needed for tools like `mount`, but Termux's own
# bin dir must come FIRST, not last: several tool names exist in both
# trees (dd, tar, ...) and Android's toybox/busybox builds accept a
# different, smaller flag set than Termux's coreutils builds (e.g. toybox
# dd rejects status=progress with "unknown status"). Prepending ensures
# Termux's versions win on name collisions, while system-only tools
# (mount, losetup, mkfs.ext4 if absent from Termux) are still found via
# the appended original PATH.
run_root() {
    su -c "export PATH=\"$PREFIX/bin:\$PATH\"; $*"
}

require_root() {
    if ! command -v su >/dev/null 2>&1; then
        die "No 'su' binary found. This script requires a rooted device."
    fi
    if ! su -c "id -u" 2>/dev/null | grep -q '^0$'; then
        die "Could not get root via 'su'. Grant Termux root access and try again."
    fi
}

# Alpine's arch naming differs from Debian's (aarch64/armv7/x86_64/x86)
detect_arch() {
    case "$(uname -m)" in
        aarch64) echo "aarch64" ;;
        armv7l|armv8l) echo "armv7" ;;
        x86_64) echo "x86_64" ;;
        i686|i386) echo "x86" ;;
        *) die "Unsupported architecture: $(uname -m)" ;;
    esac
}

save_config() {
    mkdir -p "$(dirname "$CONFIG_FILE")"
    cat > "$CONFIG_FILE" <<EOF
STORAGE_MODE="$STORAGE_MODE"
CHROOT_DIR="$CHROOT_DIR"
IMG_PATH="$IMG_PATH"
EOF
}

load_config() {
    if [ -f "$CONFIG_FILE" ]; then
        # shellcheck disable=SC1090
        source "$CONFIG_FILE"
    fi
}

find_loopdev_for_image() {
    # First match only. There should only ever be one, but see
    # detach_all_loopdevs_for_image for why that isn't guaranteed and why
    # nothing here should ever act on more than one line at a time.
    run_root "losetup -j '$IMG_PATH'" 2>/dev/null | cut -d: -f1 | head -n1
}

detach_all_loopdevs_for_image() {
    # A backing file can end up attached to more than one loop device if
    # a prior run crashed or failed mid-detach (losetup -f always grabs
    # the next free node rather than reusing an existing attachment, so
    # orphans accumulate silently instead of erroring). Detach every
    # match, not just the first. This runs as a single su -c script so
    # the multi-line 'losetup -j' output never has to survive a round
    # trip through the caller's own unquoted string interpolation ---
    # embedding a raw newline into a su -c argument silently splits it
    # into two shell statements, which previously caused the second loop
    # device path to be executed as a command instead of passed as an
    # argument to losetup -d.
    su -c "
        export PATH=\"$PREFIX/bin:\$PATH\"
        losetup -j '$IMG_PATH' 2>/dev/null | cut -d: -f1 | while IFS= read -r ld; do
            [ -n \"\$ld\" ] && losetup -d \"\$ld\"
        done
    "
}

### ---- Uninstall ------------------------------------------------------------

uninstall_chroot() {
    require_root
    load_config

    if [ ! -d "$CHROOT_DIR" ] && [ ! -f "$ENTER_SCRIPT" ] && [ ! -f "$CONFIG_FILE" ]; then
        log "Nothing installed — no chroot, launcher, or config found."
        exit 0
    fi

    warn "This will permanently remove:"
    echo "    - $CHROOT_DIR (chroot mount point / contents)"
    if [ "$STORAGE_MODE" = "sdcard" ] && [ -n "${IMG_PATH:-}" ]; then
        echo "    - $IMG_PATH (the disk image on the SD card — this IS your Alpine install)"
    fi
    echo "    - $ENTER_SCRIPT (launcher script)"
    echo "    - $CONFIG_FILE (saved config)"
    read -rp "Continue? [y/N] " ans
    if [[ ! "$ans" =~ ^[Yy]$ ]]; then
        log "Uninstall cancelled."
        exit 0
    fi

    log "Unmounting any active chroot mounts (safe to ignore 'not mounted' errors)..."
    su -c "
        umount '$CHROOT_DIR/dev/shm' 2>/dev/null
        umount '$CHROOT_DIR/dev/pts' 2>/dev/null
        umount '$CHROOT_DIR/dev' 2>/dev/null
        umount '$CHROOT_DIR/proc' 2>/dev/null
        umount '$CHROOT_DIR/sys' 2>/dev/null
    " || true

    if [ "$STORAGE_MODE" = "sdcard" ] && [ -n "${IMG_PATH:-}" ]; then
        log "Unmounting SD card image..."
        run_root "umount '$CHROOT_DIR'" 2>/dev/null || true
        detach_all_loopdevs_for_image

        read -rp "Also delete the image file at $IMG_PATH? [y/N] " ans2
        if [[ "$ans2" =~ ^[Yy]$ ]]; then
            log "Deleting $IMG_PATH..."
            run_root "rm -f '$IMG_PATH'"
        else
            log "Keeping $IMG_PATH on the SD card (not deleted)."
        fi

        if [ -d "$CHROOT_DIR" ]; then
            log "Removing mount point directory $CHROOT_DIR..."
            su -c "rmdir '$CHROOT_DIR'" 2>/dev/null || su -c "rm -rf '$CHROOT_DIR'"
        fi
    else
        if [ -d "$CHROOT_DIR" ]; then
            log "Removing $CHROOT_DIR..."
            su -c "rm -rf '$CHROOT_DIR'"
        fi
    fi

    [ -f "$ENTER_SCRIPT" ] && { log "Removing $ENTER_SCRIPT..."; rm -f "$ENTER_SCRIPT"; }
    [ -f "$CONFIG_FILE" ] && { log "Removing $CONFIG_FILE..."; rm -f "$CONFIG_FILE"; }

    log "Alpine chroot uninstalled."
    warn "If you added an alias (e.g. 'alias alpine=...') to your ~/.bashrc, remove that line manually."
    exit 0
}

### ---- Argument parsing ------------------------------------------------------

while [ $# -gt 0 ]; do
    case "$1" in
        --uninstall|-u|uninstall)
            uninstall_chroot
            ;;
        --sdcard)
            STORAGE_MODE="sdcard"
            SD_PATH="${2:-}"
            [ -n "$SD_PATH" ] || die "--sdcard requires a path, e.g. --sdcard /storage/EAE3-364C"
            shift
            ;;
        --size)
            IMG_SIZE_MB="${2:-}"
            [ -n "$IMG_SIZE_MB" ] || die "--size requires a value in MB, e.g. --size 8192"
            shift
            ;;
        --help|-h)
            echo "Usage: bash $(basename "$0") [--sdcard PATH [--size MB]] [--uninstall]"
            echo "  (no args)              Install to internal storage ($CHROOT_DIR)"
            echo "  --sdcard PATH          Install to SD card at PATH (e.g. /storage/EAE3-364C)"
            echo "                         via a loop-mounted ext4 image (exFAT-safe)"
            echo "  --size MB              Image size in MB for --sdcard mode (default: $IMG_SIZE_MB)"
            echo "  --uninstall            Remove the installed chroot"
            exit 0
            ;;
        *)
            die "Unknown argument: $1 (use --help for usage)"
            ;;
    esac
    shift
done

if [ "$STORAGE_MODE" = "sdcard" ]; then
    [ -d "$SD_PATH" ] || die "SD card path '$SD_PATH' doesn't exist or isn't mounted. Check with: ls /storage/"
    IMG_PATH="$SD_PATH/$IMG_NAME"
fi

### ---- Step 1: prerequisites -------------------------------------------------

log "Updating Termux packages..."
pkg update -y

PKGS="wget tar coreutils"
if [ "$STORAGE_MODE" = "sdcard" ]; then
    PKGS="$PKGS e2fsprogs util-linux"
fi

log "Installing prerequisites ($PKGS)..."
pkg install -y $PKGS

require_root
ARCH="$(detect_arch)"
log "Detected architecture: $ARCH"

### ---- Step 2: prepare the target (SD card image, or plain directory) -------

if [ "$STORAGE_MODE" = "sdcard" ]; then
    log "SD card mode: target image is $IMG_PATH ($IMG_SIZE_MB MB)"

    if [ -f "$IMG_PATH" ]; then
        warn "$IMG_PATH already exists."
        read -rp "Wipe and recreate it, or keep and continue with it as-is? [w]ipe / [k]eep / [a]bort: " ans
        case "$ans" in
            [Ww]*)
                run_root "umount '$CHROOT_DIR'" 2>/dev/null || true
                detach_all_loopdevs_for_image
                run_root "rm -f '$IMG_PATH'"
                CREATE_IMAGE=1
                ;;
            [Kk]*)
                log "Keeping existing image, skipping dd/mkfs..."
                CREATE_IMAGE=0
                ;;
            *)
                die "Aborting."
                ;;
        esac
    else
        CREATE_IMAGE=1
    fi

    if [ "$CREATE_IMAGE" = "1" ]; then
        # NOTE: sparse files (truncate) can hang indefinitely on some SD cards'
        # FUSE layer (ftruncate not implemented properly), so we use a real
        # zero-filled dd here instead. Slower, but reliable.
        #
        # status=progress is only supported by GNU coreutils dd, not by
        # toybox/busybox builds. run_root's PATH now prefers Termux's
        # coreutils dd (installed above), but probe for the flag rather
        # than assume it, so this still works if coreutils is ever missing
        # or replaced.
        DD_STATUS_FLAG=""
        if run_root "dd --help" 2>/dev/null | grep -q 'status='; then
            DD_STATUS_FLAG="status=progress"
        else
            warn "dd doesn't support status=progress on this system — zero-fill will run silently."
        fi

        log "Zero-filling $IMG_SIZE_MB MB image on the SD card (this can take a while)..."
        run_root "dd if=/dev/zero of='$IMG_PATH' bs=4M count=\$(( $IMG_SIZE_MB / 4 )) conv=fsync $DD_STATUS_FLAG"

        log "Formatting image as ext4..."
        run_root "mkfs.ext4 -F '$IMG_PATH'"
    fi

    log "Setting up loop device and mounting..."
    su -c "mkdir -p '$CHROOT_DIR'"
    if run_root "mountpoint -q '$CHROOT_DIR'" 2>/dev/null; then
        log "$CHROOT_DIR is already mounted — leaving it as-is."
    else
        # Always detach any existing attachment for this path before
        # creating a new one. losetup -j matches by the path string
        # recorded at attach time, NOT by the file's current inode — if
        # the image was ever deleted and recreated at the same path (as
        # happens on a wipe-and-recreate), a stale loop device can still
        # report itself as "attached to this path" while actually
        # pointing at the old, now-unlinked data. Reusing it silently
        # mounts a ghost filesystem instead of the one just created.
        detach_all_loopdevs_for_image
        LOOPDEV="$(run_root "losetup -f")"
        run_root "losetup '$LOOPDEV' '$IMG_PATH'"
        run_root "mount -t ext4 '$LOOPDEV' '$CHROOT_DIR'" \
            || die "Failed to mount $LOOPDEV at $CHROOT_DIR. Check 'su -c dmesg | tail' for the kernel-side reason."
    fi

    log "Image mounted at $CHROOT_DIR via $(find_loopdev_for_image || echo 'unknown loop device')"
else
    if [ -d "$CHROOT_DIR" ] && [ "$(ls -A "$CHROOT_DIR" 2>/dev/null)" ]; then
        warn "$CHROOT_DIR already exists and is non-empty."
        read -rp "Wipe it and reinstall? [y/N] " ans
        if [[ "$ans" =~ ^[Yy]$ ]]; then
            su -c "rm -rf '$CHROOT_DIR'"
        else
            die "Aborting to avoid overwriting existing chroot."
        fi
    fi
    log "Creating chroot directory at $CHROOT_DIR..."
    su -c "mkdir -p '$CHROOT_DIR'"
fi

### ---- Step 3: download + extract the Alpine minirootfs ---------------------

log "Looking up latest Alpine minirootfs for $ARCH..."
LISTING_URL="$ALPINE_MIRROR/$ALPINE_BRANCH/releases/$ARCH/"
TARBALL_NAME="$(wget -qO- "$LISTING_URL" | grep -oE "alpine-minirootfs-[0-9.]+-$ARCH\.tar\.gz" | head -n1)"
[ -n "$TARBALL_NAME" ] || die "Could not find an Alpine minirootfs tarball at $LISTING_URL"
TARBALL_URL="$LISTING_URL$TARBALL_NAME"
log "Found: $TARBALL_NAME"

TMP_TARBALL="$PREFIX/tmp/$TARBALL_NAME"
mkdir -p "$PREFIX/tmp"
log "Downloading $TARBALL_URL..."
wget -O "$TMP_TARBALL" "$TARBALL_URL"

log "Extracting into $CHROOT_DIR..."
run_root "tar -xzf '$TMP_TARBALL' -C '$CHROOT_DIR' --numeric-owner"
rm -f "$TMP_TARBALL"

### ---- Step 4: basic in-chroot config -----------------------------------------

log "Writing resolv.conf and apk repositories into chroot..."
# Prefer the device's own configured DNS servers over hardcoded public
# ones: many networks (carrier, hotel/campus Wi-Fi, corporate) intercept
# or drop raw UDP:53 to 1.1.1.1/8.8.8.8 while still letting the device's
# own resolver work, since Android's normal DNS path goes through a
# stub/proxy rather than querying those IPs directly. If getprop yields
# nothing usable, fall back to public resolvers.
HOST_DNS="$(getprop net.dns1 2>/dev/null; getprop net.dns2 2>/dev/null)"
HOST_DNS="$(echo "$HOST_DNS" | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' || true)"

{
    if [ -n "$HOST_DNS" ]; then
        echo "$HOST_DNS" | while read -r ns; do echo "nameserver $ns"; done
    fi
    echo "nameserver 1.1.1.1"
    echo "nameserver 8.8.8.8"
} | su -c "cat > '$CHROOT_DIR/etc/resolv.conf'"

su -c "cat > '$CHROOT_DIR/etc/apk/repositories' <<EOF
$ALPINE_MIRROR/$ALPINE_BRANCH/main
$ALPINE_MIRROR/$ALPINE_BRANCH/community
EOF"

if [ -n "$PROXY_ENV" ]; then
    log "Proxy detected in host environment — persisting it into the chroot..."
    su -c "mkdir -p '$CHROOT_DIR/etc/profile.d'"
    {
        for v in http_proxy https_proxy no_proxy HTTP_PROXY HTTPS_PROXY NO_PROXY; do
            val="${!v:-}"
            [ -n "$val" ] && echo "export $v='$val'"
        done
        true
    } | su -c "cat > '$CHROOT_DIR/etc/profile.d/proxy.sh'"
    su -c "chmod +x '$CHROOT_DIR/etc/profile.d/proxy.sh'"
    # apk itself doesn't source profile.d — feed it the vars directly at
    # call time too (done below via PROXY_ENV in the env -i invocations).
fi

### ---- Step 5: mount + enter helper script ------------------------------------

log "Writing launcher script to $ENTER_SCRIPT..."

cat > "$ENTER_SCRIPT" <<EOF
#!/data/data/com.termux/files/usr/bin/bash
# Mounts required filesystems and chroots into Alpine.
# Run with: bash $ENTER_SCRIPT

CHROOT_DIR="$CHROOT_DIR"
STORAGE_MODE="$STORAGE_MODE"
IMG_PATH="$IMG_PATH"

if [ "\$STORAGE_MODE" = "sdcard" ]; then
    if ! su -c "mountpoint -q '\$CHROOT_DIR'" 2>/dev/null; then
        echo "[+] Mounting SD card image..."
        su -c "
            export PATH=\"$PREFIX/bin:\\\$PATH\"
            # Always detach any existing attachment for this path before
            # creating a new one. losetup -j matches by path string, not
            # inode — a stale attachment can point at old, unlinked data
            # if the image was ever deleted/recreated at the same path,
            # and reusing it would silently mount a ghost filesystem.
            losetup -j '\$IMG_PATH' 2>/dev/null | cut -d: -f1 | while IFS= read -r ld; do
                [ -n \"\\\$ld\" ] && losetup -d \"\\\$ld\"
            done
            LOOPDEV=\\\$(losetup -f)
            losetup \"\\\$LOOPDEV\" '\$IMG_PATH'
            if ! mount -t ext4 \"\\\$LOOPDEV\" '\$CHROOT_DIR'; then
                echo \"[x] Failed to mount \\\$LOOPDEV at '\$CHROOT_DIR' — aborting instead of chrooting into an empty directory.\" >&2
                exit 1
            fi
        " || exit 1
    fi
fi

su -c "
    mount -o bind /dev '\$CHROOT_DIR/dev'
    mount -o bind /dev/pts '\$CHROOT_DIR/dev/pts'
    mkdir -p '\$CHROOT_DIR/dev/shm'
    mount -t tmpfs tmpfs '\$CHROOT_DIR/dev/shm'
    mount -t proc proc '\$CHROOT_DIR/proc'
    mount -t sysfs sys '\$CHROOT_DIR/sys'
    chroot '\$CHROOT_DIR' /usr/bin/env -i \\
        HOME=/root \\
        TERM=\"\$TERM\" \\
        PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \\
        /bin/sh -l
"

echo "Exited chroot. Unmounting..."
su -c "
    umount '\$CHROOT_DIR/dev/shm' 2>/dev/null
    umount '\$CHROOT_DIR/dev/pts' 2>/dev/null
    umount '\$CHROOT_DIR/dev' 2>/dev/null
    umount '\$CHROOT_DIR/proc' 2>/dev/null
    umount '\$CHROOT_DIR/sys' 2>/dev/null
"

if [ "\$STORAGE_MODE" = "sdcard" ]; then
    su -c "
        export PATH=\"$PREFIX/bin:\\\$PATH\"
        umount '\$CHROOT_DIR' 2>/dev/null
        losetup -j '\$IMG_PATH' 2>/dev/null | cut -d: -f1 | while IFS= read -r ld; do
            [ -n \"\\\$ld\" ] && losetup -d \"\\\$ld\"
        done
    "
fi
EOF

chmod +x "$ENTER_SCRIPT"

### ---- Step 6: bootstrap apk, install bash/shadow, set root password ---------

log "Bringing up temporary mounts to configure the chroot..."
su -c "
    mount -o bind /dev '$CHROOT_DIR/dev'
    mount -o bind /dev/pts '$CHROOT_DIR/dev/pts'
    mkdir -p '$CHROOT_DIR/dev/shm'
    mount -t tmpfs tmpfs '$CHROOT_DIR/dev/shm'
    mount -t proc proc '$CHROOT_DIR/proc'
    mount -t sysfs sys '$CHROOT_DIR/sys'
"

log "Running apk update and installing bash + shadow (for a nicer shell and password tools)..."
APK_OK=0
for attempt in 1 2 3; do
    if su -c "chroot '$CHROOT_DIR' /usr/bin/env -i PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin$PROXY_ENV /bin/sh -c 'apk update && apk add bash shadow'"; then
        APK_OK=1
        break
    fi
    warn "apk update/add failed (attempt $attempt/3)"
    [ "$attempt" -lt 3 ] && sleep 3
done
if [ "$APK_OK" -ne 1 ]; then
    if [ -n "$PROXY_ENV" ]; then
        warn "apk setup failed after 3 attempts, even with proxy env vars ($PROXY_ENV ) passed through."
        warn "Check the proxy actually permits CONNECT to $ALPINE_MIRROR, and that no_proxy isn't excluding it."
    else
        warn "apk setup failed after 3 attempts — no proxy vars were detected in your shell."
        warn "If you're behind a proxy, export http_proxy/https_proxy before running this script."
    fi
    warn "Debug with: su -c \"chroot '$CHROOT_DIR' /usr/bin/env -i PATH=/usr/bin:/bin$PROXY_ENV wget -O- https://dl-cdn.alpinelinux.org\""
    warn "and: su -c \"cat '$CHROOT_DIR/etc/resolv.conf'\""
    warn "Then retry manually inside the chroot with: apk update && apk add bash shadow"
fi

log "Setting root password (default: root — change this immediately)..."
su -c "chroot '$CHROOT_DIR' /usr/bin/env -i PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin /bin/sh -c 'echo root:root | chpasswd'" || \
    warn "Could not set root password automatically — set one manually inside the chroot with 'passwd'."

log "Tearing down temporary mounts..."
su -c "
    umount '$CHROOT_DIR/dev/shm' 2>/dev/null
    umount '$CHROOT_DIR/dev/pts' 2>/dev/null
    umount '$CHROOT_DIR/dev' 2>/dev/null
    umount '$CHROOT_DIR/proc' 2>/dev/null
    umount '$CHROOT_DIR/sys' 2>/dev/null
"

# If bash installed successfully, use it as the login shell going forward
if su -c "test -x '$CHROOT_DIR/bin/bash'"; then
    sed -i 's#/bin/sh -l#/bin/bash -l#' "$ENTER_SCRIPT"
fi

if [ "$STORAGE_MODE" = "sdcard" ]; then
    log "Unmounting SD image after setup (enter-alpine.sh will remount it on demand)..."
    if ! run_root "umount '$CHROOT_DIR'"; then
        warn "umount of $CHROOT_DIR failed — leaving it mounted rather than detaching the loop device out from under it."
    else
        detach_all_loopdevs_for_image
    fi
fi

### ---- Step 7: persist config for enter/uninstall -----------------------------

save_config

### ---- Done --------------------------------------------------------------------

log "Alpine chroot installed at: $CHROOT_DIR"
if [ "$STORAGE_MODE" = "sdcard" ]; then
    log "Backing image: $IMG_PATH"
fi
log "Enter it any time with:"
echo "    bash $ENTER_SCRIPT"
echo
log "Tip: add this alias to your ~/.bashrc for convenience:"
echo "    echo 'alias alpine=\"bash $ENTER_SCRIPT\"' >> \$HOME/.bashrc"
echo
warn "Default root password was set to 'root' — change it immediately with 'passwd' inside the chroot."

