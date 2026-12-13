#!/usr/bin/env bash
# Test build hooks and the login helper without a display or root.
# shellcheck disable=SC2016  # Fake commands expand variables on invocation.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../../../tools/hooktest.sh
. "$HERE/../../../../tools/hooktest.sh"
EXT="$(dirname "$HERE")"
ht_init
export HT_PHASE=build

fixture(){
    ht_root "$EXT"
    ht_fake apt-get
    ht_fake systemd-hwdb
    ht_fake getent 'echo "gdm:x:120:123:GDM:/var/lib/gdm3:/bin/false"'
    ht_fake runuser '[[ "$1 $2 $3" == "-u gdm --" ]] || exit 1; shift 3; exec "$@"'
    mkdir -p "$ROOT/var/lib/gdm3" "$ROOT/etc/skel/.config"
    skel="$ROOT/etc/skel/.config/monitors.xml"
    gdm="$ROOT/var/lib/gdm3/.config/monitors.xml"
    hwdb="$ROOT/etc/udev/hwdb.d/61-nuc-display.hwdb"
    config="$ROOT/etc/xdg/nuc-display.conf"
}
fixture
ht_hook install; eq "установка" 0 "$?"
check "поворот вправо" grep -q '<rotation>right</rotation>' "$skel"
check "профиль GDM совпадает" cmp "$gdm" "$skel"
check "конкретный датчик и BIOS" grep -Fq 'BOSC0200:BOSC0200::dmi:*bvrANP09_INTEL001*' "$hwdb"
check "матрица" grep -Fq 'ACCEL_MOUNT_MATRIX=1, 0, 0; 0, -1, 0; 0, 0, -1' "$hwdb"
check "пересобрана hwdb" ht_called '^systemd-hwdb update$'
check "автозапуск" grep -qx 'right 1' "$config"
check "DPMS остаётся у desktop" test ! -e "$ROOT/etc/X11/Xsession.d/90-desktop-disable-dpms"
ht_hook install; eq "повтор" 0 "$?"
ht_hook install NUC_DISPLAY_ROTATION=left NUC_DISPLAY_SENSOR=0 NUC_DISPLAY_TOUCH=0
eq "другой профиль" 0 "$?"
check "влево" grep -q '<rotation>left</rotation>' "$gdm"
check "без hwdb" test ! -e "$hwdb"
check "без касания" grep -qx 'left 0' "$config"
echo custom > "$skel"
ht_hook remove; eq "снятие" 0 "$?"
check "сохранена правка" grep -qx custom "$skel"
check "снят профиль GDM" test ! -e "$gdm"
check "снята конфигурация" test ! -e "$config"
fixture
ht_hook install
ht_hook remove; eq "снятие с датчиком" 0 "$?"
check "снята матрица" test ! -e "$hwdb"
fixture
echo custom > "$skel"
ht_hook install; check "отказ на чужом профиле" test "$?" -ne 0
check "чужой профиль цел" grep -qx custom "$skel"
check "нет частичного профиля" test ! -e "$gdm"
fixture
ln -s "$ROOT/tmp" "$ROOT/var/lib/gdm3/.config"
ht_hook install; check "отказ на ссылке" test "$?" -ne 0
check "нет записи через ссылку" test ! -e "$ROOT/tmp/monitors.xml"
fixture
ht_hook install NUC_DISPLAY_ROTATION=invalid; check "недопустимый поворот" test "$?" -ne 0
check "проверка до установки" test ! -e "$skel"

ht_fake xrandr 'cat "$FAKE/outputs"'
ht_fake gdbus 'if [[ "$*" == *GetCurrentState* ]]; then [[ ! -e "$FAKE/busy" ]] || exit 1; echo "(uint32 18, [], [], {})"; fi'
ht_fake xinput
ht_fake sleep
panel="DSI-1 connected primary 800x1280+0+0 (normal left inverted right x axis y axis)"
echo "$panel" > "$FAKE/outputs"
session(){
    : > "$FAKE/calls"
    printf '%s %s\n' "$1" "$2" > "$FAKE/profile"
    PATH="$ROOT/bin:$PATH" XDG_SESSION_TYPE="${3:-x11}" bash "$HT_EXT/files/session.sh" "$FAKE/profile"
}
session right 1
check "поворот Mutter вправо" ht_called 'ApplyMonitorsConfig 18 1 .*uint32 3.*DSI-1.*800x1280@59.787'
check "Goodix включён" ht_called '^xinput set-prop pointer:Goodix Capacitive TouchScreen libinput Send Events Mode Enabled 0 0$'
session left 0
check "поворот влево" ht_called 'ApplyMonitorsConfig 18 1 .*uint32 1'
check_not "тач отключён в профиле" ht_called '^xinput'
session right 1 wayland
check_not "вне X11" ht_called 'xinput|ApplyMonitorsConfig'
echo 'HDMI-1 connected 1920x1080+0+0' >> "$FAKE/outputs"
session right 1
check_not "второй монитор" ht_called 'xinput|ApplyMonitorsConfig'
echo 'HDMI-1 connected primary 1920x1080+0+0' > "$FAKE/outputs"
session right 1
check_not "панели нет" ht_called 'xinput|ApplyMonitorsConfig'
echo 'DSI-1 connected primary 1280x800+0+0 right (normal left inverted right x axis y axis)' > "$FAKE/outputs"
session right 1
check_not "уже повёрнут" ht_called ApplyMonitorsConfig
check "тач восстановлен" ht_called '^xinput'
ht_fake gdbus 'echo "invalid"'
session right 1
check_not "неизвестный serial" ht_called 'xinput|ApplyMonitorsConfig'
ht_fake gdbus 'exit 1'
session right 1
check_not "нет Mutter" ht_called 'xinput|ApplyMonitorsConfig'
eq "ограничение ожидания" 30 "$(grep -c GetCurrentState "$FAKE/calls")"
ht_done
