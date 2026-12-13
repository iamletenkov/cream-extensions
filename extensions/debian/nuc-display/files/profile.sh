#!/usr/bin/env bash
# Build-time profile. Dynamic files must be checked before either copy is changed.
set -euo pipefail
R="${CREAM_ROOT:-}"; R="${R%/}"
state="${CREAM_STATE_DIR:?}"
files="${CREAM_EXT_DIR:?}/files"
skel="$R/etc/skel/.config/monitors.xml"
gdm="$R/var/lib/gdm3/.config/monitors.xml"
sensor="$R/etc/udev/hwdb.d/61-nuc-display.hwdb"
config="$R/etc/xdg/nuc-display.conf"
die(){ echo "nuc-display: $*" >&2; exit 1; }

# Only remove or replace our own unmodified files. Never follow a symlink.
safe_path(){
    local p="$1"
    while [[ "$p" != "$R" && "$p" != / && -n "$p" ]]; do
        [[ ! -L "$p" ]] || return 1
        p="${p%/*}"
    done
}
owned(){
    local path="$1"
    [[ -f "$path" && -f "$state/${path##*/}" ]] && cmp -s "$state/${path##*/}" "$path"
}
targets=("$skel" "$gdm" "$sensor" "$config")
if [[ "$1" == remove ]]; then
    for target in "${targets[@]}"; do
        if safe_path "$target" && owned "$target"; then
            rm -- "$target"
        fi
    done
    systemd-hwdb update
    exit 0
fi
[[ "$CREAM_PHASE" == build ]] || die "только при сборке образа"
rotation="${NUC_DISPLAY_ROTATION:-right}"
touch="${NUC_DISPLAY_TOUCH:-1}"
matrix="${NUC_DISPLAY_SENSOR:-1}"
[[ "$rotation" == right || "$rotation" == left ]] || die "неизвестный поворот"
[[ "$touch" =~ ^[01]$ && "$matrix" =~ ^[01]$ ]] || die "нужны флаги 0 или 1"
[[ "$(getent passwd gdm | cut -d: -f6)" == /var/lib/gdm3 ]] || die "не найден профиль GDM"
for target in "${targets[@]}"; do
    safe_path "$target" || die "ссылка в пути $target"
    if [[ -e "$target" ]] && ! owned "$target"; then
        die "чужой или изменённый файл $target"
    fi
done

if [[ "$matrix" == 1 && ! -x "$R/usr/libexec/iio-sensor-proxy" ]]; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get -q update
    apt-get -y --no-install-recommends install iio-sensor-proxy
fi

work="$(mktemp -d)"
trap 'rm -r -- "$work"' EXIT
sed "s/@rotation@/$rotation/" "$files/monitors.xml.in" > "$work/monitors.xml"
printf '%s %s\n' "$rotation" "$touch" > "$work/nuc-display.conf"
(umask 022; mkdir -p "${skel%/*}" "${config%/*}" "${sensor%/*}")
runuser -u gdm -- mkdir -p -m 0700 "${gdm%/*}"
install -m 0644 "$work/monitors.xml" "$skel"
runuser -u gdm -- install -m 0644 "$skel" "$gdm"
install -m 0644 "$work/nuc-display.conf" "$config"
if [[ "$matrix" == 1 ]]; then
    install -m 0644 "$files/61-nuc-display.hwdb" "$sensor"
    install -m 0600 "$sensor" "$state/61-nuc-display.hwdb"
else
    rm -f -- "$sensor" "$state/61-nuc-display.hwdb"
fi
install -m 0600 "$work/monitors.xml" "$work/nuc-display.conf" "$state/"
systemd-hwdb update
