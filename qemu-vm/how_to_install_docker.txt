0. Run:

pkg update -y && pkg upgrade -y
pkg install qemu-utils qemu-common qemu-system-x86_64-headless wget -y

## grab alpine
mkdir alpine && cd alpine
wget http://dl-cdn.alpinelinux.org/alpine/v3.20/releases/x86_64/alpine-virt-3.20.2-x86_64.iso

## make alpine qcow2
qemu-img create -f qcow2 alpine.img 5G

## boot alpine.iso with alpine.img attached
qemu-system-x86_64 -machine q35 -m 1024 -smp cpus=2 -cpu qemu64 -drive if=pflash,format=raw,read-only=on,file=$PREFIX/share/qemu/edk2-x86_64-code.fd -netdev user,id=n1,dns=8.8.8.8,hostfwd=tcp::2222-:22 -device virtio-net,netdev=n1 -cdrom alpine-virt-3.20.2-x86_64.iso -nographic alpine.img

1. login as root (no password)

ERASE_DISKS=/dev/vda setup-alpine -f answerfile

2. Run:

setup-interfaces

Select:
[eth0]
[dhcp]
[no]

3. Run:

ifup eth0

4. Run:

vi answerfile

[i]
Paste;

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

Then press:
[esc], [:wq]

5. Patch setup-disk to enable serial console output on boot:

sed -i -E 's/(local kernel_opts)=.*/\1="console=ttyS0"/' /sbin/setup-disk

6. Run installation to disk:

setup-alpine -f answerfile

# To suppress the interactive "erase disk?" prompt, run as:

ERASE_DISKS=/dev/vda setup-alpine -f answerfile

7. after installation run:

poweroff

8.Boot again without CDROM to ensure success

qemu-system-x86_64 -machine q35 -m 1024 -smp cpus=2 -cpu qemu64 -drive if=pflash,format=raw,read-only=on,file=$PREFIX/share/qemu/edk2-x86_64-code.fd -netdev user,id=n1,dns=8.8.8.8,hostfwd=tcp::2222-:22 -device virtio-net,netdev=n1 -nographic alpine.img

poweroff

9. create run_qemu.sh & boot alpine

echo -e "#!/bin/bash\nqemu-system-x86_64 -machine q35 -m 1024 -smp cpus=2 -cpu qemu64 -drive if=pflash,format=raw,read-only=on,file=$PREFIX/share/qemu/edk2-x86_64-code.fd -netdev user,id=n1,dns=8.8.8.8,hostfwd=tcp::2222-:22 -device virtio-net,netdev=n1 -nographic alpine.img" > ./run_qemu.sh
chmod +x ./run_qemu.sh
./run_qemu.sh

10. Update system and install docker in alpine:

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

cat > /etc/apk/repositories << EOF
https://dl-cdn.alpinelinux.org/alpine/v3.19/main
https://dl-cdn.alpinelinux.org/alpine/v3.19/community
EOF

apk update && apk add docker docker-compose bash git

11. Start docker:

service docker start

12. Enable docker on boot:

rc-update add docker

13. Check docker install successfully or not:

docker run hello-world
