## termux-utilities

A bunch of useful Android Termux scripts that have been written over the years:
backups, APK tooling, chroots and VMs, X11 desktops, and a small torrent server.

Most scripts are interactive; the managers (chroot, QEMU, web server) are safe
to re-run. Anything that needs root says so explicitly.

- [Requirements](#requirements)
- [Scripts & installers](#scripts--installers)
- [Shells](#shells)
- [Virtualization / chroot / VM](#virtualization--chroot--vm)
- [X11 GUI](#x11-gui)
- [Servers](#servers)

## Requirements

- Termux (F-Droid or GitHub build; the Play Store build is outdated).
- Root via KernelSU/Magisk only for the scripts marked **root**.
- `pkg install curl` where noted; every installer pulls its own remaining packages.

Run scripts from a checkout of this repo, e.g.:

```bash
git clone <this-repo-url> termux-utilities
cd termux-utilities
chmod +x *.sh
```

## Scripts & installers

### [backup-tool](backup-tool_termux.sh)
Backup & restore all Termux packages (`packages.list`) plus `$HOME`.
Writes a restorable archive so a fresh Termux can be brought back quickly.

### [bulk-apk](bulk-apk_termux.installer.sh)
Bulk-install individual & split APKs at once (**root**). Reads local `.env`
configuration (`source .env`), so create it next to the script before running.

### [ollama-llm](ollama-llm_termux.installer.sh)
Clone + serve Ollama and run `deepseek-r1:1.5b`. A minimal starter, not a full
installer - expect to build Ollama from source.

### [apk_decomp](apk_decomp/apk_decomp.sh)
Decompile an APK in Termux via APKTool 2.12.1 + OpenJDK 17 (installed on demand).

```bash
bash apk_decomp/apk_decomp.sh <path_to_apk>
```

### [web-server](web-server.sh)
Manage an nginx static file server on Termux.

```bash
./web-server.sh install|start|stop|restart|status|logs|tunnel|tunnel-stop
```

Config via env vars (all optional):

| Var | Default | Meaning |
| --- | --- | --- |
| `PORT` | `8080` | Listen port |
| `DOCROOT` | `~/public` | Directory to serve |
| `BIND` | `127.0.0.1` | Use `0.0.0.0` to expose on LAN |

Optional `cloudflared` tunnel and a `termux-api` wake-lock keep it reachable
while the screen is off.

## Shells

### [ohmyzsh-shell](ohmyzsh-shell_termux.installer.sh)
Installs zsh + oh-my-zsh + powerlevel10k, plus `lsd`, `fastfetch`,
`termux-style`, `cmatrix`, `speedtest-go` and `zsh-autosuggestions`. Appends
aliases (`ls`, `speedtest`, `biggest`, `matrix`) to `~/.zshrc`.

### [tsh-termux-waydroid-shell](tsh_termux-waydroid-shell.sh)
Enter Termux from a Waydroid/host root shell: sets Android DNS, launches Termux
if needed, pre-resolves Termux mirrors/GitHub into `/etc/hosts`, then
`nsenter + su` into Termux as a bash login shell. Meant to be run as root from
the host/Waydroid side.

## Virtualization / chroot / VM

### [chroot-manager](chroot/chroot-manager.sh) - real chroot (**root**)
Interactive manager for real (not proot) chroot instances on a rooted device.
Requires `su` and `curl`. Instances live in `/data/local/chroots` by default;
override with `CHROOT_BASE`.

```bash
bash chroot/chroot-manager.sh
```

Menu actions: create, enter shell, run a command, mount/unmount, show info,
delete, and clear the rootfs cache. On create you pick a source:

1. Ubuntu base (arm64)
2. Debian bookworm (arm64, LXC rootfs)
3. Alpine minirootfs (arm64)
4. Custom tarball path or URL

Downloads are cached in `$CHROOT_BASE/.rootfs-cache`, so instances can be
created offline after the first fetch. Rootfs URLs are resolved from the
upstream release indexes at download time (Ubuntu base, Alpine
`latest-stable`, and the LXC arm64 image index), which avoids stale/404 links.
Extraction preserves numeric ownership, and `/etc/resolv.conf` + `/etc/hosts`
are written fresh. DNS is taken from the active Android network (via
`dumpsys connectivity`) rather than hardcoded public resolvers, and is verified
inside the chroot on every mount; if the device rewrites or blocks direct
UDP/53, the scripts fall back to TCP-only DNS (`options use-vc`).

Android mounts `/data` with `nosuid`, which normally breaks setuid `sudo`
inside the chroot. While an instance is mounted, the scripts bind a tmpfs copy
over `usr/bin/sudo`, so `sudo` still elevates (`su` and `passwd` remain
unusable from an unprivileged login).

The chroot binds the host's `devpts` rather than mounting a fresh one, so the
terminal's pty nodes are visible and `/dev/tty` works inside. Interactive
shells are also started on a real pty (`util-linux`'s `script`), because
Magisk/KernelSU `su` does not attach a controlling terminal. Together this
lets `sudo` prompt for a password inside the chroot, e.g. `sudo su` from an
`admin` user. If `script` is missing, install it with
`pkg install util-linux`. If an instance was mounted by an older version and
`sudo` still reports "a terminal is required", unmount it once and enter
again.

Entering a shell or running a command uses a private mount namespace
(`unshare -m`), so every session gets its own `/dev`, `/proc`, `/sys` and sudo
shim. Concurrent shells cannot stack mounts or tear each other down when one
exits, and nothing is left mounted afterwards. The explicit **Mount** action
still makes mounts visible to the whole device until you unmount them.

### [shell](chroot/shell.sh) — quick enter (**root**)
One-shot entry into an instance created above, without the menu.

```bash
bash chroot/shell.sh [name]        # default: $CHROOT_NAME, then "ubuntu"
CHROOT_BASE=/data/local/chroots bash chroot/shell.sh debian
```

Uses the same private mount namespace as the manager: mounts `dev`, `proc`,
`sys` and `dev/pts` for this shell only, runs the instance's bash (falling
back to sh), and discards the mounts automatically on exit/Ctrl-C. Safe to run
alongside other shells and alongside the manager. If the device's kernel
cannot create mount namespaces, mounts are left in place for the manager to
unmount. `CHROOT_BASE` must match the manager.

### [qemu-vm](qemu-vm/qemu-vm.sh)
Interactive multi-OS QEMU manager for Termux. Guests are x86_64 and run under
QEMU TCG (Android has no KVM), with one disk, ISO and firmware/console state
per OS.

| Guest | Installer | Default console |
| --- | --- | --- |
| Alpine Linux | `setup-alpine` | serial |
| Debian (netinst) | Debian installer | curses |
| Ubuntu Server LTS | subiquity | curses |
| Arch Linux | `archinstall` | curses |
| Fedora Server | Anaconda | curses |
| Rocky Linux | Anaconda | curses |
| Custom ISO | your ISO | vnc (5906) |

Non-Alpine guests default to curses (VGA text in the terminal). The script
extracts each ISO's kernel/initrd and boots it on a text console (nomodeset
VGA for curses, console=ttyS0 for serial), so no VNC viewer is needed. Serial
is also supported for every installer. Custom ISOs default to VNC because the
script does not know where their kernel lives. VNC runs on loopback, one port
per guest (5901-5906; the menu shows the address); connect any VNC viewer app
on this device. VNC binds only to `127.0.0.1` because it has no password.
`Ctrl+C` in the Termux session stops the VM. To use serial or curses on an
installed guest, configure a text console inside that guest first.

The menu does full install, QEMU install, ISO download, qcow2/raw disk create,
boot installer / boot VM, SSH, stop VM, OS and disk/VM settings, and delete
ISO/disk. ISOs are resolved from the upstream release index at download time
(latest Alpine, current Debian, newest Ubuntu LTS point release, current Arch /
Fedora / Rocky), verified against the upstream SHA256 list, and resumed if a
download is interrupted.

Forwarded ports bind to `127.0.0.1` by default; switch to `0.0.0.0` in VM
settings to expose them on the LAN. Global settings persist in
`~/.abe-vm.conf`; firmware, console and SSH user persist per guest in
`<VM_DIR>/.<distro>.vm.conf`.

```bash
./qemu-vm.sh              # interactive manager
./qemu-vm.sh --list-os    # supported guests and installer notes
./qemu-vm.sh --self-test  # internal validation checks
```

See also: [answerfile](qemu-vm/answerfile),
[how_to_install_docker.md](qemu-vm/how_to_install_docker.md),
[notes.md](qemu-vm/notes.md).

## X11 GUI

### [proot-debian-termux-x11](proot-debian-termux-x11.installer.sh)
Snapdragon/Adreno GPU-accelerated XFCE4 proot-Debian manager for Termux:X11,
with virgl/zink and Vulkan freedreno. Menu-driven:

1. Install Termux dependencies
2. Install Debian container (GPU support)
3. Install extra goodies
4. Add / configure user
5. Create launcher scripts
6. Run XFCE4 desktop
7. Uninstall Debian

### [xfce4-termux-x11](xfce4-termux-x11.installer.sh)
Installs XFCE4 + Termux:X11-nightly + mesa-zink/virgl + Nerd Fonts (0xProto),
and enables `allow-external-apps` in `~/.termux/termux.properties`. Offers VLC
during install.

### [scrcpy-termux-x11](scrcpy-termux-x11.installer.sh)
Installs `termux-x11` + `scrcpy` and mirrors the Android screen with
`--no-audio`.

## Servers

### [hypo-torrent-server](hypo-torrent-server/README.md)
`hypo` - a minimal BitTorrent server with a web GUI, written in pure Python
stdlib (3.9+, no `pip install`, nothing to compile for aarch64). Handles
`.torrent` files, magnet links, HTTP/UDP trackers and DHT, with rarest-first
downloading, SHA1 verification, resume, seeding and a single-file web UI.

```bash
pkg install python
python3 hypo-torrent-server/app.py \
  --port 8080 \
  --download-dir ~/storage/downloads/hypo \
  --state-dir ~/.hypo
# open http://localhost:8080/
```

REST API and all options are documented in the
[server README](hypo-torrent-server/README.md).
