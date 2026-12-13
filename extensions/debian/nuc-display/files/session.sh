#!/usr/bin/env bash
# GNOME 46 may restore the portrait layout and suppress Goodix events at login.
set -euo pipefail
[[ "${XDG_SESSION_TYPE:-}" == x11 ]] || exit 0
read -r rotation touch < "${1:-/etc/xdg/nuc-display.conf}"
case "$rotation" in
    right) transform=3 ;;
    left) transform=1 ;;
    *) exit 1 ;;
esac
mutter(){
    local method="$1"; shift
    gdbus call --session --timeout 2 --dest org.gnome.Mutter.DisplayConfig \
        --object-path /org/gnome/Mutter/DisplayConfig \
        --method "org.gnome.Mutter.DisplayConfig.$method" "$@"
}

for ((i=0; i<30; ++i)); do
    if mutter GetCurrentState >/dev/null 2>&1; then break; fi
    sleep 1
done
((i < 30)) || { echo "nuc-display: Mutter unavailable" >&2; exit 0; }
sleep 2
# Use a fresh serial after GNOME startup. A hotplug invalidates this serial.
state="$(mutter GetCurrentState)" || exit 0
[[ "$state" =~ ^\(uint32\ ([0-9]+), ]] || exit 0
serial="${BASH_REMATCH[1]}"
outputs="$(LC_ALL=C xrandr --query)" || exit 0
connected="$(awk '$2 == "connected" {print $1}' <<< "$outputs")"
[[ "$connected" == DSI-1 ]] || exit 0
panel="$(awk '$1 == "DSI-1" {print}' <<< "$outputs")"
[[ "$panel" =~ (800x1280|1280x800)\+ ]] || exit 0
if [[ "$panel" != *"1280x800+0+0 $rotation "* ]]; then
    mutter ApplyMonitorsConfig "$serial" 1 \
        "[(0, 0, 1.0, uint32 $transform, true, [(\"DSI-1\", \"800x1280@59.787\", @a{sv} {})])]" \
        "@a{sv} {}" >/dev/null || echo "nuc-display: rotation failed" >&2
    sleep 2
fi
if [[ "$touch" == 1 ]]; then
    xinput set-prop 'pointer:Goodix Capacitive TouchScreen' \
        'libinput Send Events Mode Enabled' 0 0 || echo "nuc-display: Goodix unavailable" >&2
fi
