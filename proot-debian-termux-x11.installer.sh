#!/data/data/com.termux/files/usr/bin/bash
# ==============================================
# Snapdragon / Adreno GPU Accelerated XFCE4
# Proot Debian Manager for Termux
# ==============================================
set -euo pipefail

# ------------------------------
# Constants
# ------------------------------
readonly PREFIX="${PREFIX:-/data/data/com.termux/files/usr}"
readonly PROOT="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
readonly LAUNCHER="$PREFIX/bin/run-debian-x11"
readonly TMPDIR="$PREFIX/tmp"
readonly MAX_RETRIES=3
readonly VULKAN_ICD="$PREFIX/etc/vulkan/icd.d/freedreno_icd.aarch64.json"
readonly ACTIVE_USER_FILE="/etc/active_user"
readonly X11_APK_PKG="com.termux.x11"
readonly X11_APK_URL="https://github.com/termux/termux-x11/releases"

# ------------------------------
# Colors
# ------------------------------
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

# ------------------------------
# Logging
# ------------------------------
log()     { echo -e "${GREEN}[INFO]${NC}  $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}  $*"; }
error()   { echo -e "${RED}[ERROR]${NC} $*" >&2; exit 1; }
info()    { echo -e "${CYAN}[....] ${NC} $*"; }

# ------------------------------
# Helpers
# ------------------------------
check_cmd() {
    command -v "$1" >/dev/null 2>&1 || error "Required command '$1' not found. Run step 1 first."
}

confirm() {
    local prompt="${1:-Are you sure?}"
    read -rp "$prompt (y/N): " ans
    [[ "$ans" =~ ^[Yy]$ ]]
}

proot_run() {
    # Usage: proot_run <user> <command...>
    local user="$1"; shift
    proot-distro sh debian --user "$user" --shared-tmp -- bash -c "$*"
}

debian_installed() {
    [[ -d "$PROOT/usr" ]]
}

# Checks the Termux:X11 *app* (com.termux.x11), which is a SEPARATE APK from
# the `termux-x11-nightly` Termux package. The Termux package only provides
# the `termux-x11` server binary; the APK is the actual Android app that
# renders the display. Missing the APK is the #1 cause of "nothing ever
# opens, not even a cursor."
check_x11_apk_installed() {
    if command -v pm >/dev/null 2>&1 && pm path "$X11_APK_PKG" >/dev/null 2>&1; then
        return 0
    fi
    return 1
}

# ==============================================
# 1. INSTALL TERMUX DEPENDENCIES
# ==============================================
install_deps() {
    log "Adding repositories..."
    pkg install -y x11-repo tur-repo

    log "Updating packages..."
    pkg update -y && pkg upgrade -y

    log "Installing GPU/display/audio dependencies..."
    # vulkan-loader-android and vulkan-loader-generic conflict — remove the
    # android variant first. mesa-vulkan-icd-freedreno (Turnip/Adreno) needs
    # vulkan-loader-generic.
    pkg remove -y vulkan-loader-android 2>/dev/null || true
    pkg install -y \
        dbus \
        proot \
        proot-distro \
        pulseaudio \
        virglrenderer-android \
        mesa-zink \
        vulkan-loader-generic \
        termux-x11-nightly \
        xkeyboard-config \
        vulkan-tools \
        mesa-vulkan-icd-freedreno

    log "All Termux dependencies installed."

    # Verify Adreno Vulkan ICD (needed by VirGL host for kgsl GPU access)
    local icd_found=false
    for p in \
        "$PREFIX/etc/vulkan/icd.d/freedreno_icd.aarch64.json" \
        "$PREFIX/share/vulkan/icd.d/freedreno_icd.aarch64.json"
    do
        [[ -f "$p" ]] && { log "Adreno ICD found: $p"; icd_found=true; break; }
    done
    $icd_found || warn "Adreno Vulkan ICD not found. Try: pkg install mesa-vulkan-icd-freedreno"

    # Verify kgsl node — Adreno GPU kernel interface used on unrooted devices
    # (/dev/dri/ is permission-denied inside proot without root; kgsl is accessible)
    if [[ -e /dev/kgsl-3d0 ]]; then
        log "/dev/kgsl-3d0 present — Adreno kgsl path available for VirGL host."
    else
        warn "/dev/kgsl-3d0 not found — GPU acceleration may not be available."
    fi

    # ------------------------------
    # NEW: check the companion APK.
    # `termux-x11-nightly` only ships the server binary; it does NOT install
    # the Android app. Without the app there is nothing to display anything
    # in — no window, no cursor, nothing.
    # ------------------------------
    if check_x11_apk_installed; then
        log "Termux:X11 companion app is installed ($X11_APK_PKG)."
    else
        warn "Termux:X11 companion APK is NOT installed."
        warn "This is a SEPARATE app from the termux-x11-nightly package."
        warn "Install it from: $X11_APK_URL"
        warn "(Grab the .apk that matches your device's architecture and install it"
        warn " like any normal Android app, then re-run this checker.)"
    fi
}


# ==============================================
# 2. INSTALL DEBIAN CONTAINER
# ==============================================
install_debian() {
    check_cmd proot-distro

    if debian_installed; then
        warn "Debian appears to already be installed at $PROOT."
        confirm "Reinstall anyway?" || return
    fi

    log "Installing Debian proot container..."
    proot-distro install debian || error "Debian installation failed."
    termux-reload-settings

    # Timezone
    local tz
    tz=$(getprop persist.sys.timezone 2>/dev/null || echo "UTC")
    echo "$tz" > "$PROOT/etc/timezone"
    log "Timezone set to: $tz"

    # Block snapd inside container
    mkdir -p "$PROOT/etc/apt/preferences.d"
    cat > "$PROOT/etc/apt/preferences.d/nosnap.pref" << 'EOF'
Package: snapd
Pin: release a=*
Pin-Priority: -10
EOF

    # Container-wide environment
    # NOTE: GALLIUM_DRIVER=virpipe not zink — on unrooted Snapdragon devices
    # /dev/dri/ is permission-denied inside proot, causing zink to fail with
    # "ZINK: failed to choose pdev" / EGL_NOT_INITIALIZED. virpipe routes GL
    # through the VirGL server on the Termux host, which accesses the Adreno
    # GPU via /dev/kgsl-3d0 using the Turnip Vulkan driver.
    {
        echo 'XDG_RUNTIME_DIR="/data/data/com.termux/files/usr/tmp"'
        echo 'GALLIUM_DRIVER=virpipe'
        echo 'MESA_GL_VERSION_OVERRIDE=4.0'
        echo 'MESA_GLSL_VERSION_OVERRIDE=400'
        echo 'LIBGL_ALWAYS_SOFTWARE=0'
        echo 'MESA_NO_ERROR=1'
    } >> "$PROOT/etc/environment"

    echo 'GALLIUM_DRIVER=virpipe' >> "$PROOT/etc/bash.bashrc"
    echo 'export MESA_GL_VERSION_OVERRIDE=4.0' >> "$PROOT/etc/bash.bashrc"

    log "Bootstrapping Debian packages (this may take a while)..."
    proot_run root '
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

# Prevent man-db from building the manual page database (hangs in proot)
echo "man-db man-db/auto-update boolean false" | debconf-set-selections 2>/dev/null || true
mkdir -p /var/cache/man
touch /var/cache/man/index.db 2>/dev/null || true

apt-get update -qq
apt-get upgrade -y -qq
apt-get autoremove -y -qq

apt-get install -y --no-install-recommends \
    sudo git gcc build-essential cmake \
    ca-certificates \
    dbus-x11 wget apt-utils \
    locales-all dialog tzdata \
    libglvnd-dev libx11-dev \
    zenity mesa-utils \
    network-manager \
    fish lsd aria2 imagemagick \
    terminator \
    xfce4 xfce4-terminal \
    thunar-archive-plugin \
    libasound2 libasound2-plugins \
    adwaita-qt adduser \
    mesa-utils mesa-vulkan-drivers \
    x11-utils

# Config libasound2 audio
ldconfig

# Secondary pass to catch any held-back packages
apt-get upgrade -y -qq
apt-get autoremove -y -qq

# Install gl4es GPU compatibility layer
if [[ ! -d "/lib/gl4es" ]]; then
    echo "[INFO] Building gl4es..."
    rm -rf /tmp/gl4es-port 2>/dev/null
    git clone --depth=1 https://github.com/RandomCoderOrg/gl4es-port /tmp/gl4es-port
    cmake -S /tmp/gl4es-port -B /tmp/gl4es-port/build
    cmake --build /tmp/gl4es-port/build --parallel "$(nproc)"
    cmake --install /tmp/gl4es-port/build
    # /etc/environment is a static key=value file — no shell expansion allowed.
    # Prepend gl4es; the shell profile below handles the dynamic append at login.
    echo 'LD_LIBRARY_PATH=/lib/gl4es${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}' >> /etc/environment
    echo 'LIBGL_USEVGEM=1' >> /etc/environment
    # For interactive shells, safely prepend without breaking if already set
    echo 'export LD_LIBRARY_PATH="/lib/gl4es${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}"' >> /etc/bash.bashrc
    echo 'export LD_LIBRARY_PATH="/lib/gl4es${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}"' >> /etc/profile.d/gl4es.sh
    rm -rf /tmp/gl4es-port
    echo "[INFO] gl4es installed."
fi

# Disable XFWM compositor (prevents GL crashes on Adreno)
xfconf-query -c xfwm4 -p /general/use_compositing -n -t bool -s false 2>/dev/null || true

# Fix ICEauthority socket permissions
mkdir -p /tmp/.ICE-unix
chown root:root /tmp/.ICE-unix
chmod 1777 /tmp/.ICE-unix
'

    log "Debian container installed successfully."
}

# ==============================================
# 3. ADD / CONFIGURE USER
# ==============================================
add_user() {
    check_cmd proot-distro
    debian_installed || error "Debian is not installed. Run step 2 first."

    proot_run root '
read -rp "Enter username: " user
if [[ -z "$user" ]]; then
    echo "[ERROR] Username cannot be empty." >&2
    exit 1
fi

if id "$user" >/dev/null 2>&1; then
    echo "[WARN] User \"$user\" already exists. Setting as active user."
else
    useradd -m -s /bin/bash -G sudo,audio,video "$user"
    passwd "$user"
    echo "$user ALL=(ALL) NOPASSWD:ALL" > "/etc/sudoers.d/$user"
    chmod 0440 "/etc/sudoers.d/$user"
    echo "[INFO] User \"$user\" created."
fi

echo "$user" > /etc/active_user
echo "[INFO] Active user set to: $user"
'
    log "User configuration complete."
}

# ==============================================
# 4. CREATE LAUNCHER SCRIPTS
# ==============================================

# ==============================================
# 4a. Create startxfce4 script for proot shell
# ==============================================
create_launcher() {

    cat > "$PROOT/usr/bin/startxfce4" << 'EOF'
#!/bin/bash

# No set -e here — xfce4 components returning non-zero
# must not abort the session

readonly TERMUX_PREFIX="/data/data/com.termux/files/usr"
readonly TERMUX_TMP="$TERMUX_PREFIX/tmp"
readonly VULKAN_ICD="$TERMUX_PREFIX/etc/vulkan/icd.d/freedreno_icd.aarch64.json"
# NOTE: DISPLAY is set by the caller (run-debian-x11), not hardcoded here.
# Hardcoding it in two places let them silently drift out of sync before.
: "${DISPLAY:=:0}"

log()  { echo "[XFCE4] $*"; }
warn() { echo "[XFCE4][WARN] $*"; }

# GPU driver selection — 3-tier priority:
#
# 1. virpipe  — VirGL server running on Termux host using Turnip/kgsl.
#               Best option for unrooted Snapdragon: host has /dev/kgsl-3d0
#               access, proot does not need /dev/dri at all.
#
# 2. zink     — Direct Vulkan→OpenGL via Zink. Only works if /dev/dri/renderD128
#               is accessible inside proot (requires root or special permissions).
#               On stock Moto G / unrooted devices this will fail with:
#               "ZINK: failed to choose pdev" / EGL_NOT_INITIALIZED.
#
# 3. swrast   — Pure software fallback. No GPU. Always works but slow.
#
if [[ -S "$TERMUX_TMP/.virgl_test" ]] || pkill -0 -x virgl_test_server_android 2>/dev/null; then
    log "VirGL server detected -> virpipe (Adreno via host Turnip/kgsl)"
    export GALLIUM_DRIVER=virpipe
    export MESA_GL_VERSION_OVERRIDE=4.0
    export MESA_GLSL_VERSION_OVERRIDE=400
elif [[ -f "$VULKAN_ICD" ]] && [[ -e "/dev/dri/renderD128" ]]; then
    log "/dev/dri accessible + Vulkan ICD found -> zink (direct hardware)"
    export GALLIUM_DRIVER=zink
    export VK_ICD_FILENAMES="$VULKAN_ICD"
    export MESA_GL_VERSION_OVERRIDE=4.3COMPAT
    export MESA_GLES_VERSION_OVERRIDE=3.2
    export ZINK_DESCRIPTORS=lazy
else
    warn "No VirGL server and /dev/dri inaccessible -> swrast (software)"
    warn "For GPU acceleration, start run-debian-x11 from Termux instead."
    export GALLIUM_DRIVER=swrast
fi

export DISPLAY
export XDG_RUNTIME_DIR="$TERMUX_TMP"
export PULSE_SERVER=127.0.0.1
export MESA_NO_ERROR=1
export LIBGL_ALWAYS_SOFTWARE=0
export DBUS_FATAL_WARNINGS=0

log "Display         : $DISPLAY"
log "GPU driver      : $GALLIUM_DRIVER"
log "XDG_RUNTIME_DIR : $XDG_RUNTIME_DIR"
log "Starting XFCE4..."

exec dbus-launch --exit-with-session xfce4-session

EOF
    chmod +x "$PROOT/usr/bin/startxfce4"

# ==============================================
# 4b. Create run-debian-x11 termux shell script
# ==============================================
    cat > "$PREFIX/bin/run-debian-x11" << 'EOF'
#!/data/data/com.termux/files/usr/bin/bash

set -euo pipefail

readonly PREFIX="/data/data/com.termux/files/usr"
readonly XTMP="$PREFIX/tmp"
readonly ACTIVE_USER_FILE="/etc/active_user"
readonly DISPLAY_NUM=":0"
readonly X11_APK_PKG="com.termux.x11"
readonly X11_APK_URL="https://github.com/termux/termux-x11/releases"
readonly X11_START_TIMEOUT=10   # seconds to wait for the X server socket
readonly APP_START_TIMEOUT=6    # seconds to wait for the app process to appear
readonly XFCE_START_TIMEOUT=12  # seconds to wait for xfce4-session to come up

GRN='\033[0;32m'; YLW='\033[1;33m'; RED='\033[0;31m'; NC='\033[0m'
log()   { echo -e "${GRN}[INFO]${NC}  $*"; }
warn()  { echo -e "${YLW}[WARN]${NC}  $*"; }
error() { echo -e "${RED}[ERR ]${NC}  $*" >&2; exit 1; }

# ------------------------------
# NEW: verify the Termux:X11 companion APK is actually installed.
# `termux-x11-nightly` (the Termux package) only provides the `termux-x11`
# server binary. The Android app itself (com.termux.x11) is a SEPARATE APK
# that must be installed manually. Without it, nothing will ever appear —
# not even the default X cursor — because there is no app to render into.
# ------------------------------
check_x11_apk() {
    if ! command -v pm >/dev/null 2>&1; then
        warn "Cannot verify Termux:X11 app installation ('pm' not available)."
        return
    fi
    if ! pm path "$X11_APK_PKG" >/dev/null 2>&1; then
        error "Termux:X11 companion app is not installed.
       This is a SEPARATE APK from the termux-x11-nightly package.
       Download and install it from: $X11_APK_URL
       Then re-run this script."
    fi
    log "Termux:X11 app found ($X11_APK_PKG)."
}

cleanup() {
    log "Cleaning up stale X11 / VirGL / PulseAudio state..."

    # NEW: force-stop the app itself, not just the server binary. A
    # previously crashed/stuck app instance can otherwise get "resumed" in
    # a broken, invisible state instead of freshly launched.
    am force-stop "$X11_APK_PKG" 2>/dev/null || true

    # Terminate any running X11 server first
    pkill -x termux-x11 2>/dev/null || true
    pkill -f "$X11_APK_PKG" 2>/dev/null || true

    pkill -x virgl_test_server_android 2>/dev/null || true
    pkill -x pulseaudio        2>/dev/null || true
    sleep 1

    # Clean X11 sockets and locks
    rm -f  "$XTMP"/.X*-lock
    rm -rf "$XTMP/.X11-unix"
    rm -f  "$XTMP"/.virgl_test
    rm -f  "$XTMP"/.x11-shutdown.guard
    mkdir -p "$XTMP/.X11-unix"
    chmod 1777 "$XTMP/.X11-unix"
    chmod 700  "$XTMP"
}

start_pulseaudio() {
    log "Starting PulseAudio (optional)..."
    pkill -x pulseaudio 2>/dev/null || true
    sleep 0.5

    pulseaudio \
        --daemonize=yes \
        --fail=no \
        --exit-idle-time=-1 \
        --log-level=error \
        --load="module-native-protocol-tcp auth-ip-acl=127.0.0.1 auth-anonymous=1" \
        2>/dev/null || true

    sleep 3
    if pkill -0 -x pulseaudio 2>/dev/null; then
        log "PulseAudio running."
    else
        warn "PulseAudio did not start — continuing without audio."
    fi
}

start_virgl() {
    log "Starting VirGL render server..."

    local icd=""
    for candidate in \
        "$PREFIX/etc/vulkan/icd.d/freedreno_icd.aarch64.json" \
        "$PREFIX/share/vulkan/icd.d/freedreno_icd.aarch64.json"
    do
        [[ -f "$candidate" ]] && { icd="$candidate"; break; }
    done

    if [[ -n "$icd" ]]; then
        log "Adreno Vulkan ICD: $icd"
        nohup env \
            VK_ICD_FILENAMES="$icd" \
            MESA_VK_DEVICE_SELECT_FORCE_DEFAULT_DEVICE=1 \
            "$PREFIX/bin/virgl_test_server_android" \
            --use-gles \
            > "$XTMP/virgl.log" 2>&1 & disown $!
    else
        warn "No Adreno Vulkan ICD found — starting VirGL without explicit ICD."
        warn "GPU acceleration may fall back to software. Install mesa-vulkan-icd-freedreno."
        nohup "$PREFIX/bin/virgl_test_server_android" --use-gles \
            > "$XTMP/virgl.log" 2>&1 & disown $!
    fi

    local retries=0
    while [[ $retries -lt 5 ]]; do
        sleep 1
        if [[ -S "$XTMP/.virgl_test" ]]; then
            log "VirGL socket ready: $XTMP/.virgl_test"
            return 0
        fi
        (( retries++ ))
    done

    warn "VirGL socket not found after 5s. Check log: $XTMP/virgl.log"
    warn "XFCE4 will launch but GPU acceleration may not be active."
    cat "$XTMP/virgl.log" 2>/dev/null | tail -5 | while IFS= read -r line; do
        warn "virgl: $line"
    done
}

# NEW: wait for the X server itself to actually come up (socket present)
# before trying to open the app against it. Previously the script assumed
# a fixed 2s sleep was enough and never confirmed the server was alive.
wait_for_x_server() {
    local pid="$1"
    local waited=0
    log "Waiting for X server to start (pid $pid)..."
    while (( waited < X11_START_TIMEOUT )); do
        if ! kill -0 "$pid" 2>/dev/null; then
            error "termux-x11 server process died immediately. Log:
$(tail -n 15 "$XTMP/termux-x11.log" 2>/dev/null)"
        fi
        if [[ -e "$XTMP/.X11-unix/X${DISPLAY_NUM#:}" ]]; then
            log "X server socket is up."
            return 0
        fi
        sleep 1
        (( waited++ ))
    done
    warn "X server socket did not appear after ${X11_START_TIMEOUT}s — continuing anyway."
    warn "Log: $XTMP/termux-x11.log"
}

shutdown() {
    echo ""
    log "Shutting down session..."

    # Kill the tracked XFCE4 job if we started one
    [[ -n "${XFCE_PID:-}" ]] && kill "$XFCE_PID" 2>/dev/null || true

    # Kill XFCE4 inside proot
    proot-distro sh debian --user root -- \
        bash -c "pkill -x xfce4-session 2>/dev/null; pkill -x xfwm4 2>/dev/null" 2>/dev/null || true
    sleep 1

    # Stop host services
    pkill -x virgl_test_server_android 2>/dev/null || true
    pkill -x pulseaudio        2>/dev/null || true
    sleep 1

    # Close the Termux-X11 app
    am force-stop "$X11_APK_PKG" 2>/dev/null || true
    pkill -f "$X11_APK_PKG" 2>/dev/null || true

    # Clean up sockets
    rm -f  "$XTMP"/.X*-lock
    rm -f  "$XTMP"/.virgl_test
    rm -rf "$XTMP/.X11-unix"
    mkdir -p "$XTMP/.X11-unix"
    chmod 1777 "$XTMP/.X11-unix"

    log "Session closed. Goodbye."
    exit 0
}

launch_x11_app() {
    if ! command -v am >/dev/null 2>&1; then
        log "Termux:X11 app: open it manually on your device."
        return
    fi

    log "Opening Termux:X11 app..."
    # NEW: errors are no longer thrown away. If `am start` fails we want to
    # know exactly why (permissions, missing activity, wrong package, etc.)
    local am_output
    am_output=$(am start --user 0 -n "$X11_APK_PKG/$X11_APK_PKG.MainActivity" 2>&1) \
        || warn "am start reported an error:
$am_output"

    # NEW: confirm the app process actually came up. If it doesn't, this is
    # almost always a missing "display over other apps" / notification
    # permission, or the app being blocked by battery optimization.
    local waited=0
    while (( waited < APP_START_TIMEOUT )); do
        if pgrep -f "$X11_APK_PKG" >/dev/null 2>&1; then
            log "Termux:X11 app process is running."
            return 0
        fi
        sleep 1
        (( waited++ ))
    done

    warn "Termux:X11 app process never appeared after ${APP_START_TIMEOUT}s."
    warn "Things to check:"
    warn "  - Is the app actually installed? (Settings > Apps > Termux:X11)"
    warn "  - Does it have 'Display over other apps' / notification permission?"
    warn "  - Is it excluded from battery optimization?"
    warn "  - Try opening it manually from your app drawer once, then re-run."
}

# NEW: launch XFCE4 as its own tracked background job instead of relying on
# termux-x11's `-xstartup` flag. That flag is unreliable across builds — it
# can silently no-op — and gives no way to see why the session failed. This
# way we get a real PID to watch and a log file to inspect.
start_xfce4_session() {
    local user="$1"
    log "Starting XFCE4 session for user: $user"

    nohup proot-distro sh debian --user "$user" --shared-tmp -- \
        env DISPLAY="$DISPLAY_NUM" /usr/bin/startxfce4 \
        > "$XTMP/xfce4.log" 2>&1 & disown $!
    XFCE_PID=$!

    local waited=0
    while (( waited < XFCE_START_TIMEOUT )); do
        if ! kill -0 "$XFCE_PID" 2>/dev/null; then
            warn "XFCE4 session process exited early (after ${waited}s). Log:"
            tail -n 25 "$XTMP/xfce4.log" 2>/dev/null | while IFS= read -r line; do
                warn "xfce4: $line"
            done
            return 1
        fi
        if pgrep -f xfce4-session >/dev/null 2>&1; then
            log "XFCE4 session is running (pid $XFCE_PID)."
            return 0
        fi
        sleep 1
        (( waited++ ))
    done

    warn "XFCE4 did not confirm startup after ${XFCE_START_TIMEOUT}s."
    warn "It may still be starting slowly, or check: $XTMP/xfce4.log"
    return 1
}

main() {
    check_x11_apk

    local active_user
    active_user=$(
        proot-distro sh debian --user root -- \
            cat "$ACTIVE_USER_FILE" 2>/dev/null
    ) || true
    active_user="${active_user//[[:space:]]/}"
    [[ -n "$active_user" ]] \
        || error "No active user set. Run the manager and choose 'Add user' first."

    log "Session user : $active_user"
    log "Display      : $DISPLAY_NUM"

    trap shutdown INT HUP TERM

    cleanup
    start_pulseaudio
    start_virgl

    log "Starting Termux-X11 server..."
    echo ""
    log "┌─────────────────────────────────────────────────────────────┐"
    log "│ Open the Termux:X11 app on your device to see the desktop. │"
    log "│ Press Ctrl+C in this terminal to stop the session.         │"
    log "└─────────────────────────────────────────────────────────────┘"
    echo ""

    # NOTE: no `-xstartup` here anymore. That flag is unreliable across
    # termux-x11 builds (can silently no-op) and swallows any error from the
    # desktop session. XFCE4 is launched explicitly below instead, as its
    # own job with its own log, so failures are actually visible.
    nohup termux-x11 "$DISPLAY_NUM" -ac \
        > "$XTMP/termux-x11.log" 2>&1 & disown $!
    local x11_pid=$!

    # Confirm the X server is actually up before doing anything else.
    wait_for_x_server "$x11_pid"

    launch_x11_app

    # Launch the actual desktop session and confirm it stays up.
    if ! start_xfce4_session "$active_user"; then
        warn "XFCE4 may not be visible. Re-check $XTMP/xfce4.log for the real error"
        warn "(common causes: dbus session bus failing to start, xfwm4/compositor"
        warn "crashing on GPU driver issues, or a broken user profile)."
    fi

    wait "$x11_pid" 2>/dev/null || true

    log "XFCE4 session ended."
    shutdown
}

main "$@"
EOF
    chmod +x "$PREFIX/bin/run-debian-x11"
    main_menu
}

# ==============================================
# 5. RUN DEBIAN DESKTOP
# ==============================================
run_debian() {
    [[ -x "$LAUNCHER" ]] || error "Launcher not found. Run step 4 first."
    log "Launching desktop session in background..."
    nohup "$LAUNCHER" > "$TMPDIR/x11-launcher.log" 2>&1 &
    disown $!
    log "Desktop launching — check Termux:X11 app."
    log "To stop the session later, re-run and choose option 5 again (cleanup runs first)."
    log "If nothing appears, check: $TMPDIR/x11-launcher.log"
}

# ==============================================
# 6. CHECK TERMUX:X11 APP (NEW)
# ==============================================
check_x11_app_menu() {
    if check_x11_apk_installed; then
        log "Termux:X11 companion app is installed ($X11_APK_PKG)."
    else
        warn "Termux:X11 companion APK is NOT installed."
        warn "Install it from: $X11_APK_URL"
    fi
}

# ==============================================
# 7. UNINSTALL
# ==============================================
uninstall() {
    warn "This will permanently remove the Debian container, launcher, and all GPU configs."
    confirm "Proceed with uninstall?" || { log "Uninstall cancelled."; return; }

    log "Removing Debian container..."
    proot-distro remove debian  2>/dev/null || true
    rm -rf "$PROOT"

    log "Removing launcher..."
    rm -f "$LAUNCHER"

    log "Stopping running services..."
    pkill -f termux-x11        2>/dev/null || true
    pkill -f virgl_test_server_android  2>/dev/null || true
    pulseaudio --kill           2>/dev/null || true

    log "Uninstall complete."
}

# ==============================================
# MENU
# ==============================================
print_menu() {
    echo
    echo -e "${CYAN}╔════════════════════════════════════╗${NC}"
    echo -e "${CYAN}║  Proot Debian Container Installer  ║${NC}"
    echo -e "${CYAN}╚════════════════════════════════════╝${NC}"
    echo
    echo "  1) Install Termux dependencies"
    echo "  2) Install Debian container (GPU support)"
    echo "  3) Add / configure user"
    echo "  4) Create launcher scripts"
    echo "  5) Run XFCE4 desktop"
    echo "  6) Check Termux:X11 app installation"
    echo "  7) Uninstall Debian"
    echo
    echo "  q) Quit"
    echo
}

main_menu() {
    while true; do
        print_menu
        read -rp ">> " opt
        case "$opt" in
            1) install_deps        ;;
            2) install_debian      ;;
            3) add_user            ;;
            4) create_launcher     ;;
            5) run_debian          ;;
            6) check_x11_app_menu  ;;
            7) uninstall           ;;
            q|Q) log "Bye!"; exit 0 ;;
            *) warn "Invalid option: '$opt'" ;;
        esac
    done
}

main_menu