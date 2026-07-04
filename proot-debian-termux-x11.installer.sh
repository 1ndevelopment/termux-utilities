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
        mesa-vulkan-icd-freedreno \
        jq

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
    terminator jq \
    xfce4 xfce4-terminal \
    gnome-themes-extra \
    xarchiver zip p7zip \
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

# Disable XFWM compositor (prevents GL crashes on Adreno)
xfconf-query -c xfwm4 -p /general/use_compositing -n -t bool -s false 2>/dev/null || true

# Fix ICEauthority socket permissions
mkdir -p /tmp/.ICE-unix
chown root:root /tmp/.ICE-unix
chmod 1777 /tmp/.ICE-unix
'

# Install gl4es GPU compatibility layer
if [[ ! -d "$PROOT/lib/gl4es" ]]; then
    log "Building gl4es..."
    proot_run root "
rm -rf /tmp/gl4es-port 2>/dev/null
git clone --depth=1 https://github.com/RandomCoderOrg/gl4es-port /tmp/gl4es-port
cmake -S /tmp/gl4es-port -B /tmp/gl4es-port/build
cmake --build /tmp/gl4es-port/build --parallel $(nproc)
cmake --install /tmp/gl4es-port/build
# /etc/environment is a static key=value file — no shell expansion allowed.
# Prepend gl4es; the shell profile below handles the dynamic append at login.
echo 'LD_LIBRARY_PATH=/lib/gl4es${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}' >> /etc/environment
echo 'LIBGL_USEVGEM=1' >> /etc/environment
# For interactive shells, safely prepend without breaking if already set
echo 'export LD_LIBRARY_PATH="/lib/gl4es${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}"' >> /etc/bash.bashrc
echo 'export LD_LIBRARY_PATH="/lib/gl4es${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}"' >> /etc/profile.d/gl4es.sh
rm -rf /tmp/gl4es-port
"
    log "Gl4es installed."
fi
    log "Debian container installed successfully."
}

# ==============================================
# 3. INSTALL EXTRA GOODIES
# ==============================================

extra_goodies() {

    install_wine() {
        # Install wine
        if [[ ! -d "$PROOT/usr/local/bin/wine-bin" ]]; then
            log "Installing wine..."
            WINE_URL=$(curl -fsSL https://api.github.com/repos/Kron4ek/Wine-Builds/releases/latest | \
                jq -r '[.assets[] | select(.name | test("^wine-[0-9.]+-x86\\.tar\\.xz$"))] | .[0].browser_download_url')
            proot_run root "
            curl -fSL --progress-bar -o /tmp/wine-x86.tar.xz $WINE_URL;
            mkdir -p /usr/local/bin/wine-bin
            tar -xJf /tmp/wine-x86.tar.xz -C /usr/local/bin/wine-bin --strip-components=1
            ln -s /usr/local/bin/wine-bin/bin/wine /usr/local/bin/wine && ln -s /usr/local/bin/wine-bin/bin/winecfg /usr/local/bin/winecfg
            rm -rf /tmp/wine-x86.tar.xz
            "
            log "Wine installed."
        fi
    }

    install_box() {
        # Install box64 (x64_86 wrapper for arm64 devices)
        if [[ ! -d "$PROOT/usr/local/bin/box64" ]]; then
            log "Building Box64..."
            proot_run root "
            git clone https://github.com/ptitSeb/box64 /tmp/box64
            cd /tmp/box64 && mkdir build && cd build
            cmake .. -DARM64=1 -DCMAKE_BUILD_TYPE=RelWithDebInfo
            make -j$(nproc) && make install
            rm -rf /tmp/box64
            "
            log "Box64 installed."
        fi
        # Install box86 (needed for 32-bit wine components)
        if [[ ! -d "$PROOT/usr/local/bin/box86" ]]; then
            log "Building Box86..."
            proot_run root "
            dpkg --add-architecture armhf
            apt-get update && apt-get install crossbuild-essential-armhf -y
            git clone https://github.com/ptitSeb/box86 /tmp/box86
            cd /tmp/box86 && mkdir build && cd build
            cmake .. -DARM64=1 -DCMAKE_BUILD_TYPE=RelWithDebInfo
            make -j$(nproc) && make install
            rm -rf /tmp/box86
            "
            log "Box86 installed."
        fi
    }

    install_floorp() {
        # Install floorp (web browser)
        if [[ ! -d "$PROOT/usr/local/bin/floorp-bin" ]]; then
            log "Installing floorp browser..."
            FLOORP_URL=$(curl -fsSL https://api.github.com/repos/Floorp-Projects/Floorp/releases/latest | \
                jq -r '[.assets[] | select(.name | contains("aarch64") and contains("linux") and endswith(".tar.xz"))] | .[0].browser_download_url')
            proot_run root "
            curl -fSL --progress-bar -o /tmp/floorp-linux-aarch64.tar.xz $FLOORP_URL
            mkdir -p /usr/local/bin/floorp-bin
            tar -xJf /tmp/floorp-linux-aarch64.tar.xz -C /usr/local/bin/floorp-bin --strip-components=1
            ln -s /usr/local/bin/floorp-bin/floorp /usr/local/bin/floorp
            rm -rf /tmp/floorp-linux-aarch64.tar.xz
            "
            log "Floorp browser installed."
        fi
    }

    print_goodies_menu() {
        echo
        echo -e "${CYAN}╔══════════════════════╗${NC}"
        echo -e "${CYAN}║  Extra Goodies Menu  ║${NC}"
        echo -e "${CYAN}╚══════════════════════╝${NC}"
        echo
        echo "  1) Wine"
        echo "  2) Box64/86"
        echo "  3) Floorp Browser"
        echo
        echo "  b) Back"
        echo
    }

    while true; do
        print_goodies_menu
        read -rp ">> " opt
        case "$opt" in
            1) install_wine   ;;
            2) install_box    ;;
            3) install_floorp ;;
            b|B) clear && main_menu ;;
            *) warn "Invalid option: '$opt'" ;;
        esac
    done

}

# ==============================================
# 4. ADD / CONFIGURE USER
# ==============================================
add_user() {
    check_cmd proot-distro
    debian_installed || error "Debian is not installed. Run step 2 first."

    read -rp "Enter username: " user
    if [[ -z "$user" ]]; then
        error "Username cannot be empty."
    fi

    proot_run root "
if id \"$user\" >/dev/null 2>&1; then
    echo \"[WARN] User \\\"$user\\\" already exists. Setting as active user.\"
else
    useradd -m -s /bin/bash -G sudo,audio,video \"$user\"
    passwd \"$user\"
    echo \"$user ALL=(ALL) NOPASSWD:ALL\" > \"/etc/sudoers.d/$user\"
    chmod 0440 \"/etc/sudoers.d/$user\"
    echo -e \"\033[0;32m[INFO]\033[0m User \\\"$user\\\" created.\"
fi

echo \"$user\" > /etc/active_user
"
    log "Active user set to: $user"

    log "User configuration complete."
}

# ==============================================
# 5. CREATE LAUNCHER SCRIPTS
# ==============================================

# ==============================================
# 5a. Create startxfce4 script for proot shell
# ==============================================
create_launcher() {

    cat > "$PROOT/usr/bin/startxfce4" << 'EOF'
#!/bin/bash

# No set -e here — xfce4 components returning non-zero
# must not abort the session

readonly TERMUX_PREFIX="/data/data/com.termux/files/usr"
readonly TERMUX_TMP="$TERMUX_PREFIX/tmp"
readonly VULKAN_ICD="$TERMUX_PREFIX/etc/vulkan/icd.d/freedreno_icd.aarch64.json"
readonly DISPLAY_NUM="${DISPLAY:-:0}"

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

export DISPLAY="${DISPLAY:-:0}"
export XDG_RUNTIME_DIR="/tmp"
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
# 5b. Create run-debian-x11 termux shell script
# ==============================================
    cat > "$PREFIX/bin/run-debian-x11" << 'EOF'
#!/data/data/com.termux/files/usr/bin/bash

set -euo pipefail

readonly PREFIX="/data/data/com.termux/files/usr"
readonly XTMP="$PREFIX/tmp"
readonly ACTIVE_USER_FILE="/etc/active_user"
readonly DISPLAY_NUM=":0"

GRN='\033[0;32m'; YLW='\033[1;33m'; RED='\033[0;31m'; NC='\033[0m'
log()   { echo -e "${GRN}[INFO]${NC}  $*"; }
warn()  { echo -e "${YLW}[WARN]${NC}  $*"; }
error() { echo -e "${RED}[ERR ]${NC}  $*" >&2; exit 1; }

cleanup() {
    log "Cleaning up stale X11 / VirGL / PulseAudio state..."
    pkill -x termux-x11        2>/dev/null || true
    pkill -x virgl_test_server_android 2>/dev/null || true
    pkill -x pulseaudio        2>/dev/null || true
    sleep 1

    rm -f  "$XTMP"/.X*-lock
    rm -rf "$XTMP/.X11-unix"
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

start_x11() {
    log "Starting Termux-X11 on display $DISPLAY_NUM ..."
    nohup termux-x11 "$DISPLAY_NUM" -ac > "$XTMP/termux-x11.log" 2>&1 & disown $!
    log "Termux-X11 launched (log: $XTMP/termux-x11.log)"
    sleep 2
}

start_virgl() {
    log "Starting VirGL render server..."

    # Search both common ICD locations (package version dependent)
    local icd=""
    for candidate in \
        "$PREFIX/etc/vulkan/icd.d/freedreno_icd.aarch64.json" \
        "$PREFIX/share/vulkan/icd.d/freedreno_icd.aarch64.json"
    do
        [[ -f "$candidate" ]] && { icd="$candidate"; break; }
    done

    if [[ -n "$icd" ]]; then
        log "Adreno Vulkan ICD: $icd"
        # Launch VirGL with Turnip/kgsl backend — no /dev/dri needed
        # TU_DEBUG=noconform removed — not valid on Mesa >= 26 (Adreno 840)
        # --use-egl-surfaceless removed — requires host EGL, not in Termux
        nohup env \
            VK_ICD_FILENAMES="$icd" \
            MESA_VK_DEVICE_SELECT_FORCE_DEFAULT_DEVICE=1 \
            "$PREFIX/bin/virgl_test_server_android" \
            > "$XTMP/virgl.log" 2>&1 & disown $!
    else
        warn "No Adreno Vulkan ICD found — starting VirGL without explicit ICD."
        warn "GPU acceleration may fall back to software. Install mesa-vulkan-icd-freedreno."
        nohup "$PREFIX/bin/virgl_test_server_android" \
            > "$XTMP/virgl.log" 2>&1 & disown $!
    fi

    # Wait and verify socket was created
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

shutdown() {
    echo ""
    log "Shutting down session..."

    # 1. Kill the XFCE4 session cleanly first
    proot-distro sh debian --user root -- \
        bash -c "pkill -x xfce4-session 2>/dev/null; pkill -x xfwm4 2>/dev/null" 2>/dev/null || true
    sleep 1

    # 2. Stop services on the Termux host
    pkill -x virgl_test_server_android 2>/dev/null || true
    pkill -x pulseaudio        2>/dev/null || true
    sleep 1

    # 3. Close the Termux-X11 app
    termux-x11 "$DISPLAY_NUM" --terminate 2>/dev/null || \
        am force-stop com.termux.x11 2>/dev/null || \
        pkill -f "termux.x11" 2>/dev/null || true

    # 4. Clean up sockets and lock files
    rm -f  "$XTMP"/.X*-lock
    rm -f  "$XTMP"/.virgl_test
    rm -rf "$XTMP/.X11-unix"
    mkdir -p "$XTMP/.X11-unix"
    chmod 1777 "$XTMP/.X11-unix"

    log "Session closed. Goodbye."
    exit 0
}

launch_x11_app() {
    # Open the Termux-X11 companion app on the Android side.
    # am (Activity Manager) is available in Termux without root.
    if command -v am >/dev/null 2>&1; then
        log "Opening Termux-X11 app..."
        am start \
            --user 0 \
            -n com.termux.x11/com.termux.x11.MainActivity \
            2>/dev/null || true
        sleep 1
    else
        log "Termux-X11 app: open it manually on your device."
    fi
}

main() {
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
    log "Press Ctrl+C or close this terminal to end the session gracefully."

    # Register trap — catches Ctrl+C (INT), terminal close (HUP), and kill (TERM)
    trap shutdown INT HUP TERM

    cleanup
    start_pulseaudio
    start_x11
    launch_x11_app
    start_virgl

    log "Launching XFCE4 in proot..."
    # Run in background so the trap above can fire when needed
    proot-distro sh debian \
        --user "$active_user" \
        --shared-tmp \
        -- env DISPLAY="$DISPLAY_NUM" /usr/bin/startxfce4 &
    local proot_pid=$!

    # Wait for proot/XFCE4 to exit (naturally or via trap)
    wait "$proot_pid" 2>/dev/null || true

    # XFCE4 session ended on its own (e.g. user logged out from the desktop)
    log "XFCE4 session ended."
    shutdown
}

main "$@"
EOF
    chmod +x "$PREFIX/bin/run-debian-x11"
    main_menu
}

# ==============================================
# 6. RUN DEBIAN DESKTOP
# ==============================================
run_debian() {
    [[ -x "$LAUNCHER" ]] || error "Launcher not found. Run step 4 first."
    exec "$LAUNCHER"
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
    echo "  3) Install extra goodies"
    echo "  4) Add / configure user"
    echo "  5) Create launcher scripts"
    echo "  6) Run XFCE4 desktop"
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
            1) install_deps    ;;
            2) install_debian  ;;
            3) extra_goodies   ;;
            4) add_user        ;;
            5) create_launcher ;;
            6) run_debian      ;;
            7) uninstall       ;;
            q|Q) log "Bye!"; exit 0 ;;
            *) warn "Invalid option: '$opt'" ;;
        esac
    done
}
main_menu
