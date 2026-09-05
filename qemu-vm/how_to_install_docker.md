# Alpine Linux in QEMU (Termux) with Docker

Boots Alpine Linux under QEMU on Termux, installs it to a virtual disk, and sets up Docker inside.

## 0. Install dependencies and fetch Alpine

```bash
pkg update -y && pkg upgrade -y
pkg install qemu-utils qemu-common qemu-system-x86_64-headless wget -y

mkdir alpine && cd alpine
wget http://dl-cdn.alpinelinux.org/alpine/v3.20/releases/x86_64/alpine-virt-3.20.2-x86_64.iso

# create the virtual disk
qemu-img create -f qcow2 alpine.img 5G
```

## 1. Boot the installer ISO

```bash
qemu-system-x86_64 \
  -machine q35 -m 1024 -smp cpus=2 -cpu qemu64 \
  -drive if=pflash,format=raw,read-only=on,file=$PREFIX/share/qemu/edk2-x86_64-code.fd \
  -netdev user,id=n1,dns=8.8.8.8,hostfwd=tcp::2222-:22,hostfwd=tcp::8080-:8080,hostfwd=tcp::3000-:3000 \
  -device virtio-net,netdev=n1 \
  -cdrom alpine-virt-3.20.2-x86_64.iso \
  -nographic alpine.img
```

Log in as `root` (no password).

## 2. Bring up networking for the installer

```bash
setup-interfaces
```

Answer the prompts:

```
[eth0]
[dhcp]
[no]
```

Then:

```bash
ifup eth0
```

## 3. Write the answerfile

```bash
vi answerfile
```

Press `i` to enter insert mode, paste:

```
KEYMAPOPTS=none
HOSTNAMEOPTS="localhost"
DEVDOPTS=mdev
INTERFACESOPTS="auto lo
iface lo inet loopback
auto eth0
iface eth0 inet dhcp
	hostname localhost
"
DNSOPTS=none
TIMEZONEOPTS="-z America/Los_Angeles"
PROXYOPTS=none
APKREPOSOPTS="-1"
USEROPTS="-a -u -f admin admin"
#USERSSHKEY=none
SSHDOPTS=openssh
NTPOPTS=chrony
DISKOPTS="-m sys /dev/vda"
LBUOPTS=none
APKCACHEOPTS=none
```

Save and exit: `Esc`, then `:wq`.

## 4. Patch the installer for serial console output

```bash
sed -i -E 's/(local kernel_opts)=.*/\1="console=ttyS0"/' /sbin/setup-disk
```

## 5. Run the installation

```bash
ERASE_DISKS=/dev/vda setup-alpine -f answerfile
```

(`ERASE_DISKS` suppresses the interactive "erase disk?" confirmation.)

## 6. Power off after install

```bash
poweroff
```

## 7. Boot from disk (no CDROM) to verify

```bash
qemu-system-x86_64 \
  -machine q35 -m 1024 -smp cpus=2 -cpu qemu64 \
  -drive if=pflash,format=raw,read-only=on,file=$PREFIX/share/qemu/edk2-x86_64-code.fd \
  -netdev user,id=n1,dns=8.8.8.8,hostfwd=tcp::2222-:22,hostfwd=tcp::8080-:8080,hostfwd=tcp::3000-:3000 \
  -device virtio-net,netdev=n1 \
  -nographic alpine.img
```

```bash
poweroff
```

## 8. Create a launch script

```bash
cat > ./run_qemu.sh <<EOF
#!/bin/bash
qemu-system-x86_64 -machine q35 -m 1024 -smp cpus=2 -cpu qemu64 \\
  -drive if=pflash,format=raw,read-only=on,file=$PREFIX/share/qemu/edk2-x86_64-code.fd \\
  -netdev user,id=n1,dns=8.8.8.8,hostfwd=tcp::2222-:22,hostfwd=tcp::8080-:8080,hostfwd=tcp::3000-:3000 \\
  -device virtio-net,netdev=n1 \\
  -nographic alpine.img
EOF
chmod +x ./run_qemu.sh
./run_qemu.sh
```

> Note: `$PREFIX` is expanded by Termux's shell when the heredoc runs, so this bakes in the *current* Termux prefix path as a literal string in the script — that's fine as long as you don't move the install.

## 9. Inside Alpine: networking + repos

```bash
echo "nameserver 8.8.8.8" > /etc/resolv.conf
echo "nameserver 8.8.4.4" >> /etc/resolv.conf

ip link set eth0 up
udhcpc -i eth0

cat > /etc/network/interfaces <<'EOF'
auto lo
iface lo inet loopback
auto eth0
iface eth0 inet dhcp
EOF

cat > /etc/apk/repositories <<'EOF'
https://dl-cdn.alpinelinux.org/alpine/v3.19/main
https://dl-cdn.alpinelinux.org/alpine/v3.19/community
EOF
```

## 10. Install Docker

```bash
apk update && apk add docker docker-compose bash git sudo
```

```bash
su -
addgroup admin wheel

visudo
## in the editor uncomment:
## %wheel ALL=(ALL:ALL) ALL

addgroup admin docker

```

## 11. Start and enable Docker

```bash
service docker start
rc-update add docker default
```

## 12. Verify

```bash
docker run hello-world
```