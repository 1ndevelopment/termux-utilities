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
readonly PROOT="$PREFIX/var/lib/proot-distro/installed-rootfs/debian"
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
    pkg install -y \
        dbus \
        proot \
        proot-distro \
        pulseaudio \
        virglrenderer-android \
        mesa-zink \
        vulkan-loader-android \
        termux-x11-nightly \
        xkeyboard-config

    log "All Termux dependencies installed."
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
    {
        echo 'XDG_RUNTIME_DIR="/data/data/com.termux/files/usr/tmp"'
        echo 'GALLIUM_DRIVER=zink'
        echo 'MESA_NO_ERROR=1'
    } >> "$PROOT/etc/environment"

    echo 'GALLIUM_DRIVER=zink' >> "$PROOT/etc/bash.bashrc"

    log "Bootstrapping Debian packages (this may take a while)..."
    proot_run root '
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

apt-get update -qq
apt-get upgrade -y -qq
apt-get autoremove -y -qq

apt-get install -y --no-install-recommends \
    sudo git gcc build-essential cmake \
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
    adwaita-qt adduser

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
    echo 'LD_LIBRARY_PATH=/lib/gl4es' >> /etc/environment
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
readonly DISPLAY_NUM=":1"

log()  { echo "[XFCE4] $*"; }
warn() { echo "[XFCE4][WARN] $*"; }

# GPU — detected once, no loop
if [[ -f "$VULKAN_ICD" ]]; then
    log "Adreno Vulkan ICD found -> Zink (hardware acceleration)"
    export GALLIUM_DRIVER=zink
    export VK_ICD_FILENAMES="$VULKAN_ICD"
else
    warn "No Vulkan ICD found -> swrast (software rendering)"
    export GALLIUM_DRIVER=swrast
fi

export DISPLAY="$DISPLAY_NUM"
export XDG_RUNTIME_DIR="$TERMUX_TMP"
export PULSE_SERVER=127.0.0.1
export MESA_NO_ERROR=1
export MESA_GL_VERSION_OVERRIDE=4.3COMPAT
export MESA_GLES_VERSION_OVERRIDE=3.2
export ZINK_DESCRIPTORS=lazy
export DBUS_FATAL_WARNINGS=0

log "Display          : $DISPLAY"
log "GPU driver       : $GALLIUM_DRIVER"
log "XDG_RUNTIME_DIR  : $XDG_RUNTIME_DIR"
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
readonly DISPLAY_NUM=":1"

GRN='\033[0;32m'; YLW='\033[1;33m'; RED='\033[0;31m'; NC='\033[0m'
log()   { echo -e "${GRN}[INFO]${NC}  $*"; }
warn()  { echo -e "${YLW}[WARN]${NC}  $*"; }
error() { echo -e "${RED}[ERR ]${NC}  $*" >&2; exit 1; }

cleanup() {
    log "Cleaning up stale X11 / VirGL / PulseAudio state..."
    pkill -x termux-x11        2>/dev/null || true
    pkill -x virgl_test_server 2>/dev/null || true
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
    nohup virgl_test_server --use-egl-surfaceless --use-gles > "$XTMP/virgl.log" 2>&1 & disown $!
    sleep 1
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

    cleanup
    start_pulseaudio
    start_x11
    start_virgl

    log "Launching XFCE4 in proot..."
    exec proot-distro sh debian \
        --user "$active_user" \
        --shared-tmp \
        -- /usr/bin/startxfce4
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
    exec "$LAUNCHER"
}

# ==============================================
# 6. UNINSTALL
# ==============================================
uninstall() {
    warn "This will permanently remove the Debian container, launcher, and all GPU configs."
    confirm "Proceed with uninstall?" || { log "Uninstall cancelled."; return; }

    log "Stopping running services..."
    pkill -f termux-x11        2>/dev/null || true
    pkill -f virgl_test_server  2>/dev/null || true
    pulseaudio --kill           2>/dev/null || true

    log "Removing Debian container..."
    proot-distro remove debian  2>/dev/null || true
    rm -rf "$PROOT"

    log "Removing launcher..."
    rm -f "$LAUNCHER"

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
    echo "  6) Uninstall Debian"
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
            3) add_user        ;;
            4) create_launcher ;;
            5) run_debian      ;;
            6) uninstall       ;;
            q|Q) log "Bye!"; exit 0 ;;
            *) warn "Invalid option: '$opt'" ;;
        esac
    done
}

main_menu
