#!/bin/sh

# Set DNS at Android system level
setprop net.dns1 8.8.8.8
setprop net.dns2 1.1.1.1

# Launch Termux if not already running
PID=$(ps -e | grep com.termux | grep -v grep | awk '{print $2}' | head -1)
if [ -z "$PID" ]; then
  echo "[*] Termux not running, launching..."
  am start -n com.termux/.HomeActivity
  echo "[*] Waiting for Termux to start..."
  for i in $(seq 1 15); do
    sleep 1
    PID=$(ps -e | grep com.termux | grep -v grep | awk '{print $2}' | head -1)
    [ -n "$PID" ] && break
    echo "[*] Still waiting... ($i)"
  done
fi

if [ -z "$PID" ]; then
  echo "[!] Failed to get Termux PID, aborting."
  exit 1
fi

echo "[*] Termux PID: $PID"

# Auto-detect Termux user
TERMUX_USER=$(ps -e | grep com.termux | grep -v grep | awk '{print $1}' | head -1)
echo "[*] Termux user: $TERMUX_USER"

# Pre-resolve all termux mirrors into hosts file using nslookup (which works)
resolve_to_hosts() {
  IP=$(/data/data/com.termux/files/usr/bin/nslookup $1 8.8.8.8 | grep 'Address:' | tail -1 | awk '{print $2}')
  if [ -n "$IP" ]; then
    sed -i "/$1/d" /etc/hosts
    echo "$IP $1" >> /etc/hosts
    echo "[*] Resolved $1 -> $IP"
  else
    echo "[!] Failed to resolve $1"
  fi
}

resolve_to_hosts packages.termux.dev
resolve_to_hosts plug-mirror.rcac.purdue.edu
resolve_to_hosts mirrors.utermux.dev
resolve_to_hosts mirror.fcix.net
resolve_to_hosts mirror.quantum5.ca
resolve_to_hosts mirror.csclub.uwaterloo.ca
resolve_to_hosts mirror.mwt.me
resolve_to_hosts mirror.vern.cc
resolve_to_hosts termux.danyael.xyz
resolve_to_hosts dl.kcubeterm.com
resolve_to_hosts gnlug.org
resolve_to_hosts github.com
resolve_to_hosts codeberg.org

nsenter -t $PID -n -- \
  su $TERMUX_USER -c "PREFIX=/data/data/com.termux/files/usr \
  HOME=/data/data/com.termux/files/home \
  PATH=/data/data/com.termux/files/usr/bin \
  /data/data/com.termux/files/usr/bin/bash --login"
