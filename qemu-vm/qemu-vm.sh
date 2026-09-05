#!/data/data/com.termux/files/usr/bin/bash
set -euo pipefail

# ─────────────────────────────────────────────────────────────────
#  Alpine Linux QEMU Installer for Termux
#  Idempotent — safely re-run at any point to resume setup.
# ─────────────────────────────────────────────────────────────────

VM_DIR="$HOME/vm"
DISK_SIZE="8G"
DISK_FORMAT="qcow2"
ISO_FILENAME="alpine-virt-3.19.1-x86_64.iso"
ISO_PATH="$VM_DIR/$ISO_FILENAME"
ISO_URL="https://dl-cdn.alpinelinux.org/alpine/v3.19/releases/x86_64/alpine-virt-3.19.1-x86_64.iso"
FIRMWARE="bios"                              # boot firmware: bios (SeaBIOS) or uefi (OVMF/EDK2)
EFI_CODE="$PREFIX/share/qemu/edk2-x86_64-code.fd"
EFI_VARS="$VM_DIR/edk2_x86_64_vars.fd"       # writable UEFI variable store (auto-created for uefi)
VM_RAM="2048"
VM_CPUS="2"
SSH_PORT="2222"

# Disk path is derived — always in sync with format
disk_path() { echo "$VM_DIR/alpine.${DISK_FORMAT}"; }

# ── Config persistence ────────────────────────────────────────────
CONFIG_FILE="$HOME/.abe-vm.conf"

save_config() {
  cat > "$CONFIG_FILE" <<EOF
VM_DIR="$VM_DIR"
DISK_SIZE="$DISK_SIZE"
DISK_FORMAT="$DISK_FORMAT"
VM_RAM="$VM_RAM"
VM_CPUS="$VM_CPUS"
SSH_PORT="$SSH_PORT"
FIRMWARE="$FIRMWARE"
EOF
}

load_config() {
  if [[ -f "$CONFIG_FILE" ]]; then
    source "$CONFIG_FILE"
    ISO_PATH="$VM_DIR/$ISO_FILENAME"
  fi
}

load_config

# ── Colours ───────────────────────────────────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
CYAN='\033[0;36m'
YELLOW='\033[0;33m'
BOLD='\033[1m'
DIM='\033[2m'
RESET='\033[0m'

step() { echo -e "\n${BOLD}${CYAN}── $1 ${RESET}"; }
ok()   { echo -e "${GREEN}✔  $1${RESET}"; }
skip() { echo -e "${YELLOW}⊘  $1 — skipping${RESET}"; }
err()  { echo -e "${RED}✘  $1${RESET}" >&2; }
info() { echo -e "${DIM}   $1${RESET}"; }
val()  { echo -e "${CYAN}${BOLD}$1${RESET}"; }

# ── Status helpers ────────────────────────────────────────────────
qemu_installed() { command -v qemu-system-x86_64 &>/dev/null; }
iso_exists()     { [[ -f "$ISO_PATH" ]]; }
disk_exists()    { [[ -f "$(disk_path)" ]]; }
disk_has_os()    { local s; s=$(stat -c %s "$(disk_path)" 2>/dev/null || echo 0); (( s > 1048576 )); }

status_icon() {
  if $1; then echo -e "${GREEN}✔${RESET}"; else echo -e "${DIM}·${RESET}"; fi
}

# ── Prompt helpers ────────────────────────────────────────────────

# prompt_input <label> <hint> <current_value> <var_name>
prompt_input() {
  local label="$1"
  local hint="$2"
  local current="$3"
  local var="$4"
  [[ -n "$hint" ]] && echo -e "  ${DIM}${hint}${RESET}"
  echo -ne "  ${BOLD}${label}${RESET} ${DIM}[${current}]${RESET}: "
  read -r input
  if [[ -n "$input" ]]; then
    eval "$var=\"$input\""
  else
    info "Keeping: $current"
  fi
}

# prompt_select <label> <hint> <var_name> <option1> [option2 ...]
prompt_select() {
  local label="$1"
  local hint="$2"
  local var="$3"
  shift 3
  local options=("$@")
  echo -e "  ${BOLD}${label}${RESET}"
  [[ -n "$hint" ]] && echo -e "  ${DIM}${hint}${RESET}"
  echo ""
  for i in "${!options[@]}"; do
    local current_val
    current_val=$(eval echo "\$$var")
    if [[ "${options[$i]}" == "$current_val" ]]; then
      echo -e "    ${CYAN}$((i+1)))${RESET} ${options[$i]} ${GREEN}← current${RESET}"
    else
      echo -e "    ${DIM}$((i+1)))${RESET} ${options[$i]}"
    fi
  done
  echo ""
  echo -ne "  Choice [1-${#options[@]}]: "
  read -r sel
  if [[ "$sel" =~ ^[0-9]+$ ]] && (( sel >= 1 && sel <= ${#options[@]} )); then
    eval "$var=\"${options[$((sel-1))]}\""
    ok "Set to: ${options[$((sel-1))]}"
  else
    info "Keeping: $(eval echo \$$var)"
  fi
}

# ── Disk settings menu ────────────────────────────────────────────
do_disk_settings() {
  while true; do
    local disk
    disk="$(disk_path)"
    clear
    echo -e "${BOLD}${CYAN}"
    echo "  ╔══════════════════════════════════════╗"
    echo "  ║         Virtual Disk Settings        ║"
    echo "  ╚══════════════════════════════════════╝"
    echo -e "${RESET}"

    if disk_exists; then
      local actual_size
      actual_size=$(qemu-img info "$disk" 2>/dev/null \
        | grep "virtual size" | awk '{print $3, $4}' || echo "unknown")
      echo -e "  ${YELLOW}⚠  Disk already exists — changes apply only after deleting and recreating it.${RESET}"
      echo -e "     ${DIM}Path: $disk${RESET}"
      echo -e "     ${DIM}Size: $actual_size${RESET}"
      echo ""
    fi

    echo -e "  Current settings:"
    echo -e "    Size      : $(val "$DISK_SIZE")"
    echo -e "    Format    : $(val "$DISK_FORMAT")"
    echo -e "    Directory : ${DIM}$VM_DIR${RESET}"
    echo -e "    Full path : ${DIM}$disk${RESET}"
    echo ""
    echo -e "  ${CYAN}1)${RESET} Change size"
    echo -e "  ${CYAN}2)${RESET} Change format"
    echo -e "  ${CYAN}3)${RESET} Change directory"
    echo ""
    echo -e "  ${CYAN}b)${RESET} Back"
    echo ""
    echo -ne "  ${BOLD}Choose an option: ${RESET}"
    read -r choice
    echo ""

    case "$choice" in
      1)
        local old="$DISK_SIZE"
        prompt_input \
          "Disk size" \
          "Examples: 4G · 8G · 16G · 32G. Minimum recommended: 4G." \
          "$DISK_SIZE" "DISK_SIZE"
        if [[ ! "$DISK_SIZE" =~ ^[0-9]+[GgMm]$ ]]; then
          err "Invalid format '$DISK_SIZE' — must be e.g. 8G or 512M. Reverting."
          DISK_SIZE="$old"
        else
          ok "Disk size set to $DISK_SIZE"
          save_config
        fi
        ;;
      2)
        prompt_select \
          "Disk format" \
          "qcow2 — sparse file, supports snapshots (recommended). raw — full allocation, faster I/O." \
          "DISK_FORMAT" "qcow2" "raw"
        save_config
        ;;
      3)
        local old_dir="$VM_DIR"
        prompt_input \
          "VM directory" \
          "Directory where disk, ISO and config are stored." \
          "$VM_DIR" "VM_DIR"
        VM_DIR="${VM_DIR%/}"   # strip trailing slash
        ISO_PATH="$VM_DIR/$ISO_FILENAME"
        if [[ "$VM_DIR" != "$old_dir" ]]; then
          mkdir -p "$VM_DIR"
          ok "VM directory set to $VM_DIR"
          save_config
        fi
        ;;
      b|B) return ;;
      *) err "Invalid option: $choice" ;;
    esac

    echo ""
    echo -ne "  ${DIM}Press Enter to continue...${RESET}"
    read -r
  done
}

# ── VM settings menu ──────────────────────────────────────────────
do_vm_settings() {
  while true; do
    clear
    echo -e "${BOLD}${CYAN}"
    echo "  ╔══════════════════════════════════════╗"
    echo "  ║            VM Settings               ║"
    echo "  ╚══════════════════════════════════════╝"
echo -e "${RESET}"
    echo -e "  Current settings:"
    echo -e "    RAM      : $(val "${VM_RAM} MB")"
    echo -e "    CPUs     : $(val "$VM_CPUS")"
    echo -e "    SSH port : $(val "$SSH_PORT")"
    echo -e "    Firmware : $(val "$FIRMWARE")"
    echo ""
    echo -e "  ${CYAN}1)${RESET} Change RAM"
    echo -e "  ${CYAN}2)${RESET} Change CPU count"
    echo -e "  ${CYAN}3)${RESET} Change SSH port"
    echo -e "  ${CYAN}4)${RESET} Change firmware"
    echo ""
    echo -e "  ${CYAN}b)${RESET} Back"
    echo ""
    echo -ne "  ${BOLD}Choose an option: ${RESET}"
    read -r choice
    echo ""

    case "$choice" in
      1)
        local old="$VM_RAM"
        prompt_input \
          "RAM (MB)" \
          "Recommended: 1024 (1GB) · 2048 (2GB) · 4096 (4GB). Don't exceed half your device's total RAM." \
          "$VM_RAM" "VM_RAM"
        if [[ ! "$VM_RAM" =~ ^[0-9]+$ ]] || (( VM_RAM < 256 )); then
          err "Invalid value — must be a number ≥ 256. Reverting."
          VM_RAM="$old"
        else
          ok "RAM set to ${VM_RAM}MB"
          save_config
        fi
        ;;
      2)
        local old="$VM_CPUS"
        prompt_input \
          "CPU count" \
          "Recommended: 1–4. Don't exceed your device's physical core count." \
          "$VM_CPUS" "VM_CPUS"
        if [[ ! "$VM_CPUS" =~ ^[0-9]+$ ]] || (( VM_CPUS < 1 )); then
          err "Invalid value — must be a positive integer. Reverting."
          VM_CPUS="$old"
        else
          ok "CPUs set to $VM_CPUS"
          save_config
        fi
        ;;
      3)
        local old="$SSH_PORT"
        prompt_input \
          "SSH port" \
          "Must be an unused port in range 1024–65535. Default: 2222." \
          "$SSH_PORT" "SSH_PORT"
        if [[ ! "$SSH_PORT" =~ ^[0-9]+$ ]] || (( SSH_PORT < 1024 || SSH_PORT > 65535 )); then
          err "Invalid port — must be 1024–65535. Reverting."
          SSH_PORT="$old"
        else
          ok "SSH port set to $SSH_PORT"
          save_config
        fi
        ;;
      4)
        prompt_select \
          "Firmware" \
          "bios — SeaBIOS, most reliable for Alpine (recommended). uefi — OVMF/EDK2, with writable varstore." \
          "FIRMWARE" "bios" "uefi"
        save_config
        ;;
      b|B) return ;;
      *) err "Invalid option: $choice" ;;
    esac

    echo ""
    echo -ne "  ${DIM}Press Enter to continue...${RESET}"
    read -r
  done
}

# ── Actions ───────────────────────────────────────────────────────
do_install_qemu() {
  step "Installing QEMU"
  if qemu_installed; then
    skip "qemu-system-x86_64 already installed"
  else
    pkg update -y
    pkg install -y qemu-system-x86_64-headless qemu-utils wget
    ok "QEMU installed"
  fi
}

do_download_iso() {
  step "Downloading ISO"
  mkdir -p "$VM_DIR"
  if iso_exists; then
    skip "ISO already downloaded ($ISO_FILENAME)"
  else
    wget -O "$ISO_PATH" "$ISO_URL"
    ok "ISO downloaded"
  fi
}

do_create_disk() {
  step "Creating virtual disk"
  local disk
  disk="$(disk_path)"
  mkdir -p "$VM_DIR"
  if disk_exists; then
    skip "Virtual disk already exists ($disk)"
  else
    qemu-img create -f "$DISK_FORMAT" "$disk" "$DISK_SIZE"
    ok "Virtual disk created (${DISK_SIZE}, ${DISK_FORMAT})"
  fi
}

do_full_install() {
  do_install_qemu
  do_download_iso
  do_create_disk
  echo ""
  ok "All setup steps complete — choose option 5 to boot the installer."
}

# ── Boot helpers ──────────────────────────────────────────────────
ensure_efi_vars() {
  if [[ "$FIRMWARE" == "uefi" ]]; then
    if [[ ! -f "$EFI_CODE" ]]; then
      err "EFI firmware not found: $EFI_CODE"
      return 1
    fi
    if [[ ! -f "$EFI_VARS" ]]; then
      mkdir -p "$(dirname "$EFI_VARS")"
      cp "$EFI_CODE" "$EFI_VARS"
      ok "Created UEFI variable store: $EFI_VARS"
    fi
  fi
}

# build_qemu_cmd <disk> <cdrom|''> <boot_order>
build_qemu_cmd() {
  local disk="$1" cdrom="$2" boot="${3:-c}"
  local qemu=(qemu-system-x86_64 -machine q35 -m "$VM_RAM" -smp cpus="$VM_CPUS" -cpu qemu64)
  if [[ "$FIRMWARE" == "uefi" ]]; then
    ensure_efi_vars || return 1
    qemu+=(-drive if=pflash,format=raw,read-only=on,file="$EFI_CODE")
    qemu+=(-drive if=pflash,format=raw,file="$EFI_VARS")
  else
    qemu+=(-boot order="$boot")
  fi
  qemu+=(-drive file="$disk",if=virtio)
  if [[ -n "$cdrom" ]]; then
    qemu+=(-cdrom "$cdrom")
  fi
  qemu+=(-netdev user,id=n1,hostfwd=tcp::"$SSH_PORT"-:22)
  qemu+=(-device virtio-net,netdev=n1)
  qemu+=(-nographic)
  "${qemu[@]}"
}

do_boot_installer() {
  step "Booting OS installer"
  local disk
  disk="$(disk_path)"
  if ! qemu_installed; then err "QEMU not installed. Run option 1 or 2 first."; return; fi
  if ! disk_exists;    then err "No virtual disk found. Run option 1 or 4 first."; return; fi
  if ! iso_exists;     then err "ISO not found. Run option 1 or 3 first."; return; fi

  echo ""
  info "Log in as root (no password), then install Alpine:"
  info "  setup-alpine            (interactive), or"
  info "  ERASE_DISKS=/dev/vda setup-alpine -f /path/to/answerfile"
  info "Disk → vda  |  Use disk → sys  |  Erase → y     (vda = the virtio disk)"
  info "After the install finishes: poweroff, then use option 6 to boot normally."
  if ! disk_has_os; then
    info ""
    info "Note: your disk still has no OS — this run is what installs it."
  fi
  echo -e "\n  ${YELLOW}Ctrl+A then X to exit QEMU${RESET}\n"

  build_qemu_cmd "$disk" "$ISO_PATH" "dc"
}

do_boot_vm() {
  step "Booting VM"
  local disk
  disk="$(disk_path)"
  if ! qemu_installed; then err "QEMU not installed. Run option 1 or 2 first."; return; fi
  if ! disk_exists;    then err "No virtual disk found. Run option 1 or 4 first."; return; fi

  if ! disk_has_os; then
    echo ""
    err "Disk appears empty — no OS installed yet."
    info "If you haven't installed Alpine yet, boot the installer (option 5) first."
    echo -ne "  ${YELLOW}Boot anyway? [y/N]: ${RESET}"
    read -r confirm
    if [[ "${confirm,,}" != "y" ]]; then
      info "Cancelled"
      return
    fi
  fi

  echo -e "\n  ${YELLOW}Ctrl+A then X to exit QEMU${RESET}\n"

  build_qemu_cmd "$disk" "" "c"
}

do_ssh() {
  step "SSH into VM"
  if ! command -v ssh &>/dev/null; then
    pkg install -y openssh
  fi
  info "Connecting to localhost:${SSH_PORT} as root..."
  info "Make sure the VM is running (option 6) in another session."
  echo ""
  ssh -p "${SSH_PORT}" \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    root@localhost
}

do_delete_iso() {
  step "Deleting ISO"
  if ! iso_exists; then
    skip "ISO not found, nothing to delete"
  else
    echo -ne "  ${YELLOW}Delete $ISO_PATH? [y/N]: ${RESET}"
    read -r confirm
    if [[ "${confirm,,}" == "y" ]]; then
      rm "$ISO_PATH"
      ok "ISO deleted"
    else
      info "Cancelled"
    fi
  fi
}

do_delete_disk() {
  step "Deleting VM disk"
  local disk
  disk="$(disk_path)"
  if ! disk_exists; then
    skip "No disk found, nothing to delete"
  else
    echo -e "  ${RED}${BOLD}WARNING: This permanently destroys your VM and all data inside it.${RESET}"
    echo -ne "  ${YELLOW}Type DELETE to confirm: ${RESET}"
    read -r confirm
    if [[ "$confirm" == "DELETE" ]]; then
      rm "$disk"
      ok "VM disk deleted"
    else
      info "Cancelled"
    fi
  fi
}

# ── Main menu ─────────────────────────────────────────────────────
show_menu() {
  clear
  echo -e "${BOLD}${CYAN}"
  echo "  ╔══════════════════════════════════════╗"
  echo "  ║     Alpine Linux VM — Termux Setup   ║"
  echo "  ╚══════════════════════════════════════╝"
  echo -e "${RESET}"

  echo -e "  Status:"
  echo -e "    $(status_icon qemu_installed) QEMU installed"
  echo -e "    $(status_icon iso_exists)    ISO downloaded"
  echo -e "    $(status_icon disk_exists)   Virtual disk created"
  echo -e "    $(status_icon disk_has_os)   OS installed"
  echo ""
  echo -e "  ${DIM}Firmware: $FIRMWARE · Disk: $DISK_SIZE ${DISK_FORMAT} · RAM: ${VM_RAM}MB · CPUs: ${VM_CPUS} · SSH: :${SSH_PORT}${RESET}"
  echo ""
  echo -e "  ${BOLD}Setup${RESET}"
  echo -e "    ${CYAN}1)${RESET} Full install        ${DIM}(runs all setup steps)${RESET}"
  echo -e "    ${CYAN}2)${RESET} Install QEMU"
  echo -e "    ${CYAN}3)${RESET} Download ISO"
  echo -e "    ${CYAN}4)${RESET} Create virtual disk"
  echo ""
  echo -e "  ${BOLD}VM${RESET}"
  echo -e "    ${CYAN}5)${RESET} Boot installer      ${DIM}(first run — installs Alpine)${RESET}"
  echo -e "    ${CYAN}6)${RESET} Boot VM             ${DIM}(normal start, no ISO)${RESET}"
  echo -e "    ${CYAN}7)${RESET} SSH into VM         ${DIM}(VM must already be running)${RESET}"
  echo ""
  echo -e "  ${BOLD}Settings${RESET}"
  echo -e "    ${CYAN}8)${RESET} Virtual disk settings ${DIM}(size, format, directory)${RESET}"
  echo -e "    ${CYAN}9)${RESET} VM settings           ${DIM}(RAM, CPUs, SSH port, firmware)${RESET}"
  echo ""
  echo -e "  ${BOLD}Maintenance${RESET}"
  echo -e "    ${CYAN}d)${RESET} Delete ISO          ${DIM}(free up space after install)${RESET}"
  echo -e "    ${CYAN}x)${RESET} Delete VM disk      ${DIM}(${RED}destructive — wipes everything${RESET}${DIM})${RESET}"
  echo ""
  echo -e "    ${CYAN}q)${RESET} Quit"
  echo ""
  echo -ne "  ${BOLD}Choose an option: ${RESET}"
}

while true; do
  show_menu
  read -r choice
  echo ""
  case "$choice" in
    1) do_full_install ;;
    2) do_install_qemu ;;
    3) do_download_iso ;;
    4) do_create_disk ;;
    5) do_boot_installer ;;
    6) do_boot_vm ;;
    7) do_ssh ;;
    8) do_disk_settings ;;
    9) do_vm_settings ;;
    d|D) do_delete_iso ;;
    x|X) do_delete_disk ;;
    q|Q) echo -e "${DIM}Bye.${RESET}"; exit 0 ;;
    *) err "Invalid option: $choice" ;;
  esac
  echo ""
  echo -ne "  ${DIM}Press Enter to return to menu...${RESET}"
  read -r
done
