#
# Script Name: XFCE4 Termux:x11 Installer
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

installdeps() {
yes | pkg upgrade
echo "allow-external-apps = true" >> ~/.termux/termux.properties && termux-reload-settings
pkg install x11-repo tur-repo && pkg install termux-x11-nightly xwayland
pkg install xfce4
echo -n "\nInstall VLC?\n[y/n]: " && read i
[ "$i" = y ] && { pkg install vlc-qt -y ; }
pkg install mesa-zink virglrenderer-mesa-zink vulkan-loader-android virglrenderer-android glmark2

rm -r $PREFIX/share/fonts/0xProto
wget https://github.com/ryanoasis/nerd-fonts/releases/download/v3.2.1/0xProto.zip -P $PREFIX/share/fonts && unzip $PREFIX/share/fonts/0xProto.zip -d $PREFIX/share/fonts/0xProto/ && rm $PREFIX/share/fonts/0xProto.zip
}

placexec() {

rm $PREFIX/bin/start-xfce-x11

cat << 'EOF' > $PREFIX/bin/start-xfce-x11
echo ""
echo "Be sure to logout of xfce in x11 before ending this command"
am start --user 0 -n com.termux.x11/com.termux.x11.MainActivity > /dev/null 2>&1
(MESA_NO_ERROR=1 MESA_GL_VERSION_OVERRIDE=4.3COMPAT MESA_GLES_VERSION_OVERRIDE=3.2 GALLIUM_DRIVER=zink ZINK_DESCRIPTORS=lazy virgl_test_server_android --use-egl-surfaceless --use-gles & termux-x11 :1 -xstartup "dbus-launch --exit-with-session xfce4-session")
virgl_server_pid=$(ps | grep virglrenderer-android | awk '{ print $1 }')
wait
kill $virgl_server_pid
EOF

chmod +x $PREFIX/bin/start-xfce-x11

endprompt
}

run() {
start-termux-x11
}

endprompt() {
echo ""
echo "To start Termux in Desktop Mode simply run the command:"
echo ""
echo "start-xfce-x11"
echo ""
}

uninstalldeps() {
echo ""
echo "Removing XFCE4 and related packages..."
pkg remove xfce4 -y
pkg remove termux-x11-nightly xwayland -y
pkg remove x11-repo tur-repo -y
pkg remove mesa-zink virglrenderer-mesa-zink vulkan-loader-android virglrenderer-android glmark2 -y
echo -n "\nRemove VLC? (if installed) [y/n]: " && read u
[ "$u" = y ] && { pkg remove vlc-qt -y ; }
pkg autoremove -y
rm -rf $PREFIX/share/fonts/0xProto
}

uninstallexec() {
rm -f $PREFIX/bin/start-xfce-x11
echo ""
echo "Uninstall complete."
echo "All XFCE4 Termux:x11 components have been removed."
}

prompt() {
echo ""
echo "TERMUX X11 XFCE INSTALLER"
echo ""
}

prompt
echo -n "Install or Uninstall? [i/u]: " && read choice
case "$choice" in
i)
  installdeps
  placexec
  ;;
u)
  uninstalldeps
  uninstallexec
  ;;
*)
  echo "Invalid option. Exiting."
  exit 1
  ;;
esac

# GALLIUM_DRIVER=zink MESA_GL_VERSION_OVERRIDE=4.3COMPAT glmark2
