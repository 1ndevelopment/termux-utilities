#!/data/data/com.termux/files/usr/bin/bash
set -euo pipefail

# ─────────────────────────────────────────────────────────────────
#  QEMU VM manager for Termux
#
#  Guests (x86_64, emulated with TCG):
#    Alpine Linux, Debian, Ubuntu Server LTS, Arch Linux,
#    Fedora Server, Rocky Linux, or any custom bootable ISO.
#
#  The ISO is resolved from the upstream release index the first time
#  it is downloaded, then checked against the upstream SHA256 list.
#  Every guest gets its own disk, UEFI vars and firmware/display state.
#  Idempotent — safely re-run at any point to resume setup.
# ─────────────────────────────────────────────────────────────────

VM_DIR="${VM_DIR:-$HOME/vm}"
DISK_SIZE="${DISK_SIZE:-8G}"
DISK_FORMAT="${DISK_FORMAT:-qcow2}"
DISTRO="${DISTRO:-alpine}"
VM_RAM="${VM_RAM:-2048}"
VM_CPUS="${VM_CPUS:-2}"
VM_CPU="${VM_CPU:-max}"
SSH_PORT="${SSH_PORT:-2222}"
SSH_USER="${SSH_USER:-root}"
BIND_ADDR="${BIND_ADDR:-127.0.0.1}"
FIRMWARE="${FIRMWARE:-bios}"
DISPLAY_MODE="${DISPLAY_MODE:-}"
CUSTOM_ISO_URL="${CUSTOM_ISO_URL:-}"
CUSTOM_ISO_SHA256="${CUSTOM_ISO_SHA256:-}"

DEFAULT_FORWARD_PORTS="5001 8080 8081 8443 9000 9090 9443 3000 3001 5000 3306 5432 6379 27017 1883 8883"
FORWARD_PORTS="${FORWARD_PORTS:-$DEFAULT_FORWARD_PORTS}"

CONFIG_FILE="$HOME/.abe-vm.conf"
PREFIX="${PREFIX:-/data/data/com.termux/files/usr}"
BIOS_CODE="$PREFIX/share/qemu/edk2-x86_64-code.fd"
BIOS_VARS_TEMPLATE="$PREFIX/share/qemu/edk2-i386-vars.fd"

DISTRO_KEYS=(alpine debian ubuntu arch fedora rocky custom)

# Populated by refresh_paths()
DISK_PATH=""
ISO_PATH=""
BIOS_VARS=""

# ── Colours ───────────────────────────────────────────────────────
if [[ -t 1 ]]; then
  RED=$'\033[0;31m'
  GREEN=$'\033[0;32m'
  CYAN=$'\033[0;36m'
  YELLOW=$'\033[0;33m'
  BOLD=$'\033[1m'
  DIM=$'\033[2m'
  RESET=$'\033[0m'
else
  RED="" GREEN="" CYAN="" YELLOW="" BOLD="" DIM="" RESET=""
fi

step() { printf '\n%s── %s %s\n' "$BOLD$CYAN" "$1" "$RESET"; }
ok()   { printf '%s✔  %s%s\n' "$GREEN" "$1" "$RESET"; }
skip() { printf '%s⊘  %s — skipping%s\n' "$YELLOW" "$1" "$RESET"; }
err()  { printf '%s✘  %s%s\n' "$RED" "$1" "$RESET" >&2; }
info() { printf '%s   %s%s\n' "$DIM" "$1" "$RESET"; }
val()  { printf '%s%s%s\n' "$CYAN$BOLD" "$1" "$RESET"; }

# ── Validation helpers ────────────────────────────────────────────
is_uint()         { [[ ${1:-} =~ ^[0-9]+$ ]]; }
is_valid_port()   { is_uint "$1" && (( 10#$1 >= 1024 && 10#$1 <= 65535 )); }
is_valid_size()   { [[ ${1:-} =~ ^[0-9]+[GgMm]$ ]]; }
is_valid_user()   { [[ ${1:-} =~ ^[a-zA-Z0-9._-]+$ ]]; }
is_valid_bind()   { [[ ${1:-} == "127.0.0.1" || ${1:-} == "0.0.0.0" ]]; }
is_valid_fw()     { [[ ${1:-} == "bios" || ${1:-} == "uefi" ]]; }
is_valid_display(){ [[ ${1:-} == "serial" || ${1:-} == "curses" || ${1:-} == "vnc" ]]; }
is_valid_cpu()    { [[ ${1:-} =~ ^[a-zA-Z0-9._-]+$ ]]; }
is_valid_ports() {
  local p
  for p in ${1:-}; do
    is_valid_port "$p" || return 1
  done
  return 0
}
is_valid_sha256() { [[ ${1:-} =~ ^[0-9a-fA-F]{64}$ ]]; }

# ── Distro registry ───────────────────────────────────────────────
distro_valid() {
  local k
  for k in "${DISTRO_KEYS[@]}"; do
    [[ ${1:-} == "$k" ]] && return 0
  done
  return 1
}

distro_label() {
  case "${1:-$DISTRO}" in
    alpine) printf 'Alpine Linux\n' ;;
    debian) printf 'Debian (netinst)\n' ;;
    ubuntu) printf 'Ubuntu Server LTS\n' ;;
    arch)   printf 'Arch Linux\n' ;;
    fedora) printf 'Fedora Server\n' ;;
    rocky)  printf 'Rocky Linux\n' ;;
    custom) printf 'Custom ISO\n' ;;
    *)      printf 'Unknown\n' ;;
  esac
}

distro_iso_glob() {
  case "${1:-$DISTRO}" in
    alpine) printf 'alpine-*.iso\n' ;;
    debian) printf 'debian-*-amd64-netinst.iso\n' ;;
    ubuntu) printf 'ubuntu-*-live-server-amd64.iso\n' ;;
    arch)   printf 'archlinux-*-x86_64.iso\n' ;;
    fedora) printf 'Fedora-Server-netinst-*.iso\n' ;;
    rocky)  printf 'Rocky-*-boot.iso\n' ;;
    *)      printf '\n' ;;
  esac
}

# Alpine's virt ISO is serial-native. The other installers draw a graphical
# boot menu, which the terminal cannot show, so they use a local VNC server.
distro_default_display() {
  case "${1:-$DISTRO}" in
    alpine) printf 'serial\n' ;;
    *)      printf 'curses\n' ;;
  esac
}

# Each guest gets its own VNC display so several VMs can run at once.
distro_vnc_display() {
  case "${1:-$DISTRO}" in
    debian) printf '1\n' ;;
    ubuntu) printf '2\n' ;;
    arch)   printf '3\n' ;;
    fedora) printf '4\n' ;;
    rocky)  printf '5\n' ;;
    custom) printf '6\n' ;;
    *)      printf '7\n' ;;
  esac
}

# ── Config persistence ────────────────────────────────────────────
save_config() {
  local tmp="$CONFIG_FILE.tmp.$$"
  {
    printf 'VM_DIR=%q\n' "$VM_DIR"
    printf 'DISTRO=%q\n' "$DISTRO"
    printf 'DISK_SIZE=%q\n' "$DISK_SIZE"
    printf 'DISK_FORMAT=%q\n' "$DISK_FORMAT"
    printf 'VM_RAM=%q\n' "$VM_RAM"
    printf 'VM_CPUS=%q\n' "$VM_CPUS"
    printf 'VM_CPU=%q\n' "$VM_CPU"
    printf 'SSH_PORT=%q\n' "$SSH_PORT"
    printf 'SSH_USER=%q\n' "$SSH_USER"
    printf 'BIND_ADDR=%q\n' "$BIND_ADDR"
    printf 'FORWARD_PORTS=%q\n' "$FORWARD_PORTS"
    printf 'CUSTOM_ISO_URL=%q\n' "$CUSTOM_ISO_URL"
    printf 'CUSTOM_ISO_SHA256=%q\n' "$CUSTOM_ISO_SHA256"
  } >"$tmp" && mv "$tmp" "$CONFIG_FILE"
}

load_config() {
  if [[ -f "$CONFIG_FILE" ]]; then
    # shellcheck disable=SC1090
    source "$CONFIG_FILE"
    # Migrate the pre-multi-distro config.
    if [[ -z "${FORWARD_PORTS:-}" && -n "${DOCKER_PORT:-}" ]]; then
      FORWARD_PORTS="$DOCKER_PORT"
    fi
    unset ISO_URL ISO_FILENAME ISO_PATH DOCKER_PORT
  fi
}

vm_state_file() { printf '%s/.%s.vm.conf\n' "$VM_DIR" "$DISTRO"; }

save_vm_state() {
  local f tmp
  f="$(vm_state_file)"
  tmp="$f.tmp.$$"
  {
    printf 'FIRMWARE=%q\n' "$FIRMWARE"
    printf 'DISPLAY_MODE=%q\n' "$DISPLAY_MODE"
    printf 'SSH_USER=%q\n' "$SSH_USER"
  } >"$tmp" && mv "$tmp" "$f"
}

# Firmware, display and SSH user belong to the installed guest, not to
# the manager, so they are kept per distro. Old single-VM configs supply
# the Alpine values on first run.
load_vm_state() {
  local inherited_fw="${FIRMWARE:-bios}"
  local inherited_display="${DISPLAY_MODE:-}"
  local inherited_user="${SSH_USER:-root}"
  local f

  FIRMWARE="bios"
  DISPLAY_MODE="$(distro_default_display "$DISTRO")"
  SSH_USER="root"

  f="$(vm_state_file)"
  if [[ -f "$f" ]]; then
    # shellcheck disable=SC1090
    source "$f"
  elif [[ "$DISTRO" == "alpine" ]]; then
    FIRMWARE="$inherited_fw"
    [[ -n "$inherited_display" ]] && DISPLAY_MODE="$inherited_display"
    SSH_USER="$inherited_user"
  fi

  is_valid_fw "$FIRMWARE" || FIRMWARE="bios"
  is_valid_display "$DISPLAY_MODE" || DISPLAY_MODE="$(distro_default_display "$DISTRO")"
  is_valid_user "$SSH_USER" || SSH_USER="root"
}

normalize_vm_dir() {
  if [[ "$VM_DIR" == "~" ]]; then
    VM_DIR="$HOME"
  elif [[ "${VM_DIR:0:1}" == "~" && "${VM_DIR:1:1}" == "/" ]]; then
    VM_DIR="$HOME/${VM_DIR:2}"
  fi
  VM_DIR="${VM_DIR%/}"
  [[ -n "$VM_DIR" ]] || VM_DIR="$HOME/vm"
  [[ "$VM_DIR" == /* ]] || VM_DIR="$HOME/vm"
  [[ "$VM_DIR" == "/" ]] && VM_DIR="$HOME/vm"
  return 0
}

sanitize_config() {
  normalize_vm_dir
  distro_valid "$DISTRO" || DISTRO="alpine"
  is_valid_size "$DISK_SIZE" || DISK_SIZE="8G"
  [[ "$DISK_FORMAT" == "qcow2" || "$DISK_FORMAT" == "raw" ]] || DISK_FORMAT="qcow2"
  if ! is_uint "$VM_RAM" || (( 10#$VM_RAM < 256 )); then VM_RAM="2048"; fi
  if ! is_uint "$VM_CPUS" || (( 10#$VM_CPUS < 1 )); then VM_CPUS="2"; fi
  is_valid_port "$SSH_PORT" || SSH_PORT="2222"
  is_valid_ports "$FORWARD_PORTS" || FORWARD_PORTS="$DEFAULT_FORWARD_PORTS"
  VM_RAM=$((10#$VM_RAM))
  VM_CPUS=$((10#$VM_CPUS))
  SSH_PORT=$((10#$SSH_PORT))
  is_valid_bind "$BIND_ADDR" || BIND_ADDR="127.0.0.1"
  is_valid_cpu "$VM_CPU" || VM_CPU="max"
  if [[ -n "$CUSTOM_ISO_URL" && ! "$CUSTOM_ISO_URL" =~ ^https?:// ]]; then
    CUSTOM_ISO_URL=""
  fi
  if [[ -n "$CUSTOM_ISO_SHA256" ]] && ! is_valid_sha256 "$CUSTOM_ISO_SHA256"; then
    CUSTOM_ISO_SHA256=""
  fi
  return 0
}

# ── Paths and status ──────────────────────────────────────────────
find_iso() {
  if [[ "$DISTRO" == "custom" ]]; then
    [[ -n "$CUSTOM_ISO_URL" ]] || return 1
    local b="${CUSTOM_ISO_URL##*/}"
    b="${b%%[?#]*}"
    [[ -n "$b" && -f "$VM_DIR/$b" ]] && printf '%s\n' "$VM_DIR/$b"
    return 0
  fi

  local glob
  glob="$(distro_iso_glob)"
  [[ -n "$glob" ]] || return 1

  local -a found=()
  local f
  while IFS= read -r f; do
    [[ -f "$f" ]] && found+=("$f")
  done < <(compgen -G "$VM_DIR/$glob" || true)
  (( ${#found[@]} )) || return 1
  printf '%s\n' "${found[@]}" | sort -V | tail -1
}

refresh_paths() {
  DISK_PATH="$VM_DIR/${DISTRO}.${DISK_FORMAT}"
  BIOS_VARS="$VM_DIR/${DISTRO}_ovmf_vars.fd"
  ISO_PATH="$(find_iso 2>/dev/null || true)"
  VNC_DISPLAY="$(distro_vnc_display "$DISTRO")"
  VNC_PORT=$((5900 + VNC_DISPLAY))
}

qemu_installed()  { command -v qemu-system-x86_64 >/dev/null 2>&1; }
qemu_img_installed() { command -v qemu-img >/dev/null 2>&1; }
iso_exists()      { [[ -n "$ISO_PATH" ]]; }
disk_exists()     { [[ -f "$DISK_PATH" ]]; }

vm_pidfile() { printf '%s/%s.pid\n' "$VM_DIR" "$DISTRO"; }

vm_running() {
  local f pid
  f="$(vm_pidfile)"
  [[ -f "$f" ]] || return 1
  read -r pid <"$f" 2>/dev/null || return 1
  is_uint "$pid" && kill -0 "$pid" 2>/dev/null
}

stop_vm() {
  local f pid i
  f="$(vm_pidfile)"
  if ! vm_running; then
    rm -f "$f"
    skip "No running VM for $DISTRO"
    return 0
  fi
  read -r pid <"$f"
  info "Stopping $DISTRO (pid $pid)..."
  kill "$pid" 2>/dev/null || true
  for i in 1 2 3 4 5; do
    kill -0 "$pid" 2>/dev/null || break
    sleep 1
  done
  if kill -0 "$pid" 2>/dev/null; then
    err "Did not stop cleanly — sending SIGKILL (risk of disk corruption)."
    kill -9 "$pid" 2>/dev/null || true
    sleep 1
  fi
  rm -f "$f"
  ok "VM stopped"
}

# Returns 0 when busy (LISTEN) so `if host_port_busy` is true; 1 when free.
host_port_busy() {
  local port="${1:-}" hex
  is_valid_port "$port" || return 1
  printf -v hex '%04X' "$((10#$port))"

  # /proc/net/tcp{,6}: state 0A = LISTEN, port is the last hex group.
  if awk -v p="$hex" '
      $4 == "0A" {
        n = split($2, a, ":")
        if (toupper(a[n]) == p) { found = 1; exit }
      }
      END { exit(found ? 0 : 1) }
    ' /proc/net/tcp /proc/net/tcp6 2>/dev/null; then
    return 0
  fi

  if command -v ss >/dev/null 2>&1; then
    ss -tln 2>/dev/null \
      | awk -v p="$port" '{ n = split($4, a, ":"); if (a[n] == p) found = 1 } END { exit !found }' \
      && return 0
  fi

  # Android hides /proc/net/tcp and blocks ss' netlink socket. A loopback
  # connect catches listeners on 127.0.0.1 and 0.0.0.0 without root.
  if (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; then
    exec 3>&-
    return 0
  fi

  # Wildcard binds must also notice services bound to a LAN-only address.
  if [[ "${BIND_ADDR:-127.0.0.1}" == "0.0.0.0" ]] && command -v python3 >/dev/null 2>&1; then
    if python3 - "$port" <<'PY' >/dev/null 2>&1
import socket
import sys

s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
try:
    s.bind(("0.0.0.0", int(sys.argv[1])))
except OSError:
    sys.exit(0)
finally:
    s.close()
sys.exit(1)
PY
    then
      return 0
    fi
  fi
  return 1
}

# ── QEMU argument builders ────────────────────────────────────────
FW_ARGS=()
build_firmware_args() {
  FW_ARGS=()
  [[ "$FIRMWARE" == "uefi" ]] || return 0
  ensure_ovmf_vars || return 1
  FW_ARGS=(
    "-drive"
    "if=pflash,format=raw,read-only=on,file=$BIOS_CODE"
    "-drive"
    "if=pflash,format=raw,file=$BIOS_VARS"
  )
}

ensure_ovmf_vars() {
  [[ -f "$BIOS_CODE" ]] || { err "OVMF code not found: $BIOS_CODE"; return 1; }
  [[ -f "$BIOS_VARS" ]] && return 0

  if [[ "$DISTRO" == "alpine" && -f "$VM_DIR/ovmf_vars.fd" ]]; then
    # Adopt the pre-multi-distro variable store.
    cp "$VM_DIR/ovmf_vars.fd" "$BIOS_VARS"
  else
    [[ -f "$BIOS_VARS_TEMPLATE" ]] || {
      err "OVMF variable template not found: $BIOS_VARS_TEMPLATE"
      return 1
    }
    cp "$BIOS_VARS_TEMPLATE" "$BIOS_VARS"
  fi
  info "Created writable OVMF variable store: $BIOS_VARS"
}

NETDEV_ARGS=()
build_netdev_args() {
  NETDEV_ARGS=()
  local fwds p seen=" "
  fwds="hostfwd=tcp:${BIND_ADDR}:${SSH_PORT}-:22"

  for p in $FORWARD_PORTS; do
    if ! is_valid_port "$p"; then
      err "Ignoring invalid forwarded port: '$p'"
      continue
    fi
    p=$((10#$p))
    if [[ "$p" == "$SSH_PORT" ]]; then
      err "Forwarded port $p is the SSH port — skipping"
      continue
    fi
    case "$seen" in
      *" $p "*) continue ;;
    esac
    seen+="$p "
    fwds+=",hostfwd=tcp:${BIND_ADDR}:${p}-:${p}"
  done

  NETDEV_ARGS=(
    "-netdev"
    "user,id=n1,${fwds}"
    "-device"
    "virtio-net-pci,netdev=n1"
  )
}

DISPLAY_ARGS=()
VNC_ADDR="127.0.0.1"
VNC_DISPLAY=""
VNC_PORT=""
build_display_args() {
  case "$DISPLAY_MODE" in
    serial) DISPLAY_ARGS=(-nographic) ;;
    curses) DISPLAY_ARGS=(-display curses) ;;
    vnc)    DISPLAY_ARGS=(-display none -vnc "$VNC_ADDR:$VNC_DISPLAY") ;;
  esac
}

# ── Text-console boot ─────────────────────────────────────────────
# -nographic and -display curses cannot show a graphical boot menu or a
# framebuffer console. For those consoles we boot the ISO's own kernel and
# initrd directly, keeping the guest on a text console.
DIRECT_KERNEL=""
DIRECT_INITRD=""
DIRECT_APPEND=""

direct_cache_dir() { printf '%s/.text-boot/%s\n' "$VM_DIR" "$DISTRO"; }

# Pull one file out of the ISO; reject tiny output (a symlink or error page).
extract_iso_file() {
  local path="$1" dest="$2"
  [[ -f "$ISO_PATH" ]] || return 1
  bsdtar -xOf "$ISO_PATH" "$path" >"$dest" 2>/dev/null || return 1
  (( $(wc -c <"$dest") > 1000000 ))
}

extract_iso_first() {
  local dest="$1" p
  shift
  for p in "$@"; do
    if extract_iso_file "$p" "$dest"; then return 0; fi
  done
  return 1
}

# ISO volume label, read from the primary volume descriptor (offset 0x8028).
iso_label() {
  dd if="$ISO_PATH" bs=1 skip=32808 count=32 2>/dev/null \
    | tr -d '\0' | sed 's/ *$//'
}

prepare_direct_boot() {
  DIRECT_KERNEL=""; DIRECT_INITRD=""; DIRECT_APPEND=""
  [[ -n "$ISO_PATH" && -f "$ISO_PATH" ]] || return 1

  local k ilist base dir stamp want
  case "$DISTRO" in
    alpine)
      k="boot/vmlinuz-virt"
      ilist=("boot/initramfs-virt")
      base="modules=loop,squashfs,sd-mod,usb-storage quiet"
      ;;
    debian)
      k="install.amd/vmlinuz"
      ilist=("install.amd/initrd.gz")
      base="--- quiet"
      ;;
    ubuntu)
      k="casper/vmlinuz"
      ilist=("casper/initrd" "casper/initrd.gz")
      base="---"
      ;;
    arch)
      k="arch/boot/x86_64/vmlinuz-linux"
      ilist=("arch/boot/x86_64/initramfs-linux.img")
      base="archisobasedir=arch archisolabel=$(iso_label)"
      ;;
    fedora|rocky)
      k="images/pxeboot/vmlinuz"
      ilist=("images/pxeboot/initrd.img")
      base="inst.text inst.stage2=hd:LABEL=$(iso_label)"
      ;;
    *) return 1 ;;  # custom: we do not know where its kernel lives
  esac

  if ! command -v bsdtar >/dev/null 2>&1; then
    info "Installing bsdtar (needed to read the ISO)..."
    pkg install -y bsdtar >/dev/null 2>&1 || {
      err "Could not install bsdtar."
      return 1
    }
  fi

  dir="$(direct_cache_dir)"
  stamp="$dir/iso"
  want="$(basename "$ISO_PATH")"
  if [[ ! -s "$dir/kernel" || ! -s "$dir/initrd" || "$(cat "$stamp" 2>/dev/null || true)" != "$want" ]]; then
    rm -rf "$dir"
    mkdir -p "$dir" || return 1
    info "Extracting the installer kernel for the $DISPLAY_MODE console..."
    if ! extract_iso_file "$k" "$dir/kernel" ||
       ! extract_iso_first "$dir/initrd" "${ilist[@]}"; then
      err "Could not extract the boot files from the ISO."
      rm -rf "$dir"
      return 1
    fi
    printf '%s\n' "$want" >"$stamp"
  fi

  # serial puts the console on ttyS0; curses keeps the VGA text console and
  # stops the kernel from handing it to a framebuffer.
  case "$DISPLAY_MODE" in
    serial) DIRECT_APPEND="console=ttyS0,115200n8 $base" ;;
    curses) DIRECT_APPEND="nomodeset $base" ;;
  esac

  DIRECT_KERNEL="$dir/kernel"
  DIRECT_INITRD="$dir/initrd"
}

# ── Pre-flight ────────────────────────────────────────────────────
preflight_boot() {
  if vm_running; then
    local pid
    read -r pid <"$(vm_pidfile)"
    err "This VM is already running (pid $pid) and holds the forwarded ports."
    echo ""
    echo -e "  ${CYAN}1)${RESET} Stop it and boot this VM"
    echo -e "  ${CYAN}2)${RESET} Abort"
    echo ""
    echo -ne "  ${BOLD}Choose an option: ${RESET}"
    read -r choice || return 1
    if [[ "$choice" == "1" ]]; then
      stop_vm
      return 0
    fi
    info "Aborted — nothing changed."
    return 1
  fi

  local p busy=0 seen=" "
  for p in "$SSH_PORT" $FORWARD_PORTS; do
    is_valid_port "$p" || continue
    p=$((10#$p))
    case "$seen" in *" $p "*) continue ;; esac
    seen+="$p "
    if host_port_busy "$p"; then
      err "Host port $p is already in use — the VM cannot forward it."
      busy=1
    fi
  done
  if (( busy )); then
    err "Free the port, or change ports under VM settings (option 9)."
    return 1
  fi
  return 0
}

# ── Download / checksum helpers ───────────────────────────────────
http_get() {
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --retry 3 --connect-timeout 15 --max-time 60 "$1"
  elif command -v wget >/dev/null 2>&1; then
    wget -qO- --tries=3 --timeout=30 "$1"
  else
    return 1
  fi
}

download_file() {
  local url="$1" dest="$2"
  if command -v wget >/dev/null 2>&1; then
    wget -c --tries=3 --timeout=30 -O "$dest" "$url"
  elif command -v curl >/dev/null 2>&1; then
    curl -fL --retry 3 --connect-timeout 30 -C - -o "$dest" "$url"
  else
    err "Neither wget nor curl is available."
    return 1
  fi
}

sha256_file() {
  local file="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$file" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$file" | awk '{print $1}'
  elif command -v openssl >/dev/null 2>&1; then
    openssl dgst -sha256 "$file" | awk '{print $NF}'
  else
    return 1
  fi
}

# Some Fedora/Ubuntu mirrors occasionally return an empty or temporary
# page with HTTP 200, so retry the listing until the expected pattern appears.
fetch_all() {
  local url="$1" regex="$2" out i
  for i in 1 2 3; do
    out="$(http_get "$url" 2>/dev/null | grep -oE "$regex" || true)"
    if [[ -n "$out" ]]; then
      printf '%s\n' "$out"
      return 0
    fi
    sleep 1
  done
  return 1
}

fetch_latest() {
  fetch_all "$1" "$2" | sort -uV | tail -1
}

fetch_text() {
  local url="$1" out i
  for i in 1 2 3; do
    out="$(http_get "$url" 2>/dev/null || true)"
    if [[ -n "$out" ]]; then
      printf '%s\n' "$out"
      return 0
    fi
    sleep 1
  done
  return 1
}

resolve_iso_url() {
  if [[ -n "${ISO_URL_OVERRIDE:-}" ]]; then
    printf '%s\n' "$ISO_URL_OVERRIDE"
    return 0
  fi

  local base version file
  case "$DISTRO" in
    alpine)
      base="https://dl-cdn.alpinelinux.org/alpine/latest-stable/releases/x86_64"
      file="$(fetch_latest "$base/" 'alpine-virt-[0-9.]+-x86_64\.iso' || true)"
      [[ -n "$file" ]] && printf '%s/%s\n' "$base" "$file"
      ;;
    debian)
      base="https://cdimage.debian.org/debian-cd/current/amd64/iso-cd"
      file="$(fetch_latest "$base/" 'debian-[0-9.]+-amd64-netinst\.iso' || true)"
      [[ -n "$file" ]] && printf '%s/%s\n' "$base" "$file"
      ;;
    ubuntu)
      # Prefer the newest LTS point release (even year, .04).
      version="$(fetch_all "https://releases.ubuntu.com/" 'href="[0-9]+\.[0-9]+(\.[0-9]+)?/"' \
        | sed -e 's/^href="//' -e 's|/"$||' \
        | awk -F. '$1 % 2 == 0 && $2 == "04"' | sort -V | tail -1 || true)"
      [[ -n "$version" ]] || return 1
      base="https://releases.ubuntu.com/$version"
      file="$(fetch_latest "$base/" 'ubuntu-[0-9.]+-live-server-amd64\.iso' || true)"
      [[ -n "$file" ]] && printf '%s/%s\n' "$base" "$file"
      ;;
    arch)
      base="https://geo.mirror.pkgbuild.com/iso/latest"
      file="$(fetch_latest "$base/" 'archlinux-[0-9]+\.[0-9]+\.[0-9]+-x86_64\.iso' || true)"
      [[ -n "$file" ]] && printf '%s/%s\n' "$base" "$file"
      ;;
    fedora)
      version="$(fetch_all "https://download.fedoraproject.org/pub/fedora/linux/releases/" 'href="[0-9]+/"' \
        | sed -e 's/^href="//' -e 's|/"$||' | sort -V | tail -1 || true)"
      [[ -n "$version" ]] || return 1
      base="https://download.fedoraproject.org/pub/fedora/linux/releases/$version/Server/x86_64/iso"
      file="$(fetch_latest "$base/" 'Fedora-Server-netinst-x86_64-[0-9.-]+\.iso' || true)"
      [[ -n "$file" ]] && printf '%s/%s\n' "$base" "$file"
      ;;
    rocky)
      version="$(fetch_all "https://dl.rockylinux.org/pub/rocky/" 'href="[0-9]+\.[0-9]+/"' \
        | sed -e 's/^href="//' -e 's|/"$||' | sort -V | tail -1 || true)"
      [[ -n "$version" ]] || return 1
      base="https://dl.rockylinux.org/pub/rocky/$version/isos/x86_64"
      file="$(fetch_latest "$base/" "Rocky-${version}-[0-9.]+-x86_64-boot\\.iso" || true)"
      [[ -n "$file" ]] && printf '%s/%s\n' "$base" "$file"
      ;;
    custom)
      [[ -n "$CUSTOM_ISO_URL" ]] && printf '%s\n' "$CUSTOM_ISO_URL"
      ;;
  esac
}

# Prints the expected hash for a filename, or nothing when unavailable.
expected_sha() {
  local name="$1" base sums_dir sums=""
  case "$DISTRO" in
    alpine)
      sums="$(fetch_text "${ISO_URL}.sha256" || true)"
      ;;
    arch)
      sums_dir="$(dirname "$ISO_URL")"
      sums="$(fetch_text "$sums_dir/sha256sums.txt" || true)"
      ;;
    debian|ubuntu)
      sums_dir="$(dirname "$ISO_URL")"
      sums="$(fetch_text "$sums_dir/SHA256SUMS" || true)"
      ;;
    fedora)
      sums_dir="$(dirname "$ISO_URL")"
      local checksum_file
      checksum_file="$(fetch_latest "$sums_dir/" 'Fedora-Server-[0-9.-]+-x86_64-CHECKSUM' || true)"
      [[ -n "$checksum_file" ]] && sums="$(fetch_text "$sums_dir/$checksum_file" || true)"
      ;;
    rocky)
      sums_dir="$(dirname "$ISO_URL")"
      sums="$(fetch_text "$sums_dir/CHECKSUM" || true)"
      ;;
    custom)
      printf '%s\n' "${CUSTOM_ISO_SHA256:-}"
      return 0
      ;;
  esac

  [[ -n "$sums" ]] || return 1
  printf '%s\n' "$sums" | awk -v f="$name" '
    $NF == f || $NF == "*" f { print $1; exit }
    /^SHA256 \(/ {
      line = $0
      sub(/^SHA256 \(/, "", line)
      file = line
      sub(/\) = .*/, "", file)
      if (file == f) {
        sub(/.* = /, "", line)
        print line
        exit
      }
    }
  '
}

verify_iso() {
  local file="$1" name="$2" expected actual
  expected="$(expected_sha "$name" || true)"
  expected="${expected//[[:space:]]/}"

  if [[ -z "$expected" ]]; then
    if [[ "$DISTRO" == "custom" ]]; then
      info "No checksum supplied for $name — skipping verification."
      return 0
    fi
    err "Could not fetch the upstream checksum for $name."
    return 1
  fi

  info "Verifying SHA256..."
  actual="$(sha256_file "$file" 2>/dev/null || true)"
  actual="${actual//[[:space:]]/}"
  if [[ -z "$actual" ]]; then
    err "No SHA256 tool found."
    return 1
  fi
  if [[ "${actual,,}" == "${expected,,}" ]]; then
    ok "Checksum verified"
    return 0
  fi
  err "Checksum mismatch for $name"
  mv "$file" "$file.bad" 2>/dev/null || true
  err "Moved the bad download to $file.bad"
  return 1
}

# ── Prompt helpers ────────────────────────────────────────────────

# prompt_input <label> <hint> <current_value> <var_name>
prompt_input() {
  local label="$1" hint="$2" current="$3" var="$4" input
  [[ -n "$hint" ]] && echo -e "  ${DIM}${hint}${RESET}"
  echo -ne "  ${BOLD}${label}${RESET} ${DIM}[${current}]${RESET}: "
  read -r input || return 0
  if [[ -n "$input" ]]; then
    printf -v "$var" '%s' "$input"
  else
    info "Keeping: $current"
  fi
}

# prompt_select <label> <hint> <var_name> <option1> [option2 ...]
prompt_select() {
  local label="$1" hint="$2" var="$3"
  shift 3
  local -a options=("$@")
  local i current_val sel

  current_val="${!var}"
  echo -e "  ${BOLD}${label}${RESET}"
  [[ -n "$hint" ]] && echo -e "  ${DIM}${hint}${RESET}"
  echo ""
  for i in "${!options[@]}"; do
    if [[ "${options[$i]}" == "$current_val" ]]; then
      echo -e "    ${CYAN}$((i+1)))${RESET} ${options[$i]} ${GREEN}← current${RESET}"
    else
      echo -e "    ${DIM}$((i+1)))${RESET} ${options[$i]}"
    fi
  done
  echo ""
  echo -ne "  Choice [1-${#options[@]}]: "
  read -r sel || return 0
  if is_uint "$sel" && (( 10#$sel >= 1 && 10#$sel <= ${#options[@]} )); then
    printf -v "$var" '%s' "${options[$((10#$sel-1))]}"
    ok "Set to: ${options[$((10#$sel-1))]}"
  else
    info "Keeping: $current_val"
  fi
}

# ── Supported OS / help ───────────────────────────────────────────
show_supported_os() {
  cat <<'EOF'
  Supported guests (x86_64, run under QEMU TCG — no KVM on Android)

    Alpine Linux       ~70 MB   serial   Minimal; setup-alpine, ideal for Docker
    Debian netinst    ~700 MB   curses   Stable; full installer
    Ubuntu Server LTS ~2.9 GB   curses   LTS point release; subiquity installer
    Arch Linux        ~1.3 GB   curses   Rolling; archinstall
    Fedora Server     ~1.2 GB   curses   Current release; Anaconda installer
    Rocky Linux       ~1.5 GB   curses   RHEL-compatible; Anaconda installer
    Custom ISO          var     vnc      Any bootable x86_64 ISO you provide

  ISOs are resolved from the upstream release index on first download and
  checked against the upstream SHA256 list. The disk is exposed as /dev/vda,
  the ISO as /dev/sr0, and SSH is forwarded from the host.

  Non-Alpine guests default to curses (VGA text in the terminal). The script
  extracts each ISO's kernel/initrd and boots it on a text console (nomodeset
  VGA for curses, console=ttyS0 for serial), so no VNC viewer is needed.
  Serial is also supported for every installer. Custom ISOs default to VNC
  because the script does not know where their kernel lives. VNC runs on
  loopback, one port per guest (5901-5906; the menu shows the address);
  connect any VNC viewer app on this device. Booting an installed system over
  serial or curses needs a text console configured inside that guest.

  Other OSes (openSUSE, Void, Windows, BSD, ...) work through Custom ISO.
  ARM64 guests are not supported by this script; the guest arch is x86_64.
EOF
}

usage() {
  cat <<'EOF'
Usage: ./qemu-vm.sh [--list-os | --self-test | --help]

  (no option)   Interactive VM manager
  --list-os     Show supported guests and installer notes
  --self-test   Run internal validation checks
  --help        This help

Environment overrides (before first run):
  VM_DIR, DISK_SIZE, DISK_FORMAT, VM_RAM, VM_CPUS, VM_CPU,
  SSH_PORT, SSH_USER, BIND_ADDR, FORWARD_PORTS, DISTRO,
  FIRMWARE, DISPLAY_MODE, ISO_URL_OVERRIDE

Config: ~/.abe-vm.conf (global) and <VM_DIR>/.<distro>.vm.conf (per guest)
EOF
}

self_test() {
  local fail=0
  if ! is_valid_port 1024; then fail=1; fi
  if ! is_valid_port 65535; then fail=1; fi
  if is_valid_port 80; then fail=1; fi
  if is_valid_port 65536; then fail=1; fi
  if ! is_valid_size 8G; then fail=1; fi
  if ! is_valid_size 512m; then fail=1; fi
  if is_valid_size 8X; then fail=1; fi
  if ! is_valid_ports "8080 3000"; then fail=1; fi
  if ! is_valid_ports ""; then fail=1; fi
  if is_valid_ports "8080 nope"; then fail=1; fi
  if ! is_valid_user root; then fail=1; fi
  if is_valid_user "bad user"; then fail=1; fi
  if ! is_valid_bind 127.0.0.1; then fail=1; fi
  if is_valid_bind 1.2.3.4; then fail=1; fi
  if ! is_valid_display serial; then fail=1; fi
  if ! is_valid_display vnc; then fail=1; fi
  if is_valid_display gui; then fail=1; fi
  if ! distro_valid alpine; then fail=1; fi
  if distro_valid windows; then fail=1; fi

  if (( fail )); then
    err "self-test: failed"
    return 1
  fi
  ok "self-test: ok"
}

show_installer_notes() {
  step "Installer notes — $(distro_label)"
  info "The virtual disk is /dev/vda; the ISO is /dev/sr0."
  info "Create/choose the whole-disk layout on /dev/vda, not a partition."
  echo ""

  case "$DISTRO" in
    alpine)
      info "Log in as root (no password)."
      info "Run: setup-alpine"
      info "Disk: vda  |  Use disk: sys  |  Erase: y"
      info "After install: poweroff -f, then use option 6 to boot normally."
      ;;
    debian)
      info "Choose 'Install' (not 'Graphical install')."
      info "Set a root password and create a user."
      info "Select 'SSH server' when prompted for tasks."
      info "Finish the install and let the VM reboot."
      ;;
    ubuntu)
      info "Choose 'Install Ubuntu Server'."
      info "Use the whole disk (vda). Create a user."
      info "Select 'Install OpenSSH server'."
      info "Finish the install and reboot."
      ;;
    arch)
      info "At the root prompt, run: archinstall"
      info "Pick disk vda, a server profile, and enable SSH."
      info "Alternatively partition/format/mount vda manually."
      info "Finish the install and reboot."
      ;;
    fedora)
      info "Choose 'Install Fedora Server' (or the text installer)."
      info "Install to vda, set root password, create a user."
      info "Enable OpenSSH server if you want host SSH access."
      info "Finish the install and reboot."
      ;;
    rocky)
      info "Choose 'Install Rocky Linux'."
      info "Install to vda, set root password, create a user."
      info "Enable OpenSSH server if you want host SSH access."
      info "Finish the install and reboot."
      ;;
    custom)
      info "Follow your ISO's installer."
      info "Use /dev/vda for the system disk unless you know otherwise."
      info "Enable SSH in the guest if you want to use option 7."
      ;;
  esac

  echo ""
  case "$DISPLAY_MODE" in
    curses)
      info "Console: VGA text in this terminal. Tab/arrows/Enter drive the installer."
      info "Booting the installer kernel directly with a text-mode console."
      info "When the install finishes, reboot or power off — QEMU exits."
      info "Then choose option 6 to boot the installed system."
      info "Exit QEMU early: Ctrl+Alt+2, then 'quit'."
      ;;
    vnc)
      info "Console: VNC at ${VNC_ADDR}:${VNC_PORT}."
      info "Open a VNC viewer app on this device and connect to that address."
      info "Exit QEMU: press Ctrl+C in this terminal."
      ;;
    serial)
      info "Console: serial. Exit QEMU: Ctrl+A, then X."
      if [[ "$DISTRO" != "alpine" ]]; then
        info "Booting the installer kernel directly with console=ttyS0."
        info "When the install finishes, reboot or power off — QEMU exits."
        info "Then choose option 6 to boot the installed system."
      fi
      ;;
  esac
}

# ── Actions ───────────────────────────────────────────────────────
do_install_qemu() {
  step "Installing QEMU"
  if qemu_installed && qemu_img_installed; then
    skip "QEMU and qemu-img already installed"
    return 0
  fi

  pkg update -y || { err "pkg update failed"; return 1; }
  # Current Termux package is qemu-system-x86-64-headless; the underscore
  # name is kept as a fallback for older package metadata.
  if ! pkg install -y qemu-system-x86-64-headless qemu-utils wget curl bsdtar; then
    if ! pkg install -y qemu-system-x86_64-headless qemu-utils wget curl bsdtar; then
      err "Could not install QEMU packages."
      return 1
    fi
  fi

  qemu_installed || { err "qemu-system-x86_64 is still missing."; return 1; }
  ok "QEMU installed"
}

do_download_iso() {
  step "Downloading image for $(distro_label)"
  mkdir -p "$VM_DIR" || { err "Cannot create $VM_DIR"; return 1; }
  refresh_paths

  if iso_exists; then
    skip "ISO already present ($(basename "$ISO_PATH"))"
    info "Delete it under 'd' and run this again to fetch the newest version."
    return 0
  fi

  if [[ "$DISTRO" == "custom" ]]; then
    if [[ -z "$CUSTOM_ISO_URL" ]]; then
      prompt_input "Custom ISO URL" "Direct http(s) URL to a bootable x86_64 ISO." "" "CUSTOM_ISO_URL"
    fi
    if [[ -z "$CUSTOM_ISO_URL" || ! "$CUSTOM_ISO_URL" =~ ^https?:// ]]; then
      err "A valid http(s) ISO URL is required."
      CUSTOM_ISO_URL=""
      return 1
    fi
    if [[ -z "$CUSTOM_ISO_SHA256" ]]; then
      prompt_input "SHA256 (optional)" "64 hex characters; leave blank to skip verification." "" "CUSTOM_ISO_SHA256"
      is_valid_sha256 "$CUSTOM_ISO_SHA256" || CUSTOM_ISO_SHA256=""
    fi
    save_config
  fi

  local url name dest part
  url="$(resolve_iso_url || true)"
  if [[ -z "$url" ]]; then
    err "Could not resolve the latest ISO for $(distro_label)."
    err "Check your network, or set ISO_URL_OVERRIDE to a direct URL."
    return 1
  fi
  name="${url##*/}"
  name="${name%%[?#]*}"
  if [[ -z "$name" ]]; then
    err "Could not derive a filename from: $url"
    return 1
  fi
  dest="$VM_DIR/$name"

  ISO_URL="$url"
  if [[ -f "$dest" ]]; then
    info "Found existing $name — verifying it."
    verify_iso "$dest" "$name" || return 1
    refresh_paths
    ok "ISO ready: $dest"
    return 0
  fi

  info "URL: $url"
  part="$dest.part"
  if ! download_file "$url" "$part"; then
    err "Download failed. The partial file is kept for resume: $part"
    return 1
  fi
  if ! verify_iso "$part" "$name"; then
    return 1
  fi
  mv "$part" "$dest" || { err "Could not finalise $dest"; return 1; }
  refresh_paths
  ok "ISO ready: $dest"
}

do_create_disk() {
  step "Creating virtual disk"
  mkdir -p "$VM_DIR" || { err "Cannot create $VM_DIR"; return 1; }
  refresh_paths

  if disk_exists; then
    skip "Virtual disk already exists ($DISK_PATH)"
    return 0
  fi
  if ! qemu_img_installed; then
    err "qemu-img is not installed. Run option 2 first."
    return 1
  fi

  qemu-img create -f "$DISK_FORMAT" "$DISK_PATH" "$DISK_SIZE" || {
    err "Could not create $DISK_PATH"
    return 1
  }
  ok "Virtual disk created ($DISK_SIZE, $DISK_FORMAT)"
}

do_full_install() {
  do_install_qemu || return 1
  do_download_iso || return 1
  do_create_disk || return 1
  echo ""
  ok "All setup steps complete — choose option 5 to boot the installer."
}

offer_vnc_switch() {
  local ans
  info "VNC is available at ${VNC_ADDR}:${VNC_PORT}."
  echo -ne "  Switch this guest to VNC now? [Y/n]: "
  read -r ans || ans=""
  if [[ "${ans,,}" != "n" ]]; then
    DISPLAY_MODE="vnc"
    save_vm_state
    ok "Console set to VNC (${VNC_ADDR}:${VNC_PORT})"
    return 0
  fi
  return 1
}

run_qemu() {
  local iso="${1:-}" rc=0 pidfile direct_boot=0 text_console=0
  pidfile="$(vm_pidfile)"

  if vm_running; then
    err "This VM is already running."
    return 1
  fi
  rm -f "$pidfile"

  if [[ "$DISPLAY_MODE" == "curses" && ( ! -t 0 || ! -t 1 ) ]]; then
    err "Curses display needs an interactive terminal (stdin and stdout)."
    return 1
  fi

  # Alpine's virt ISO is serial-native, so serial boots it as-is. Every other
  # text console skips the ISO's graphical bootloader and boots its kernel.
  [[ "$DISPLAY_MODE" == "curses" ]] && text_console=1
  [[ "$DISPLAY_MODE" == "serial" && "$DISTRO" != "alpine" ]] && text_console=1

  if (( text_console )); then
    if [[ -n "$iso" ]] && prepare_direct_boot; then
      direct_boot=1
    elif [[ -z "$iso" && "$DISTRO" != "alpine" ]]; then
      err "An installed $(distro_label) needs a text console set up inside the guest first."
      info "Guest side: GRUB_TERMINAL=console, no splash, console=ttyS0,115200n8 for serial."
      offer_vnc_switch || info "Continuing with $DISPLAY_MODE — the screen will probably stay blank."
    else
      err "Could not prepare a $DISPLAY_MODE boot from this ISO."
      offer_vnc_switch || info "Continuing with $DISPLAY_MODE — the screen will probably stay blank."
    fi
  fi

  build_firmware_args || return 1
  build_netdev_args
  build_display_args

  local -a args=(
    -name "$DISTRO"
    -machine q35
    -accel "tcg,thread=multi"
    -cpu "$VM_CPU"
    -m "$VM_RAM"
    -smp "cpus=$VM_CPUS"
    -rtc base=utc
    -drive "file=$DISK_PATH,if=virtio,format=$DISK_FORMAT,discard=unmap"
    -device virtio-rng-pci
    -pidfile "$pidfile"
    "${FW_ARGS[@]}"
    "${NETDEV_ARGS[@]}"
    "${DISPLAY_ARGS[@]}"
  )

  if (( direct_boot )); then
    # -no-reboot: QEMU exits on the installer's final reboot so it does not
    # start the installer kernel again; boot the installed disk with option 6.
    args+=(-kernel "$DIRECT_KERNEL" -initrd "$DIRECT_INITRD" -append "$DIRECT_APPEND" -cdrom "$iso" -no-reboot)
  elif [[ -n "$iso" ]]; then
    # Boot the installer once; a guest reboot after install falls back to disk.
    args+=(-cdrom "$iso" -boot once=d)
  else
    args+=(-boot order=c)
  fi

  clear 2>/dev/null || true
  if [[ "$DISPLAY_MODE" == "vnc" ]]; then
    info "VNC server: ${VNC_ADDR}:${VNC_PORT} — open a VNC viewer app to use the VM."
    info "Press Ctrl+C in this terminal to stop QEMU."
  fi
  qemu-system-x86_64 "${args[@]}" || rc=$?
  rm -f "$pidfile"
  if [[ "$DISPLAY_MODE" == "curses" ]]; then
    stty sane 2>/dev/null || true
  fi
  # Ctrl+C is a normal way to stop a VNC-mode VM.
  (( rc == 130 )) && rc=0
  return "$rc"
}

do_boot_installer() {
  step "Booting $(distro_label) installer"
  if ! qemu_installed; then
    err "QEMU is not installed. Run option 2 first."
    return 1
  fi
  if ! disk_exists; then
    info "No virtual disk found — creating one now."
    do_create_disk || return 1
  fi
  if ! iso_exists; then
    err "ISO not found. Run option 3 first."
    return 1
  fi
  if ! preflight_boot; then
    return 1
  fi

  show_installer_notes
  echo ""
  if ! run_qemu "$ISO_PATH"; then
    err "QEMU exited with an error."
    return 1
  fi
}

do_boot_vm() {
  step "Booting $(distro_label)"
  if ! qemu_installed; then
    err "QEMU is not installed. Run option 2 first."
    return 1
  fi
  if ! disk_exists; then
    err "No virtual disk for $(distro_label). Run option 4 first."
    return 1
  fi
  if ! preflight_boot; then
    return 1
  fi

  case "$DISPLAY_MODE" in
    curses) info "Exit QEMU: Ctrl+Alt+2, then 'quit'." ;;
    vnc)    info "Exit QEMU: shut down the guest, or press Ctrl+C here." ;;
    serial) info "Exit QEMU: Ctrl+A, then X." ;;
  esac
  echo ""
  if ! run_qemu ""; then
    err "QEMU exited with an error."
    return 1
  fi
}

do_ssh() {
  step "SSH into VM"
  if ! command -v ssh >/dev/null 2>&1; then
    pkg install -y openssh || { err "Could not install openssh."; return 1; }
  fi

  if ! vm_running; then
    info "The VM does not appear to be running. Start it with option 6."
  fi
  info "Connecting to ${BIND_ADDR}:${SSH_PORT} as ${SSH_USER}..."
  info "Make sure sshd is enabled inside the guest."
  echo ""
  ssh -p "$SSH_PORT" \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    -o LogLevel=ERROR \
    -o ConnectTimeout=10 \
    "${SSH_USER}@127.0.0.1"
}

do_stop_vm() {
  step "Stopping VM"
  stop_vm
}

do_delete_iso() {
  step "Deleting ISO"
  refresh_paths
  if ! iso_exists; then
    skip "No ISO for $(distro_label)"
    return 0
  fi

  echo -ne "  ${YELLOW}Delete $(basename "$ISO_PATH")? [y/N]: ${RESET}"
  read -r confirm || return 0
  if [[ "${confirm,,}" == "y" ]]; then
    rm -f "$ISO_PATH"
    rm -rf "$(direct_cache_dir)"
    refresh_paths
    ok "ISO deleted"
  else
    info "Cancelled"
  fi
}

do_delete_disk() {
  step "Deleting VM disk"
  refresh_paths
  if ! disk_exists; then
    skip "No disk for $(distro_label)"
    return 0
  fi
  if vm_running; then
    err "Stop the VM first (option s)."
    return 1
  fi

  echo -e "  ${RED}${BOLD}WARNING: This permanently destroys $(distro_label) and all its data.${RESET}"
  echo -ne "  ${YELLOW}Type DELETE to confirm: ${RESET}"
  read -r confirm || return 0
  if [[ "$confirm" == "DELETE" ]]; then
    rm -f "$DISK_PATH" "$(vm_pidfile)" "$(vm_state_file)" "$BIOS_VARS" "${DISK_PATH}.bad"
    refresh_paths
    ok "VM disk deleted"
  else
    info "Cancelled"
  fi
}

# ── Settings menus ────────────────────────────────────────────────
do_disk_settings() {
  while true; do
    refresh_paths
    clear 2>/dev/null || true
    echo -e "${BOLD}${CYAN}"
    echo "  ╔══════════════════════════════════════╗"
    echo "  ║         Virtual Disk Settings        ║"
    echo "  ╚══════════════════════════════════════╝"
    echo -e "${RESET}"

    if disk_exists; then
      local actual_size="unknown"
      if qemu_img_installed; then
        actual_size="$(qemu-img info "$DISK_PATH" 2>/dev/null \
          | awk -F': ' '/virtual size/{print $2; exit}' || true)"
      fi
      echo -e "  ${YELLOW}⚠  Disk exists — size/format changes only affect a new disk.${RESET}"
      echo -e "     ${DIM}Path: $DISK_PATH${RESET}"
      echo -e "     ${DIM}Size: ${actual_size:-unknown}${RESET}"
      echo ""
    fi

    echo -e "  Current settings:"
    echo -e "    OS        : $(val "$(distro_label)")"
    echo -e "    Size      : $(val "$DISK_SIZE")"
    echo -e "    Format    : $(val "$DISK_FORMAT")"
    echo -e "    Directory : ${DIM}$VM_DIR${RESET}"
    echo -e "    Full path : ${DIM}$DISK_PATH${RESET}"
    echo ""
    echo -e "  ${CYAN}1)${RESET} Change size"
    echo -e "  ${CYAN}2)${RESET} Change format"
    echo -e "  ${CYAN}3)${RESET} Change directory"
    echo ""
    echo -e "  ${CYAN}b)${RESET} Back"
    echo ""
    echo -ne "  ${BOLD}Choose an option: ${RESET}"
    read -r choice || return 0
    echo ""

    case "$choice" in
      1)
        local old="$DISK_SIZE"
        prompt_input \
          "Disk size" \
          "Examples: 4G · 8G · 16G · 32G. Minimum recommended: 4G." \
          "$DISK_SIZE" "DISK_SIZE"
        if is_valid_size "$DISK_SIZE"; then
          ok "Disk size set to $DISK_SIZE"
          save_config
        else
          err "Invalid format '$DISK_SIZE' — must be e.g. 8G or 512M. Reverting."
          DISK_SIZE="$old"
        fi
        ;;
      2)
        prompt_select \
          "Disk format" \
          "qcow2 — sparse, supports snapshots (recommended). raw — full allocation, faster I/O." \
          "DISK_FORMAT" "qcow2" "raw"
        refresh_paths
        save_config
        ;;
      3)
        local old_dir="$VM_DIR"
        prompt_input \
          "VM directory" \
          "Directory where disks, ISOs and per-VM state are stored." \
          "$VM_DIR" "VM_DIR"
        normalize_vm_dir
        if [[ "$VM_DIR" != "$old_dir" ]]; then
          mkdir -p "$VM_DIR" || { err "Cannot create $VM_DIR"; VM_DIR="$old_dir"; continue; }
          info "Existing disks are not moved automatically."
          load_vm_state
          refresh_paths
          save_config
          save_vm_state
          ok "VM directory set to $VM_DIR"
        fi
        ;;
      b|B) return 0 ;;
      *) err "Invalid option: $choice" ;;
    esac

    echo ""
    echo -ne "  ${DIM}Press Enter to continue...${RESET}"
    read -r || return 0
  done
}

do_vm_settings() {
  while true; do
    clear 2>/dev/null || true
    echo -e "${BOLD}${CYAN}"
    echo "  ╔══════════════════════════════════════╗"
    echo "  ║            VM Settings               ║"
    echo "  ╚══════════════════════════════════════╝"
    echo -e "${RESET}"
    echo -e "  OS            : $(val "$(distro_label)")"
    echo -e "  RAM           : $(val "${VM_RAM} MB")"
    echo -e "  CPUs          : $(val "$VM_CPUS")"
    echo -e "  CPU model     : $(val "$VM_CPU")"
    echo -e "  SSH           : $(val "${SSH_USER}@:${SSH_PORT}")"
    echo -e "  Forward ports : $(val "$FORWARD_PORTS")"
    echo -e "  Bind address  : $(val "$BIND_ADDR")"
    echo -e "  Firmware      : $(val "$FIRMWARE")"
    echo -e "  Console       : $(val "$DISPLAY_MODE")"
    echo ""
    echo -e "  ${CYAN}1)${RESET} Change RAM"
    echo -e "  ${CYAN}2)${RESET} Change CPU count"
    echo -e "  ${CYAN}3)${RESET} Change CPU model"
    echo -e "  ${CYAN}4)${RESET} Change SSH port"
    echo -e "  ${CYAN}5)${RESET} Change SSH user"
    echo -e "  ${CYAN}6)${RESET} Change forwarded ports"
    echo -e "  ${CYAN}7)${RESET} Change bind address"
    echo -e "  ${CYAN}8)${RESET} Change firmware"
    echo -e "  ${CYAN}9)${RESET} Change console (serial/curses/vnc)"
    echo ""
    echo -e "  ${CYAN}b)${RESET} Back"
    echo ""
    echo -ne "  ${BOLD}Choose an option: ${RESET}"
    read -r choice || return 0
    echo ""

    case "$choice" in
      1)
        local old="$VM_RAM"
        prompt_input \
          "RAM (MB)" \
          "Recommended: 1024 · 2048 · 4096. Don't exceed half your device's RAM." \
          "$VM_RAM" "VM_RAM"
        if is_uint "$VM_RAM" && (( 10#$VM_RAM >= 256 )); then
          VM_RAM=$((10#$VM_RAM))
          ok "RAM set to ${VM_RAM}MB"
          save_config
        else
          err "Invalid value — must be a number ≥ 256. Reverting."
          VM_RAM="$old"
        fi
        ;;
      2)
        local old="$VM_CPUS"
        prompt_input \
          "CPU count" \
          "Recommended: 1–4. Don't exceed your device's physical core count." \
          "$VM_CPUS" "VM_CPUS"
        if is_uint "$VM_CPUS" && (( 10#$VM_CPUS >= 1 )); then
          VM_CPUS=$((10#$VM_CPUS))
          ok "CPUs set to $VM_CPUS"
          save_config
        else
          err "Invalid value — must be a positive integer. Reverting."
          VM_CPUS="$old"
        fi
        ;;
      3)
        prompt_select \
          "CPU model" \
          "max — exposes the widest feature set (recommended). qemu64 — conservative fallback for old guests." \
          "VM_CPU" "max" "qemu64"
        save_config
        ;;
      4)
        local old="$SSH_PORT"
        prompt_input \
          "SSH port" \
          "Unused host port 1024–65535. Default: 2222." \
          "$SSH_PORT" "SSH_PORT"
        if is_valid_port "$SSH_PORT"; then
          SSH_PORT=$((10#$SSH_PORT))
          ok "SSH port set to $SSH_PORT"
          save_config
        else
          err "Invalid port — must be 1024–65535. Reverting."
          SSH_PORT="$old"
        fi
        ;;
      5)
        local old="$SSH_USER"
        prompt_input \
          "SSH user" \
          "The account created inside the guest. root works for Alpine if you set a password." \
          "$SSH_USER" "SSH_USER"
        if is_valid_user "$SSH_USER"; then
          ok "SSH user set to $SSH_USER"
          save_vm_state
        else
          err "Invalid user name. Reverting."
          SSH_USER="$old"
        fi
        ;;
      6)
        local old_ports="$FORWARD_PORTS"
        prompt_input \
          "Forwarded ports" \
          "Space-separated host ports, each forwarded to the same port in the guest. Use 'none' to disable." \
          "$FORWARD_PORTS" "FORWARD_PORTS"
        [[ "$FORWARD_PORTS" == "none" ]] && FORWARD_PORTS=""
        if is_valid_ports "$FORWARD_PORTS"; then
          ok "Forwarded ports set to: ${FORWARD_PORTS:-none}"
          save_config
        else
          err "Invalid port in list — ports must be 1024–65535. Reverting."
          FORWARD_PORTS="$old_ports"
        fi
        ;;
      7)
        prompt_select \
          "Bind address" \
          "127.0.0.1 — only this device (recommended). 0.0.0.0 — expose forwarded ports to your LAN." \
          "BIND_ADDR" "127.0.0.1" "0.0.0.0"
        if [[ "$BIND_ADDR" == "0.0.0.0" ]]; then
          err "Warning: forwarded ports are now reachable from the LAN."
        fi
        save_config
        ;;
      8)
        prompt_select \
          "Firmware" \
          "bios — SeaBIOS (reliable default). uefi — OVMF. Must match how the guest was installed." \
          "FIRMWARE" "bios" "uefi"
        save_vm_state
        ;;
      9)
        prompt_select \
          "Console" \
          "vnc — graphical installers, on a per-guest loopback VNC port. serial — text over -nographic. curses — VGA text in this terminal. Installers boot their kernel directly on serial and curses." \
          "DISPLAY_MODE" "vnc" "serial" "curses"
        save_vm_state
        ;;
      b|B) return 0 ;;
      *) err "Invalid option: $choice" ;;
    esac

    echo ""
    echo -ne "  ${DIM}Press Enter to continue...${RESET}"
    read -r || return 0
  done
}

do_choose_os() {
  clear 2>/dev/null || true
  echo -e "${BOLD}${CYAN}"
  echo "  ╔══════════════════════════════════════╗"
  echo "  ║            Choose Guest OS           ║"
  echo "  ╚══════════════════════════════════════╝"
  echo -e "${RESET}"

  local i key label
  for i in "${!DISTRO_KEYS[@]}"; do
    key="${DISTRO_KEYS[$i]}"
    label="$(distro_label "$key")"
    if [[ "$key" == "$DISTRO" ]]; then
      echo -e "    ${CYAN}$((i+1)))${RESET} ${label} ${GREEN}← current${RESET}"
    else
      echo -e "    ${DIM}$((i+1)))${RESET} ${label}"
    fi
  done
  echo ""
  echo -e "  ${DIM}Each OS has its own disk and ISO. Global RAM/CPU/port settings are shared.${RESET}"
  echo ""
  echo -ne "  ${BOLD}Choice [1-${#DISTRO_KEYS[@]}] or key: ${RESET}"
  read -r sel || return 0
  echo ""

  if is_uint "$sel" && (( 10#$sel >= 1 && 10#$sel <= ${#DISTRO_KEYS[@]} )); then
    key="${DISTRO_KEYS[$((10#$sel-1))]}"
  elif distro_valid "$sel"; then
    key="$sel"
  else
    err "Invalid choice: $sel"
    return 1
  fi

  if [[ "$key" == "$DISTRO" ]]; then
    info "Already using $(distro_label "$key")."
    return 0
  fi

  save_vm_state
  DISTRO="$key"
  refresh_paths
  load_vm_state

  if [[ "$DISTRO" == "custom" && -z "$CUSTOM_ISO_URL" ]]; then
    prompt_input "Custom ISO URL" "Direct http(s) URL to a bootable x86_64 ISO." "" "CUSTOM_ISO_URL"
    if [[ -z "$CUSTOM_ISO_URL" || ! "$CUSTOM_ISO_URL" =~ ^https?:// ]]; then
      CUSTOM_ISO_URL=""
      info "No custom URL set yet; option 3 will ask again."
    fi
  fi

  refresh_paths
  save_config
  save_vm_state

  ok "Guest OS set to: $(distro_label)"
  if disk_exists; then
    info "Existing disk: $DISK_PATH"
  else
    info "No disk yet — option 3 downloads the ISO, option 4 creates the disk."
  fi
}

# ── Main menu ─────────────────────────────────────────────────────
status_icon() {
  if "$1"; then printf '%s✔%s' "$GREEN" "$RESET"; else printf '%s·%s' "$DIM" "$RESET"; fi
}

show_menu() {
  refresh_paths
  clear 2>/dev/null || true
  echo -e "${BOLD}${CYAN}"
  echo "  ╔══════════════════════════════════════╗"
  echo "  ║      QEMU VM Manager — Termux        ║"
  echo "  ╚══════════════════════════════════════╝"
  echo -e "${RESET}"

  local running="stopped"
  vm_running && running="running (pid $(<"$(vm_pidfile)"))"
  local iso_name="${ISO_PATH:+$(basename "$ISO_PATH")}"
  iso_name="${iso_name:-none}"

  echo -e "  Guest : $(val "$(distro_label)")"
  echo -e "  Status:"
  echo -e "    $(status_icon qemu_installed) QEMU installed"
  echo -e "    $(status_icon iso_exists)    ISO downloaded  ${DIM}($iso_name)${RESET}"
  echo -e "    $(status_icon disk_exists)   Virtual disk   ${DIM}($DISK_PATH)${RESET}"
  echo -e "    ${running}"
  echo ""
  local console_label="$DISPLAY_MODE"
  if [[ "$DISPLAY_MODE" == "vnc" ]]; then
    console_label="vnc ${VNC_ADDR}:${VNC_PORT}"
  fi
  echo -e "  ${DIM}Disk: $DISK_SIZE $DISK_FORMAT · RAM: ${VM_RAM}MB · CPUs: $VM_CPUS · SSH: ${SSH_USER}@:${SSH_PORT} · Bind: $BIND_ADDR · FW: $FIRMWARE · Console: ${console_label}${RESET}"
  echo ""
  echo -e "  ${BOLD}Setup${RESET}"
  echo -e "    ${CYAN}1)${RESET} Full install        ${DIM}(QEMU + ISO + disk for the current guest)${RESET}"
  echo -e "    ${CYAN}2)${RESET} Install QEMU"
  echo -e "    ${CYAN}3)${RESET} Download ISO        ${DIM}(pick a guest, then fetch + verify)${RESET}"
  echo -e "    ${CYAN}4)${RESET} Create virtual disk"
  echo ""
  echo -e "  ${BOLD}VM${RESET}"
  echo -e "    ${CYAN}5)${RESET} Boot installer      ${DIM}(first run — installs the guest)${RESET}"
  echo -e "    ${CYAN}6)${RESET} Boot VM             ${DIM}(normal start, no ISO)${RESET}"
  echo -e "    ${CYAN}7)${RESET} SSH into VM         ${DIM}(VM must be running)${RESET}"
  echo -e "    ${CYAN}s)${RESET} Stop running VM"
  echo ""
  echo -e "  ${BOLD}Settings${RESET}"
  echo -e "    ${CYAN}c)${RESET} Choose guest OS      ${DIM}(Alpine/Debian/Ubuntu/Arch/Fedora/Rocky/custom)${RESET}"
  echo -e "    ${CYAN}8)${RESET} Virtual disk settings ${DIM}(size, format, directory)${RESET}"
  echo -e "    ${CYAN}9)${RESET} VM settings           ${DIM}(RAM, CPU, ports, firmware, console)${RESET}"
  echo ""
  echo -e "  ${BOLD}Maintenance${RESET}"
  echo -e "    ${CYAN}o)${RESET} Supported OS / help"
  echo -e "    ${CYAN}d)${RESET} Delete ISO          ${DIM}(then 3 fetches the latest)${RESET}"
  echo -e "    ${CYAN}x)${RESET} Delete VM disk      ${DIM}(${RED}destructive — wipes this guest${RESET}${DIM})${RESET}"
  echo ""
  echo -e "    ${CYAN}q)${RESET} Quit"
  echo ""
  echo -ne "  ${BOLD}Choose an option: ${RESET}"
}

init() {
  load_config
  sanitize_config
  mkdir -p "$VM_DIR" || { err "Cannot create VM directory: $VM_DIR"; return 1; }
  refresh_paths
  load_vm_state
  refresh_paths
  save_config
  save_vm_state
}

main() {
  case "${1:-}" in
    -h|--help)
      usage
      return 0
      ;;
    --list-os)
      show_supported_os
      return 0
      ;;
    --self-test)
      self_test
      return $?
      ;;
    "")
      ;;
    *)
      err "Unknown option: $1"
      usage
      return 2
      ;;
  esac

  init || return 1

  while true; do
    show_menu
    read -r choice || return 0
    echo ""
    case "$choice" in
      1) do_full_install || true ;;
      2) do_install_qemu || true ;;
      3) do_choose_os && do_download_iso || true ;;
      4) do_create_disk || true ;;
      5) do_boot_installer || true ;;
      6) do_boot_vm || true ;;
      7) do_ssh || true ;;
      8) do_disk_settings || true ;;
      9) do_vm_settings || true ;;
      c|C) do_choose_os || true ;;
      s|S) do_stop_vm || true ;;
      o|O) show_supported_os ;;
      d|D) do_delete_iso || true ;;
      x|X) do_delete_disk || true ;;
      q|Q) echo -e "${DIM}Bye.${RESET}"; return 0 ;;
      *) err "Invalid option: $choice" ;;
    esac
    echo ""
    echo -ne "  ${DIM}Press Enter to return to menu...${RESET}"
    read -r || return 0
  done
}

# Allow tests to source the helpers without starting the UI.
if [[ "${BASH_SOURCE[0]}" != "$0" ]]; then
  return 0
fi

main "$@"
