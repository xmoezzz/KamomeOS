#!/bin/sh
set -eu
export PATH=/bin:/sbin:/usr/bin:/usr/sbin
export HOME=/root
export XDG_RUNTIME_DIR=/run/user/0
mkdir -p "$XDG_RUNTIME_DIR" /tmp/fontconfig-cache
chmod 700 "$XDG_RUNTIME_DIR"
export QT_QPA_PLATFORM=linuxfb:fb=/dev/fb0:nographicsmodeswitch
export QT_QPA_FB_NO_LIBINPUT=1
export QT_QPA_EVDEV_KEYBOARD_PARAMETERS=/dev/input/event0
export QT_QPA_EVDEV_MOUSE_PARAMETERS=/dev/input/event1
export QT_PLUGIN_PATH=/usr/lib/qt6/plugins
export QT_QPA_FONTDIR=/usr/share/fonts/dejavu
export FONTCONFIG_FILE=/etc/fonts/kamome-fonts.conf
export QT_QUICK_BACKEND=software
exec /usr/bin/kamome-qt-check "$@"
