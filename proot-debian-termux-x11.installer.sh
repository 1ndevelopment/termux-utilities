#!/system/bin/sh

#
# Script Name: Proot Debian Termux Installer
# Author: Jacy Kincade (1ndevelopment@protonmail.com)
#
# License: GPL
#
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
# GNU General Public License for more details.
# You should have received a copy of the GNU General Public License
# along with this program. If not, see https://www.gnu.org/licenses/.
#

export PREFIX="/data/data/com.termux/files/usr"
export PROOT="$PREFIX/var/lib/proot-distro/installed-rootfs/debian"

init() { ## Initalization wrapper function

  deps_() { ## Install proot-distro & dependencies for termux
    pkg install -y x11-repo tur-repo && pkg update && pkg upgrade -y && termux-setup-storage
    pkg install -y dbus proot proot-distro pulseaudio virglrenderer-android \
    pavucontrol-qt mesa-zink virglrenderer-mesa-zink vulkan-loader-android \
    virglrenderer-android glmark2 mesa-zink virglrenderer-mesa-zink xkeyboard-config termux-am cabextract
    pkg install -y termux-x11-nightly
    _main_menu
  }

  install_() { ## Install debian using proot-distro
    pd i "debian" && termux-reload-settings
    ## Set timezone
    echo "$(getprop persist.sys.timezone)" > $PROOT/etc/timezone
    ## Disable snap pkgs (proot does not use systemd)
cat << 'EOF' > $PROOT/etc/apt/preferences.d/nosnap.pref
Package: snapd
Pin: release a=*
Pin-Priority: -10
EOF
    ## Set user-specific runtime files (vars, sockets, etc) directory in debian environment
    echo "XDG_RUNTIME_DIR=\"${TMPDIR}\"" >> "$PROOT/etc/environment"
    echo "GALLIUM_DRIVER=zink" >> "$PROOT/etc/bash.bashrc"
    ## Update and install essential dependencies
cat << 'EOF' > $PROOT/root/update.sh
#!/bin/env bash
[[ "$(id -u)" -ne 0 ]] && { echo -e "\n* run as root."; exit 1; }
apt update -y && apt upgrade -y && apt autoremove -y && apt install -y sudo
apt install -y \
git gcc build-essential cmake terminator dbus-x11 wget \
apt-utils locales-all dialog tzdata libglvnd-dev zenity \
software-properties-common mesa-utils fish lsd aria2 imagemagick \
cmake libx11-dev network-manager xfce4 thunar-archive-plugin
apt update -y && apt upgrade -y && apt autoremove -y
if [[ -d "/lib/gl4es" ]]; then
  echo "gl4es already installed."
else
  git clone https://github.com/RandomCoderOrg/gl4es-port
  cd gl4es-port && mkdir build && cd build
  cmake -S ../ && make install
  echo "LD_LIBRARY_PATH=/lib/gl4es/libGL.so.1" | sudo tee -a /etc/environment > /dev/null
fi
exit 0
EOF
    chmod +x "$PROOT/root/update.sh"
    pd sh "debian" --user "root" --shared-tmp -- env DISPLAY=:1 "/root/update.sh" # --bind /storage/F6F6-5DF3:/external_sdcard --no-sysvipc
    _main_menu
  }

  addusers_() {
    ## Create adduser.sh script
cat << 'EOF' > $PROOT/root/adduser.sh
#!/bin/env bash
[[ "$(id -u)" -ne 0 ]] && { echo -e "\n* run as root."; exit 1; }
enroll() {
  if awk -F":" '{print $1}' /etc/passwd | grep -q "$user"; then
    echo -e "\nUser: $user already exists.\n"
  else
    echo -n "Password: " && read -s pass && echo ""
    groupadd storage && groupadd wheel
    useradd -m -g users -G wheel,audio,video,storage -s /bin/bash "$user"
    printf "%s:%s" "$user" "$pass" | chpasswd
    chmod u+rw /etc/sudoers
    printf "%s ALL=(ALL) ALL\n" "$user" >> /etc/sudoers
    chmod u-w /etc/sudoers
    echo -e "\nUser: $user has been created!\n"
    echo "$user" > /tmp/.active_user
  fi
}
[ -n "$user" ] && { echo "..."; enroll; } || { echo -n "Enter Username: " && read user && enroll; }
exit 0
EOF
    chmod +x "$PROOT/root/adduser.sh"
    pd sh "debian" --user "root" --shared-tmp -- env DISPLAY=:1 "/root/adduser.sh"
    _main_menu
  }

  shortcuts_() { ## create xfce4 launch script
cat << 'EOF' > $PROOT/usr/local/bin/start-xfce-x11
#!/bin/env bash
user=$(cat /root/.active_user)
su - "$user" -c "termux-x11 :1 -xstartup 'dbus-launch --exit-with-session xfce4-session'"
EOF
    chmod +x "$PROOT/usr/local/bin/start-xfce-x11"

    ## Create x11 kill script for debian
cat << 'EOF' > $PROOT/usr/local/bin/kill-x11
#!/bin/env bash
kill $(pgrep -f "termux.x11|termux-x11|proot-distro|virgl_test_server|virglrender") 2>/dev/null
pkill -9 -u $(cat /root/.active_user)
EOF
    chmod +x "$PROOT/usr/local/bin/kill-x11"

    ## Create launcher for termux
cat << 'EOF' > $PREFIX/bin/run-debian-x11
#!/system/bin/sh
export PROOT="/data/data/com.termux/files/usr/var/lib/proot-distro/installed-rootfs/debian"
killdaemons() {
  kill $(pgrep -f "termux.x11|termux-x11|proot-distro|pulseaudio|virgl_test_server|virglrender")
  rm $PROOT/root/.active_user
  exit 0
} 2>/dev/null
trap "killdaemons" INT
## User login prompt
echo -en "\nUsername: " && read i && echo "$i" > $PROOT/root/.active_user
kill $(pgrep -f "termux.x11|termux-x11") 2>/dev/null
## Enable pulseaudio connection
pulseaudio --start --load="module-native-protocol-tcp auth-ip-acl=127.0.0.1 auth-anonymous=1" --exit-idle-time=-1
pacmd load-module module-native-protocol-tcp auth-ip-acl=127.0.0.1 auth-anonymous=1
## Set directory where user-specific runtime files are stored
export XDG_RUNTIME_DIR="${TMPDIR}"
## Start x11 server & virgl gpu server
termux-x11 :1 -ac >/dev/null & sleep 3
MESA_NO_ERROR=1
MESA_GL_VERSION_OVERRIDE=4.3COMPAT
MESA_GLES_VERSION_OVERRIDE=3.2
GALLIUM_DRIVER=zink
ZINK_DESCRIPTORS=lazy
virgl_test_server --use-egl-surfaceless --use-gles &
## Kill x11 daemon on debian
pd sh "debian" --user root --shared-tmp --no-sysvipc -- "/usr/local/bin/kill-x11"
echo -en "\nBooting into Debian...\n\nto exit this session, press ctrl+c from the current shell.\n\n" && sleep 5
## Finally boot into debian
pd sh "debian" --shared-tmp --no-sysvipc -- env DISPLAY=:1 "/usr/local/bin/start-xfce-x11" 2>/dev/null &
am start --user 0 -n com.termux.x11/com.termux.x11.MainActivity > /dev/null 2>&1
## do not exit unless ctrl+c is triggered
## activated by the trapped killdaemons() function
while true; do sleep 1; done
EOF
    chmod +x "$PREFIX/bin/run-debian-x11"
    printf "\nShortcuts created!\n\n"
    _main_menu
  }
  
  goodies_() { ## Extra useful packages
    _floorp() {
      ## Download & Install Floorp Browser (firefox fork)
      cd "$PROOT/usr/local/bin/"
      aria2c https://github.com/Floorp-Projects/Floorp/releases/download/v11.22.0/floorp-11.22.0.linux-aarch64.tar.bz2
      tar -xvf ./floorp-11.22.0.linux-aarch64.tar.bz2 && rm -f ./floorp-11.22.0.linux-aarch64.tar.bz2
      mv ./floorp ./floorp-bin && ln -s ./floorp-bin/floorp-bin ./floorp
      ## Create floorp desktop shorcut
cat << 'EOF' > $PROOT/usr/share/applications/floorp.desktop
[Desktop Entry]
Name=Floorp Browser
GenericName=Web Browser
Comment=Browse the web with Floorp, a privacy-focused browser based on Firefox
Exec=floorp %u
Terminal=false
Type=Application
Icon=floorp
Categories=Network;WebBrowser;
MimeType=text/html;text/xml;application/xhtml+xml;application/xml;application/x-xpinstall;
StartupWMClass=floorp
EOF
      _menu
    }
    _sublime() {
      ## Download & Install Sublime Text
      cd $PROOT/opt
      aria2c https://download.sublimetext.com/sublime_text_build_4113_arm64.tar.xz
      tar -xvf ./sublime_text_build_4113_arm64.tar.xz && rm -fr ./sublime_text_build_4113_arm64.tar.xz
      cp ./sublime_text/sublime_text.desktop $PROOT/usr/share/applications/
      _menu
    }
    _menu() {
      printf "\nAdditional Packages:\n\n\
1] Floorp Web Browser \n\
2] Sublime Text Editor \n\n\
b] Previous Menu \n\n>> " && read -r o && echo ""
      case "$o" in
        1) _floorp ;; 2) _sublime ;; *) _main_menu ;;
      esac
    }
    _menu
  }
  
  _main_menu() {
    printf "\nTermux:X11 Proot Installer Main Menu\n\n\
1] Setup pre-requirements for Termux:X11 \n\
2] Install Debian Distro \n\
3] Add new users to Debian \n\
4] Create launcher shortcuts \n\
5] Install extra goodies \n\
6] Run Debian with Termux:X11 \n\n\
q] Quit \n\n>> " && read -r i && echo ""
    case "$i" in
      1) deps_ ;; 2) install_ ;; 3) addusers_ ;;
      4) shortcuts_ ;; 5) goodies_ ;; 6) $PREFIX/bin/run-debian-x11 ;;
      q) printf "\nBye!\n\n" && exit 0 ;; *) printf "\nInvalid selection\n" ;;
    esac
  }
  
  _main_menu
}
init
