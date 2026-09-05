./qemu-vm.sh 
1) Full install
5) Boot installer

```bash
root

printf "nameserver 8.8.8.8\nnameserver 1.1.1.1\n" > /etc/resolv.conf

ip link set eth0 up
udhcpc -i eth0
ip link set eth0 mtu 1280

cat > /etc/network/interfaces <<'EOF'
auto lo
iface lo inet loopback
auto eth0
iface eth0 inet dhcp
EOF

cat > /etc/apk/repositories <<'EOF'
/media/cdrom/apks
http://mirror.leaseweb.com/alpine/v3.19/main
http://mirror.leaseweb.com/alpine/v3.19/community
EOF

# mount /dev/sr0 /media/cdrom
# setup-apkrepos -f
apk update

vi answerfile
```

Press `i` to enter insert mode, paste:

```bash
KEYMAPOPTS=none
HOSTNAMEOPTS="-n localhost"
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
APKREPOSOPTS="http://mirror.leaseweb.com/alpine/v3.19/main http://mirror.leaseweb.com/alpine/v3.19/community"
USEROPTS="-a -f admin admin"
SSHDOPTS="-c openssh"
NTPOPTS=chrony
DISKOPTS="-m sys /dev/vda"
LBUOPTS=none
APKCACHEOPTS=none
```

Save and exit: `Esc`, then `:wq`.

```bash
export http_proxy="http://192.168.49.1:8282" https_proxy="$http_proxy"
ERASE_DISKS=/dev/vda setup-alpine -f answerfile

## If BAD signature failure @ Disk & install then clear the corrupt package cache and try again.
rm -rf /var/cache/apk/* && apk update
setup-disk -m sys /mnt

## Otherwise after installation:
poweroff -f
```

Press enter and boot into alpine as root user:
6) Boot VM

```bash
addgroup admin wheel

apk add nano sudo

visudo
## in the editor uncomment:
%wheel ALL=(ALL:ALL) ALL


apk add docker docker-compose

addgroup admin docker
service docker start
rc-update add docker default

```

