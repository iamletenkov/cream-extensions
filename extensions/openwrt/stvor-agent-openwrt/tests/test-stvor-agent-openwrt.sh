#!/usr/bin/env bash
# shellcheck disable=SC2016  # literal $… in fakes is the test data
# H-тест stvor-agent-openwrt на подменённом корне (tools/hooktest.sh): манифест
# сверен с debian/stvor-agent (контракт ключей со скриптом установки Stvor), выбор
# версии и источника tar.gz, сверка sha256, состав tar.gz, раскладка (бинарь,
# init-скрипты procd, состояние /opt/stvor-agent), пользователь stvor-telemetry
# через помощники /lib/functions.sh, procd и ubus — подставные: init-скрипты из
# tar.gz пишут журнал вызовов, `running` отвечает по $FAKE/running-<служба>.
# Настоящие busybox, rc.common, /lib/functions.sh и cream — L (make test-openwrt).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$(dirname "$HERE")"
REPO="$(cd "$SRC/../../.." && pwd)"
DEB="$REPO/extensions/debian/stvor-agent"
# shellcheck source=../../../../tools/hooktest.sh
. "$HERE/../../../../tools/hooktest.sh"
ht_init

MIRROR=https://stvor.example.org/dist/teleport
TOKEN="tok-$RANDOM$RANDOM-label-secret"

# make_tgz <version> [без <член>]: stvor-agent_<v>_linux_<arch>.tar.gz в $FAKE/tgz:
# бинарь-подделка (version, disable) и init-скрипты, пишущие журнал вызовов
# (stvor-agent-apply — с агента 4.4.0; выпуски до него идут «без init.d/stvor-agent-apply»;
# stvor-agent-connect — с агента 5.6.0, раньше — «без init.d/stvor-agent-connect»).
make_tgz(){
    local d m; d="$(mktemp -d "$HT_TMP/tgz.XXXXXX")"
    mkdir -p "$d/init.d"
    {
        echo '#!/usr/bin/env bash'
        printf 'FAKE=%q\n' "$FAKE"
        echo 'echo "agent $*" >> "$FAKE/calls"; env > "$FAKE/agent.env"'
        printf '[[ "$1" == version ]] && echo "stvor-agent %s"\n' "$1"
        echo '[[ "$1" == disable && -e "$FAKE/disable-fails" ]] && exit 1'
        echo '[[ "$*" == "status --json" ]] && { cat "$FAKE/status.json" 2>/dev/null; exit "$(cat "$FAKE/status-rc" 2>/dev/null || echo 0)"; }'
        echo 'exit 0'
    } > "$d/stvor-agent"
    for m in stvor-agent stvor-agent-apply stvor-agent-connect stvor-agent-telemetry; do
        {
            echo '#!/usr/bin/env bash'
            printf 'FAKE=%q\nme=%q\n' "$FAKE" "$m"
            echo 'echo "init $me $*" >> "$FAKE/calls"'
            echo '[[ "$1" == running ]] && { [[ -e "$FAKE/running-$me" ]]; exit; }'
            echo '[[ "$1" == enabled ]] && { [[ -e "$FAKE/enabled-$me" ]]; exit; }'
            echo 'exit 0'
        } > "$d/init.d/$m"
    done
    echo man > "$d/stvor-agent.8.gz"
    echo license > "$d/LICENSE"
    chmod 0755 "$d/stvor-agent" "$d/init.d/"*
    [[ -n "${2:-}" ]] && rm -f -- "$d/${2#без }"
    tar -czf "$FAKE/tgz" -C "$d" .
    TGZ_SHA="$(sha256sum "$FAKE/tgz" | cut -d' ' -f1)"
}

setup(){
    ht_root "$SRC"
    S="$ROOT/var/lib/cream/ext/stvor-agent-openwrt"
    mkdir -p "$ROOT/etc/init.d" "$ROOT/var/run" "$ROOT/usr/bin" "$ROOT/lib" "$ROOT/etc/stvor-agent"
    echo x86_64 > "$FAKE/uname"
    ht_fake uname 'cat "$FAKE/uname"'
    ht_fake chown
    ht_fake lock
    # curl: -o — копия $FAKE/tgz; окружение — в $FAKE/curl.env.
    # $FAKE/needle — секрет: файлы под корнем с ним во время curl — в $FAKE/curl.secret-files.
    ht_fake curl 'env > "$FAKE/curl.env"; out=""; prev=""
if [[ -f "$FAKE/needle" ]]; then
    { grep -rlF --exclude-dir=fake -f "$FAKE/needle" -- "$(dirname "$FAKE")" || true; } >> "$FAKE/curl.secret-files"
fi
for a in "$@"; do [[ "$prev" == -o ]] && out="$a"; [[ "$prev" == -H && "$a" == @* ]] && cat "${a#@}" >> "$FAKE/curl.headers"; prev="$a"; done
printf "%s\n" "$*" >> "$FAKE/curl.argv"
[[ -f "$FAKE/curl-fails" || ! -f "$FAKE/tgz" ]] && exit 22
cp "$FAKE/tgz" "$out"'
    ht_fake cream 'env > "$FAKE/cream.env"'
    # /lib/functions.sh: помощники OpenWrt в том же виде (sh), без lock.
    cat > "$ROOT/lib/functions.sh" <<'EOF'
group_exists() { grep -qs "^${1}:" ${IPKG_INSTROOT}/etc/group; }
group_add_next() {
	gid=$(grep -s "^${1}:" ${IPKG_INSTROOT}/etc/group | cut -d: -f3)
	[ -n "$gid" ] && { echo $gid; return; }
	gids=$(cut -d: -f3 ${IPKG_INSTROOT}/etc/group); gid=32768
	while echo "$gids" | grep -q "^$gid$"; do gid=$((gid + 1)); done
	echo "${1}:x:${gid}:" >> ${IPKG_INSTROOT}/etc/group; echo $gid
}
user_exists() { grep -qs "^${1}:" ${IPKG_INSTROOT}/etc/passwd; }
user_add() {
	uids=$(cut -d: -f3 ${IPKG_INSTROOT}/etc/passwd); uid=32768
	while echo "$uids" | grep -q "^$uid$"; do uid=$((uid + 1)); done
	echo "${1}:x:${uid}:${3}:${4}:${5}:${6}" >> ${IPKG_INSTROOT}/etc/passwd
	echo "${1}:x:0:0:99999:7:::" >> ${IPKG_INSTROOT}/etc/shadow
}
EOF
    printf 'root:x:0:0:root:/root:/bin/ash\nnobody:*:65534:65534:nobody:/var:/bin/false\n' > "$ROOT/etc/passwd"
    printf 'root:x:0:\nnogroup:x:65534:\n' > "$ROOT/etc/group"
    printf 'root:::0:99999:7:::\n' > "$ROOT/etc/shadow"
    # The labels token of an enabled agent: install and apply never touch it.
    printf 'url=https://stvor.example.org/robot-api/v1/labels\ntoken=%s\n' "$TOKEN" > "$ROOT/etc/stvor-agent/token"
    mkdir -p "$ROOT/etc/cream/teleport-openwrt/command-labels.d"
    cp "$SRC/files/stvor_agent.command-label" "$ROOT/etc/cream/teleport-openwrt/command-labels.d/stvor_agent"
    make_tgz 4.1.0
}
procd_up(){ mkdir -p "$ROOT/var/run/ubus"; : > "$ROOT/var/run/ubus/ubus.sock"; }
pin(){ printf 'STVOR_AGENT_PIN_VERSION=%s\nSTVOR_AGENT_PIN_SHA256_AMD64=%s\nSTVOR_AGENT_PIN_SHA256_ARM64=%s\n' "$@" > "$HT_EXT/files/pin.env"; }
mode(){ ls -ld "$1" | cut -c1-10; }
apin(){ cat "$S/installed-pin" 2>/dev/null | tr '\n' '|'; }
nothing_installed(){ [[ ! -e "$ROOT/usr/bin/stvor-agent" && ! -e "$ROOT/etc/init.d/stvor-agent" && ! -e "$S/installed" ]]; }
installed(){ ht_hook install STVOR_AGENT_VERSION=4.1.0 STVOR_AGENT_SHA256="$TGZ_SHA" STVOR_AGENT_MIRROR="$MIRROR" "$@"; }

echo "== манифест: ключи debian/stvor-agent, зависимость, файлы =="
python3 - "$SRC/extension.yaml" "$DEB/extension.yaml" <<'PY' || bad "манифест не сходится с debian/stvor-agent"
import sys, yaml
o, d = (yaml.safe_load(open(p, encoding="utf-8")) for p in sys.argv[1:])
ok, dk = o["config"]["keys"], d["config"]["keys"]
assert o["name"] == "stvor-agent-openwrt" and o["platform"]["family"] == "openwrt", o
assert o["cream"] == ">=1.3.0", o["cream"]
assert o["depends"] == [{"name": "teleport-openwrt", "version": ">=1.0.0 <2"}], o["depends"]
assert set(ok) == (set(dk) - {"STVOR_AGENT_DEB"}) | {"STVOR_AGENT_TARBALL"}, sorted(ok)
for k in set(ok) & set(dk):
    for f in ("type", "default", "empty", "scope"):
        assert ok[k].get(f) == dk[k].get(f), (k, f)
assert ok["STVOR_AGENT_TARBALL"]["type"] == "path" and ok["STVOR_AGENT_TARBALL"]["scope"] == "install"
dst = {f["dst"]: f for f in o["files"]}
assert "/etc/cream/teleport-openwrt/command-labels.d/stvor_agent" in dst, dst
assert "/lib/upgrade/keep.d/stvor-agent" in dst, dst
assert o["hooks"]["configure"] == {"stage": "system", "every_boot": True, "timeout": "1m"}, o["hooks"]
assert o["actions"] == d["actions"], (o.get("actions"), d.get("actions"))
PY
check "actions/status исполняемый" test -x "$SRC/actions/status"
ok
eq "метка — как у debian" "$(cat "$DEB/files/stvor_agent.command-label")" "$(cat "$SRC/files/stvor_agent.command-label")"
# Решение владельца 2026-10-23 (Р4 пересмотрен): sysupgrade с сохранением конфигурации
# хранит агента целиком — machine-id, состояние, токены и домен; буфер телеметрии нет.
eq "keep.d — machine-id, состояние, токены, ключ робота, корни портала, домен, маркер пользователя, пин tar.gz" \
    "/opt/stvor-agent/machine-id|/opt/stvor-agent/state.json|/opt/stvor-agent/telemetry-token.src|/etc/stvor-agent/token|/etc/stvor-agent/robot.key|/etc/stvor-agent/robot.key.next|/etc/stvor-agent/ca.pem|/etc/stvor-agent/roots.pem|/etc/stvor-agent-telemetry/token|/etc/cream/stvor-agent-openwrt/|/opt/cream/var/ext/stvor-agent-openwrt/user-created|/opt/cream/var/ext/stvor-agent-openwrt/installed-pin|/opt/stvor-agent/last-good.json|" \
    "$(grep -v '^#' "$SRC/files/keep.d" | tr '\n' '|')"
# Спека stvor-agent «назначения» §8.4, ADR-0001: last-good.json переживает sysupgrade,
# файлы отката, скачанное и попытка — нет (после sysupgrade откат берётся по baseline).
check_not "keep.d без rollback/, updates/, apply/" grep -qE '^/opt/stvor-agent/(rollback|updates|apply)' "$SRC/files/keep.d"
# Восстановленное лежит на диске до повторной установки: файл, который расширение
# кладёт через files, cream отверг бы (conflict.file_unowned, рулинг cream Р21).
check "keep.d не пересекается с files расширений OpenWrt" python3 - "$SRC/files/keep.d" "$REPO/extensions/openwrt" <<'PY2'
import pathlib, sys, yaml
keep = [l.strip() for l in open(sys.argv[1]) if l.strip() and not l.startswith("#")]
bad = []
for m in pathlib.Path(sys.argv[2]).glob("*/extension.yaml"):
    for f in yaml.safe_load(m.read_text()).get("files") or []:
        if any(f["dst"] == k.rstrip("/") or f["dst"].startswith(k.rstrip("/") + "/") for k in keep):
            bad.append(f"{m.parent.name}: {f['dst']}")
print("\n".join(bad)); sys.exit(1 if bad else 0)
PY2
# Пин в git — полный (выпуск с tar.gz есть) или пустой целиком (до него): половины не бывает.
pinv(){ sed -n "s/^$1=//p" "$SRC/files/pin.env"; }
check "пин в git: полный или пустой целиком" python3 -c '
import re, sys
v, a, b = sys.argv[1:]
sys.exit(0 if (v, a, b) == ("", "", "") or (re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", v)
    and all(re.fullmatch("[0-9a-f]{64}", x) for x in (a, b))) else 1)' \
    "$(pinv STVOR_AGENT_PIN_VERSION)" "$(pinv STVOR_AGENT_PIN_SHA256_AMD64)" "$(pinv STVOR_AGENT_PIN_SHA256_ARM64)"

echo "== install: явная пара и зеркало — tar.gz, sha256, раскладка, пользователь =="
setup
installed; eq "install — 0" 0 "$?"
check "скачан tar.gz amd64 с зеркала (curl -q первым)" grep -qx "curl -q -fL --retry 5 --retry-all-errors --retry-delay 5 --connect-timeout 30 --speed-limit 10240 --speed-time 60 -o .*/stvor-agent_4.1.0_linux_amd64.tar.gz $MIRROR/stvor-agent_4.1.0_linux_amd64.tar.gz" "$FAKE/calls"
eq "бинарь 0755" -rwxr-xr-x "$(mode "$ROOT/usr/bin/stvor-agent")"
eq "init stvor-agent 0755" -rwxr-xr-x "$(mode "$ROOT/etc/init.d/stvor-agent")"
eq "init телеметрии 0755" -rwxr-xr-x "$(mode "$ROOT/etc/init.d/stvor-agent-telemetry")"
check "init-скрипт из tar.gz" grep -q 'echo "init $me $\*"' "$ROOT/etc/init.d/stvor-agent"
# Применитель (stvor-agent, спека «назначения» §6.1): ставится, но не включается —
# enable и start делает служба агента на время попытки, stop и disable — он сам.
eq "init применителя 0755" -rwxr-xr-x "$(mode "$ROOT/etc/init.d/stvor-agent-apply")"
check_not "применитель не включён" ht_called '^init stvor-agent-apply '
# Служба подключения (агент >= 5.6.0, спека Stvor «подключение одной командой» §14 Р1):
# ставится обычным файлом, не включается и не запускается — `stvor-agent connect`
# включает её сам, ссылка в rc.d продолжает подключение после перезагрузки.
eq "init подключения 0755" -rwxr-xr-x "$(mode "$ROOT/etc/init.d/stvor-agent-connect")"
check "init подключения из tar.gz" grep -q 'echo "init $me $\*"' "$ROOT/etc/init.d/stvor-agent-connect"
check_not "служба подключения не тронута" ht_called '^init stvor-agent-connect '
check_not "ссылки подключения в rc.d нет" test -n "$(find "$ROOT/etc" -name '*stvor-agent-connect' ! -path '*/init.d/*' 2>/dev/null)"
check "man не ставится" test ! -e "$ROOT/usr/bin/stvor-agent.8.gz"
check "enable агента" ht_called '^init stvor-agent enable$'
check "enable телеметрии" ht_called '^init stvor-agent-telemetry enable$'
check_not "без procd — ничего не стартует" ht_called '^init .* (start|restart)$'
check_not "без procd — reload-apps не зовётся" ht_called '^cream '
check "группа stvor-telemetry" grep -qE '^stvor-telemetry:x:32768:$' "$ROOT/etc/group"
check "пользователь stvor-telemetry без входа" grep -qxE 'stvor-telemetry:x:32768:32768:Stvor agent telemetry:/var/run/stvor-agent-telemetry:/bin/false' "$ROOT/etc/passwd"
check "строка shadow" grep -q '^stvor-telemetry:' "$ROOT/etc/shadow"
check "маркер «пользователь наш»" test -e "$S/user-created"
eq "/opt/stvor-agent 0750" drwxr-x--- "$(mode "$ROOT/opt/stvor-agent")"
eq "/etc/stvor-agent-telemetry 0750" drwxr-x--- "$(mode "$ROOT/etc/stvor-agent-telemetry")"
check "chown root:stvor-telemetry" grep -qx "0:stvor-telemetry -- $ROOT/opt/stvor-agent" "$FAKE/chown.argv"
eq "запись установленного" "4.1.0 $TGZ_SHA" "$(cat "$S/installed")"
# Пин поставленного tar.gz: /etc/stvor/restore.sh Stvor берёт из него версию и сумму
# после sysupgrade (keep.d), а не из рецепта, устаревшего после обновления через cream.
eq "pin: версия и сумма" "STVOR_AGENT_VERSION=4.1.0|STVOR_AGENT_SHA256=$TGZ_SHA|" "$(apin)"
eq "pin: 0600" 600 "$(stat -c %a "$S/installed-pin")"
check "токен меток на месте" grep -q "token=$TOKEN" "$ROOT/etc/stvor-agent/token"
check_not "токен не в окружении curl" grep -q "$TOKEN" "$FAKE/curl.env"
check_not "окружение curl — своё (без CREAM_*)" grep -q '^CREAM_' "$FAKE/curl.env"

echo "== install: ключ закрытого /dist — на stdin curl, не на диске, только https =="
# Файл ключа — вызывающего (секрет сборки), вне корня машины; заголовок с ключом не
# пишется ни в один файл машины: удалённый, он остаётся в свободных блоках флеша и образа.
KEY=sbk_AbCdEfGhIjKlMnOpQrStUvWxYz0123456789-_abcde
setup; printf '%s\n' "$KEY" > "$HT_TMP/dist.key"; printf '%s' "$KEY" > "$FAKE/needle"
installed STVOR_AGENT_AUTH_FILE="$HT_TMP/dist.key"; eq "ключ — 0" 0 "$?"
check "ключ — Authorization: Bearer со stdin" grep -qx "Authorization: Bearer $KEY" "$FAKE/curl.headers"
check "ключ — заголовок со stdin (-H @-)" grep -qF -- " -H @- " "$FAKE/curl.argv"
check "ключ — curl -q первым (без ~/.curlrc)" grep -q -- "^-q -fL " "$FAKE/curl.argv"
check "ключ — файлы под корнем проверены во время curl" test -f "$FAKE/curl.secret-files"
eq "ключ — во время curl ни одного файла с ключом" "" "$(cat "$FAKE/curl.secret-files" 2>/dev/null)"
check_not "ключ — после хука ни одного файла с ключом" grep -rqF --exclude-dir=fake -- "$KEY" "$ROOT"
check_not "ключ — не в argv" grep -qF -- "$KEY" "$FAKE/curl.argv"
check_not "ключ — не в окружении curl" grep -qF -- "$KEY" "$FAKE/curl.env"
check "ключ — только https, и в редиректе" grep -qF -- "--proto =https --proto-redir =https -H @-" "$FAKE/curl.argv"
setup; printf '%s\n' "$KEY" > "$ROOT/dist.key"
ht_hook install STVOR_AGENT_VERSION=4.1.0 STVOR_AGENT_SHA256="$TGZ_SHA" STVOR_AGENT_MIRROR=http://stvor.example.org/dist/teleport STVOR_AGENT_AUTH_FILE="$ROOT/dist.key"
check "ключ по http — отказ" test "$?" -ne 0
check_not "ключ по http — без скачивания" test -s "$FAKE/curl.argv"
setup; printf 'sbk_a b\n' > "$ROOT/dist.key"
installed STVOR_AGENT_AUTH_FILE="$ROOT/dist.key"
check "не ключ — отказ" test "$?" -ne 0
check_not "не ключ — без скачивания" test -s "$FAKE/curl.argv"
# Длина — отдельной проверкой (повтор {16,512} musl не принимает; на OpenWrt — make test-openwrt).
check_not "в обёртке нет повтора больше 255 (musl)" \
    grep -qE '^[^#]*\{([0-9]+,)?([0-9]{4,}|[3-9][0-9]{2}|2[6-9][0-9]|25[6-9])\}' "$SRC/files/agent.sh"
for n in 15 513; do
    setup; head -c "$n" /dev/zero | tr '\0' k > "$ROOT/dist.key"; echo >> "$ROOT/dist.key"
    installed STVOR_AGENT_AUTH_FILE="$ROOT/dist.key"
    check "ключ длиной $n — отказ" test "$?" -ne 0
    check_not "ключ длиной $n — без скачивания" test -s "$FAKE/curl.argv"
done
for n in 16 512; do
    setup; head -c "$n" /dev/zero | tr '\0' k > "$ROOT/dist.key"; echo >> "$ROOT/dist.key"
    installed STVOR_AGENT_AUTH_FILE="$ROOT/dist.key"; eq "ключ длиной $n — 0" 0 "$?"
done
setup
installed STVOR_AGENT_AUTH_FILE="$ROOT/none.key"; eq "файла ключа нет — 0" 0 "$?"
check_not "файла ключа нет — без заголовка" test -s "$FAKE/curl.headers"

echo "== повтор той же пары — пропуск без сети, пользователь не двоится =="
: > "$FAKE/calls"
installed; eq "повтор — 0" 0 "$?"
check "«уже установлен»" grep -q 'stvor-agent 4.1.0 уже установлен' "$ROOT/out"
check_not "curl не звался" ht_called '^curl '
eq "один пользователь" 1 "$(grep -c '^stvor-telemetry:' "$ROOT/etc/passwd")"
eq "одна группа" 1 "$(grep -c '^stvor-telemetry:' "$ROOT/etc/group")"
# Поставлено до 1.2.0 (пина нет): та же пара — пин пишется без сети.
rm -f "$S/installed-pin"
: > "$FAKE/calls"
installed; eq "пина нет — 0" 0 "$?"
check_not "пина нет — curl не звался" ht_called '^curl '
eq "пина нет — pin записан" "STVOR_AGENT_VERSION=4.1.0|STVOR_AGENT_SHA256=$TGZ_SHA|" "$(apin)"
eq "пина нет — 0600" 600 "$(stat -c %a "$S/installed-pin")"

echo "== arm64 =="
setup
echo aarch64 > "$FAKE/uname"
installed; eq "install — 0" 0 "$?"
check "tar.gz arm64" ht_called "^curl .* $MIRROR/stvor-agent_4.1.0_linux_arm64.tar.gz$"
echo mips > "$FAKE/uname"
installed; check "mips — отказ" test "$?" -ne 0
check "сообщение об архитектуре" grep -q 'архитектура mips не поддерживается' "$ROOT/out"

echo "== источника нет — отказ до сети; поставленный агент без источника не трогается =="
# Всё со Створа (владелец, 2026-12-02): запасного адреса GitHub нет, он — только явным зеркалом.
check_not "запасного адреса в обёртке нет" grep -qE 'releases/download|SA_RELEASES' "$SRC/files/agent.sh"
for h in install upgrade; do
    for v in "" 4.1.0; do
        setup; pin 4.1.0 "$TGZ_SHA" "$(printf 'b%.0s' {1..64})"
        ht_hook "$h" STVOR_AGENT_VERSION="$v" STVOR_AGENT_SHA256="${v:+$TGZ_SHA}"
        check "$h, версия «$v», источника нет — отказ" test "$?" -ne 0
        for k in 'источника нет' STVOR_AGENT_DIST STVOR_AGENT_TARBALL STVOR_AGENT_MIRROR; do
            check "$h, версия «$v», источника нет — назван: $k" grep -qF "$k" "$ROOT/out"
        done
        check_not "$h, версия «$v», источника нет — до сети" ht_called '^curl '
        check "$h, версия «$v», источника нет — ничего не поставлено" nothing_installed
    done
done
GH_MIRROR=https://github.com/iamletenkov/stvor-agent/releases/download/v4.1.0
setup
ht_hook install STVOR_AGENT_VERSION=4.1.0 STVOR_AGENT_SHA256="$TGZ_SHA" STVOR_AGENT_MIRROR="$GH_MIRROR"
eq "GitHub — только явным зеркалом" 0 "$?"
check "GitHub явным зеркалом — его адрес" ht_called "^curl .* $GH_MIRROR/stvor-agent_4.1.0_linux_amd64.tar.gz$"
# Поставлено, версия и источник не заданы: пин каталога другой — не качается и не падает
# (пин — только для первой установки, как debian/stvor-agent), права и службы — как всегда.
for h in install upgrade; do
    setup; installed; eq "$h: 4.1.0 поставлен" 0 "$?"
    pin 4.2.0 "$(printf 'a%.0s' {1..64})" "$(printf 'b%.0s' {1..64})"
    : > "$FAKE/calls"
    ht_hook "$h"; eq "$h, стоит 4.1.0, источника нет — 0" 0 "$?"
    check_not "$h, стоит 4.1.0, источника нет — без сети" ht_called '^curl '
    check "$h, стоит 4.1.0, источника нет — строка" grep -qF 'версия и источник не заданы' "$ROOT/out"
    check "$h, стоит 4.1.0, источника нет — бинарь прежний" grep -q 'stvor-agent 4.1.0' "$ROOT/usr/bin/stvor-agent"
    eq "$h, стоит 4.1.0, источника нет — пин tar.gz прежний" \
        "STVOR_AGENT_VERSION=4.1.0|STVOR_AGENT_SHA256=$TGZ_SHA|" "$(apin)"
    check_not "$h, стоит 4.1.0, источника нет — без перезапуска" ht_called '^init .* restart$'
    check "$h, стоит 4.1.0, источника нет — службы включены" ht_called '^init stvor-agent enable$'
    # Пара домена стоит — ничего; tar.gz прежнего назначения удалён — не отказ.
    : > "$FAKE/calls"
    ht_hook "$h" STVOR_AGENT_VERSION=4.1.0 STVOR_AGENT_SHA256="$TGZ_SHA"
    eq "$h, пара домена стоит, источника нет — 0" 0 "$?"
    ht_hook "$h" STVOR_AGENT_VERSION=4.1.0 STVOR_AGENT_SHA256="$TGZ_SHA" STVOR_AGENT_TARBALL=/nope/agent.tar.gz
    eq "$h, пара домена стоит, её tar.gz удалён — 0" 0 "$?"
    check_not "$h, пара домена стоит — без сети" ht_called '^curl '
    # Названа другая версия, а взять её неоткуда — отказ, записи поставленного целы.
    ht_hook "$h" STVOR_AGENT_VERSION=4.2.0 STVOR_AGENT_SHA256="$(printf 'a%.0s' {1..64})"
    check "$h, названа другая версия, источника нет — отказ" test "$?" -ne 0
    check "$h, названа другая версия, источника нет — причина" grep -qF 'источника нет' "$ROOT/out"
    check_not "$h, названа другая версия, источника нет — без сети" ht_called '^curl '
    eq "$h, названа другая версия, источника нет — запись цела" "4.1.0 $TGZ_SHA" "$(cat "$S/installed")"
    eq "$h, названа другая версия, источника нет — пин tar.gz цел" \
        "STVOR_AGENT_VERSION=4.1.0|STVOR_AGENT_SHA256=$TGZ_SHA|" "$(apin)"
done

echo "== раздача портала STVOR_AGENT_DIST: <DIST>/stvor-agent/v<версия>/<файл> =="
# Версия — из пары или пина каталога: подъём пина не требует нового адреса.
DIST=https://stvor.example.org/dist
setup
ht_hook install STVOR_AGENT_VERSION=4.1.0 STVOR_AGENT_SHA256="$TGZ_SHA" STVOR_AGENT_DIST="$DIST/"; eq "раздача — 0" 0 "$?"
check "раздача — путь по версии" ht_called "^curl .* $DIST/stvor-agent/v4.1.0/stvor-agent_4.1.0_linux_amd64.tar.gz$"
check "раздача — только https, и в редиректе" grep -qF -- "--proto =https --proto-redir =https" "$FAKE/curl.argv"
eq "раздача — запись установленного" "4.1.0 $TGZ_SHA" "$(cat "$S/installed")"
setup
pin 4.1.0 "$TGZ_SHA" "$(printf 'b%.0s' {1..64})"
ht_hook install STVOR_AGENT_DIST="$DIST"; eq "раздача по пину — 0" 0 "$?"
check "раздача по пину — каталог версии пина" ht_called "^curl .* $DIST/stvor-agent/v4.1.0/stvor-agent_4.1.0_linux_amd64.tar.gz$"
setup; printf '%s\n' "$KEY" > "$HT_TMP/dist.key"; printf '%s' "$KEY" > "$FAKE/needle"
ht_hook install STVOR_AGENT_VERSION=4.1.0 STVOR_AGENT_SHA256="$TGZ_SHA" STVOR_AGENT_DIST="$DIST" \
    STVOR_AGENT_AUTH_FILE="$HT_TMP/dist.key"; eq "раздача с ключом — 0" 0 "$?"
check "раздача с ключом — Authorization: Bearer со stdin" grep -qx "Authorization: Bearer $KEY" "$FAKE/curl.headers"
check "раздача с ключом — -H @-" grep -qF -- " -H @- " "$FAKE/curl.argv"
eq "раздача с ключом — ни одного файла с ключом во время curl" "" "$(cat "$FAKE/curl.secret-files" 2>/dev/null)"
check_not "раздача с ключом — не в argv" grep -qF -- "$KEY" "$FAKE/curl.argv"
check_not "раздача с ключом — не в журнале" grep -qF -- "$KEY" "$ROOT/out"
setup
ht_hook install STVOR_AGENT_VERSION=4.1.0 STVOR_AGENT_SHA256="$TGZ_SHA" STVOR_AGENT_DIST="$DIST" STVOR_AGENT_MIRROR="$MIRROR"
check "раздача и зеркало — отказ" test "$?" -ne 0
check "раздача и зеркало — причина" grep -q 'взаимоисключ' "$ROOT/out"
for bad in http://stvor.example.org/dist 'https://stvor.example.org/dist?x=1' 'https://u@stvor.example.org/dist'; do
    ht_hook install STVOR_AGENT_VERSION=4.1.0 STVOR_AGENT_SHA256="$TGZ_SHA" STVOR_AGENT_DIST="$bad"
    check "раздача $bad — отказ" test "$?" -ne 0
    check "раздача $bad — причина" grep -qF 'STVOR_AGENT_DIST' "$ROOT/out"
done
check_not "раздача, отказы — сети не было" ht_called '^curl '
check "раздача, отказы — ничего не поставлено" nothing_installed

echo "== файл главнее раздачи и зеркала: ключи установки из домена cream рядом с tar.gz назначения =="
# Применитель агента передаёт пару, STVOR_AGENT_TARBALL и пустой STVOR_AGENT_MIRROR, а
# STVOR_AGENT_DIST сборки образа cream отдаёт из домена. Меняется источник, не доверие к
# файлу: сумма пары сверяется как всегда.
NEWSUM=""
for h in install upgrade; do
    for other in DIST MIRROR; do
        setup; installed; eq "$h, $other: 4.1.0 поставлен" 0 "$?"
        old="$TGZ_SHA"; make_tgz 4.2.0; NEWSUM="$TGZ_SHA"; cp "$FAKE/tgz" "$ROOT/agent.tar.gz"
        src="$DIST"; [[ "$other" == MIRROR ]] && src="$MIRROR"
        printf '%s\n' "$KEY" > "$HT_TMP/dist.key"; : > "$FAKE/calls"
        # Файл не тот — отказ; раздача не выручает, агент и записи прежние.
        ht_hook "$h" STVOR_AGENT_VERSION=4.2.0 STVOR_AGENT_SHA256="$(printf 'd%.0s' {1..64})" \
            STVOR_AGENT_TARBALL="$ROOT/agent.tar.gz" "STVOR_AGENT_$other=$src"
        check "$h, файл и $other, чужая сумма — отказ" test "$?" -ne 0
        check "$h, файл и $other, чужая сумма — причина" grep -q 'sha256 tar.gz не совпал' "$ROOT/out"
        check "$h, файл и $other, чужая сумма — бинарь прежний" grep -q 'stvor-agent 4.1.0' "$ROOT/usr/bin/stvor-agent"
        eq "$h, файл и $other, чужая сумма — пин прежний" "STVOR_AGENT_VERSION=4.1.0|STVOR_AGENT_SHA256=$old|" "$(apin)"
        ht_hook "$h" STVOR_AGENT_VERSION=4.2.0 STVOR_AGENT_SHA256="$NEWSUM" \
            STVOR_AGENT_TARBALL=/nope/agent.tar.gz "STVOR_AGENT_$other=$src"
        check "$h, файла нет, $other задан — отказ" test "$?" -ne 0
        check "$h, файла нет, $other задан — причина" grep -qF '/nope/agent.tar.gz: файла нет' "$ROOT/out"
        eq "$h, файла нет, $other задан — пин прежний" "STVOR_AGENT_VERSION=4.1.0|STVOR_AGENT_SHA256=$old|" "$(apin)"
        ht_hook "$h" STVOR_AGENT_VERSION=4.2.0 STVOR_AGENT_SHA256="$NEWSUM" \
            STVOR_AGENT_TARBALL="$ROOT/agent.tar.gz" "STVOR_AGENT_$other=$src" STVOR_AGENT_AUTH_FILE="$HT_TMP/dist.key"
        eq "$h, файл и $other — 0" 0 "$?"
        check "$h, файл и $other — строка в журнале" grep -qF "STVOR_AGENT_$other не используется: задан STVOR_AGENT_TARBALL" "$ROOT/out"
        check_not "$h, файл и $other — без сети" ht_called '^curl '
        check "$h, файл и $other — бинарь из файла" grep -q 'stvor-agent 4.2.0' "$ROOT/usr/bin/stvor-agent"
        eq "$h, файл и $other — пин файла" "STVOR_AGENT_VERSION=4.2.0|STVOR_AGENT_SHA256=$NEWSUM|" "$(apin)"
    done
done

echo "== пин каталога: пустой — отказ до сети, полный — по архитектуре =="
setup
pin "" "" ""
ht_hook install; check "пустой пин — отказ" test "$?" -ne 0
check "сообщение о пине" grep -q 'пин каталога неполон' "$ROOT/out"
check_not "до сети" ht_called '^curl '
check "ничего не поставлено" nothing_installed
pin 4.1.0 "$TGZ_SHA" "$(printf 'b%.0s' {1..64})"
ht_hook install STVOR_AGENT_MIRROR="$MIRROR"; eq "пин — 0" 0 "$?"
check "пин назван" grep -q 'пин каталога: 4.1.0' "$ROOT/out"
eq "запись по пину" "4.1.0 $TGZ_SHA" "$(cat "$S/installed")"

echo "== половина пары и неверные значения — отказ до сети =="
setup
ht_hook install STVOR_AGENT_VERSION=4.1.0; check "версия без суммы — отказ" test "$?" -ne 0
ht_hook install STVOR_AGENT_SHA256="$TGZ_SHA"; check "сумма без версии — отказ" test "$?" -ne 0
ht_hook install STVOR_AGENT_VERSION=4.1 STVOR_AGENT_SHA256="$TGZ_SHA"; check "версия не X.Y.Z — отказ" test "$?" -ne 0
ht_hook install STVOR_AGENT_VERSION=4.1.0 STVOR_AGENT_SHA256="$TGZ_SHA" STVOR_AGENT_MIRROR='ftp://x'
check "зеркало не http(s) — отказ" test "$?" -ne 0
ht_hook install STVOR_AGENT_VERSION=4.1.0 STVOR_AGENT_SHA256="$TGZ_SHA" STVOR_AGENT_TARBALL=rel.tar.gz
check "относительный файл — отказ" test "$?" -ne 0
check_not "сети не было" ht_called '^curl '
check "ничего не поставлено" nothing_installed

echo "== sha256 не совпала, нет файла в tar.gz, сеть упала — ничего не поставлено =="
setup
ht_hook install STVOR_AGENT_VERSION=4.1.0 STVOR_AGENT_SHA256="$(printf 'c%.0s' {1..64})" STVOR_AGENT_MIRROR="$MIRROR"
check "чужая сумма — отказ" test "$?" -ne 0
check "сообщение о сумме" grep -q 'sha256 tar.gz не совпал' "$ROOT/out"
check "ничего не поставлено" nothing_installed
make_tgz 4.1.0 "без init.d/stvor-agent-telemetry"
installed; check "нет init телеметрии — отказ" test "$?" -ne 0
check "сообщение называет файл" grep -q 'нет файла init.d/stvor-agent-telemetry' "$ROOT/out"
check "ничего не поставлено" nothing_installed
make_tgz 4.1.0 "без init.d/stvor-agent-apply"
installed; eq "выпуск без применителя (до 4.4.0) — 0" 0 "$?"
check "init агента поставлен" test -x "$ROOT/etc/init.d/stvor-agent"
check "init применителя не появился" test ! -e "$ROOT/etc/init.d/stvor-agent-apply"
setup
make_tgz 4.1.0 "без init.d/stvor-agent-apply"
d="$(mktemp -d "$HT_TMP/tgz.XXXXXX")"; tar -xzf "$FAKE/tgz" -C "$d"
ln -s /bin/sh "$d/init.d/stvor-agent-apply"
tar -czf "$FAKE/tgz" -C "$d" .; TGZ_SHA="$(sha256sum "$FAKE/tgz" | cut -d' ' -f1)"
installed; check "init применителя — ссылка: отказ" test "$?" -ne 0
check "сообщение называет применитель" grep -q 'init.d/stvor-agent-apply' "$ROOT/out"
check "ничего не поставлено" nothing_installed
setup
make_tgz 4.1.0 "без init.d/stvor-agent-connect"
installed; eq "выпуск без службы подключения (до 5.6.0) — 0" 0 "$?"
check "init агента поставлен" test -x "$ROOT/etc/init.d/stvor-agent"
check "init подключения не появился" test ! -e "$ROOT/etc/init.d/stvor-agent-connect"
for kind in link dir; do
    setup
    make_tgz 4.1.0 "без init.d/stvor-agent-connect"
    d="$(mktemp -d "$HT_TMP/tgz.XXXXXX")"; tar -xzf "$FAKE/tgz" -C "$d"
    if [[ "$kind" == link ]]; then ln -s /bin/sh "$d/init.d/stvor-agent-connect"; else mkdir "$d/init.d/stvor-agent-connect"; fi
    tar -czf "$FAKE/tgz" -C "$d" .; TGZ_SHA="$(sha256sum "$FAKE/tgz" | cut -d' ' -f1)"
    installed; check "init подключения — $kind: отказ" test "$?" -ne 0
    check "init подключения — $kind: сообщение называет службу" grep -q 'init.d/stvor-agent-connect' "$ROOT/out"
    check "init подключения — $kind: ничего не поставлено" nothing_installed
    check "init подключения — $kind: init подключения нет" test ! -e "$ROOT/etc/init.d/stvor-agent-connect"
done
make_tgz 4.1.0
: > "$FAKE/curl-fails"
installed; check "сеть упала — отказ" test "$?" -ne 0
check "ничего не поставлено" nothing_installed
check "рабочий каталог убран" test -z "$(ls -A "$ROOT/tmp")"

echo "== обновление: сумма не совпала или файл не взять — агент, запись и пин прежние =="
# Пин и запись снимаются перед заменой файлов, а не до скачивания: не скачалось (нет ключа
# раздачи — 401, нет сети) или сумма чужая — стоит прежний агент, и пин говорит о нём.
setup
installed; eq "4.1.0 — 0" 0 "$?"
sha41="$TGZ_SHA"
make_tgz 4.2.0
ht_hook install STVOR_AGENT_VERSION=4.2.0 STVOR_AGENT_SHA256="$(printf 'd%.0s' {1..64})" STVOR_AGENT_MIRROR="$MIRROR"
check "чужая сумма — отказ" test "$?" -ne 0
check_not "чужая сумма — в пине нет 4.2.0" grep -qs '4.2.0' "$S/installed-pin"
check_not "чужая сумма — в пине нет чужой суммы" grep -qs 'ddddddddd' "$S/installed-pin"
eq "чужая сумма — пин прежний" "STVOR_AGENT_VERSION=4.1.0|STVOR_AGENT_SHA256=$sha41|" "$(apin)"
eq "чужая сумма — запись прежняя" "4.1.0 $sha41" "$(cat "$S/installed")"
check "чужая сумма — прежний бинарь на месте" test -x "$ROOT/usr/bin/stvor-agent"
: > "$FAKE/curl-fails"
ht_hook install STVOR_AGENT_VERSION=4.2.0 STVOR_AGENT_SHA256="$TGZ_SHA" STVOR_AGENT_MIRROR="$MIRROR"
check "сеть упала — отказ" test "$?" -ne 0
eq "сеть упала — пин прежний" "STVOR_AGENT_VERSION=4.1.0|STVOR_AGENT_SHA256=$sha41|" "$(apin)"
eq "сеть упала — запись прежняя" "4.1.0 $sha41" "$(cat "$S/installed")"
# Раздача из домена без версии и ключа (файл секрета сборки — только в сборке), пин
# каталога поднят: upgrade отказывает на скачивании, прежний агент и его пин целы.
pin 4.2.0 "$TGZ_SHA" "$(printf 'b%.0s' {1..64})"
ht_hook upgrade STVOR_AGENT_DIST="$DIST" STVOR_AGENT_AUTH_FILE=/run/secrets/none
check "раздача без ключа, пин поднят — отказ" test "$?" -ne 0
check "раздача без ключа, пин поднят — причина" grep -qF 'не скачался' "$ROOT/out"
eq "раздача без ключа, пин поднят — пин прежний" "STVOR_AGENT_VERSION=4.1.0|STVOR_AGENT_SHA256=$sha41|" "$(apin)"
check "раздача без ключа, пин поднят — бинарь прежний" grep -q 'stvor-agent 4.1.0' "$ROOT/usr/bin/stvor-agent"
# Прежняя пара — без сети: запись говорит правду.
: > "$FAKE/calls"
ht_hook install STVOR_AGENT_VERSION=4.1.0 STVOR_AGENT_SHA256="$sha41" STVOR_AGENT_MIRROR="$MIRROR"
eq "после отказа прежняя пара — 0" 0 "$?"
check_not "после отказа прежняя пара — без сети" ht_called '^curl '
rm -f "$FAKE/curl-fails"
ht_hook install STVOR_AGENT_VERSION=4.2.0 STVOR_AGENT_SHA256="$TGZ_SHA" STVOR_AGENT_MIRROR="$MIRROR"
eq "4.2.0 — 0" 0 "$?"
eq "4.2.0 — pin новый" "STVOR_AGENT_VERSION=4.2.0|STVOR_AGENT_SHA256=$TGZ_SHA|" "$(apin)"
check_not "черновика пина не осталось" bash -c 'compgen -G "$1/.installed-pin.*" >/dev/null' _ "$S"

echo "== замена оборвалась после бинаря — повтор прежней пары ставит её заново, пин верный =="
# Новый бинарь встал, init-скрипт не лёг (sa_die): запись установленного прежней пары
# не должна дать повтору «уже установлен» и пин прежней пары поверх нового бинаря.
setup
installed; eq "4.1.0 — 0" 0 "$?"
sha41="$TGZ_SHA"; cp "$FAKE/tgz" "$FAKE/tgz41"
make_tgz 4.2.0
mv "$ROOT/etc/init.d" "$ROOT/etc/init.d.saved"; : > "$ROOT/etc/init.d"
ht_hook install STVOR_AGENT_VERSION=4.2.0 STVOR_AGENT_SHA256="$TGZ_SHA" STVOR_AGENT_MIRROR="$MIRROR"
check "init-скрипт не лёг — отказ" test "$?" -ne 0
check "фикстура: бинарь уже 4.2.0" grep -q 'stvor-agent 4.2.0' "$ROOT/usr/bin/stvor-agent"
rm -f "$ROOT/etc/init.d"; mv "$ROOT/etc/init.d.saved" "$ROOT/etc/init.d"
check "оборвалось — пина нет" test ! -e "$S/installed-pin"
cp "$FAKE/tgz41" "$FAKE/tgz"; TGZ_SHA="$sha41"
: > "$FAKE/calls"
installed; eq "повтор 4.1.0 — 0" 0 "$?"
check "повтор 4.1.0 — скачан заново" ht_called '^curl '
check "повтор 4.1.0 — бинарь 4.1.0" grep -q 'stvor-agent 4.1.0' "$ROOT/usr/bin/stvor-agent"
eq "повтор 4.1.0 — pin прежней пары" "STVOR_AGENT_VERSION=4.1.0|STVOR_AGENT_SHA256=$sha41|" "$(apin)"

echo "== офлайн: STVOR_AGENT_TARBALL без сети =="
setup
cp "$FAKE/tgz" "$ROOT/agent.tar.gz"
ht_hook install STVOR_AGENT_VERSION=4.1.0 STVOR_AGENT_SHA256="$TGZ_SHA" STVOR_AGENT_TARBALL="$ROOT/agent.tar.gz"
eq "файл — 0" 0 "$?"
check_not "без curl" ht_called '^curl '
check "бинарь на месте" test -x "$ROOT/usr/bin/stvor-agent"

echo "== живая машина: reload-apps метки, обновление перезапускает работающее =="
setup
procd_up
installed; eq "install — 0" 0 "$?"
check "reload-apps teleport-openwrt" ht_called '^cream run teleport-openwrt reload-apps$'
check "вложенный cream — с окружением cream" grep -q '^CREAM_PHASE=live$' "$FAKE/cream.env"
check_not "первая установка — без restart" ht_called '^init .* restart$'
: > "$FAKE/running-stvor-agent"
: > "$FAKE/calls"
make_tgz 4.2.0
ht_hook install STVOR_AGENT_VERSION=4.2.0 STVOR_AGENT_SHA256="$TGZ_SHA" STVOR_AGENT_MIRROR="$MIRROR"
eq "upgrade до 4.2.0 — 0" 0 "$?"
wait
sleep 0.2
check "работающий агент перезапущен" ht_called '^init stvor-agent restart$'
check_not "неработающая телеметрия не стартует" ht_called '^init stvor-agent-telemetry restart$'
check "сказано «было 4.1.0»" grep -q '(было 4.1.0)' "$ROOT/out"
# Обновление агента идёт изнутри попытки: работающий применитель не трогается.
: > "$FAKE/running-stvor-agent-apply"
: > "$FAKE/calls"
make_tgz 4.3.0
ht_hook install STVOR_AGENT_VERSION=4.3.0 STVOR_AGENT_SHA256="$TGZ_SHA" STVOR_AGENT_MIRROR="$MIRROR"
eq "upgrade до 4.3.0 при работающем применителе — 0" 0 "$?"
wait
sleep 0.2
check_not "применитель не перезапущен и не включён" ht_called '^init stvor-agent-apply (restart|stop|start|enable|disable)$'
rm -f "$FAKE/running-stvor-agent-apply"
# Переустановка посреди подключения: служба подключения включена (ссылка в rc.d) и
# работает — скрипт заменяется переименованием, ссылка и экземпляр не трогаются.
mkdir -p "$ROOT/etc/rc.d" "$ROOT/opt/stvor-agent/connect"
ln -s ../init.d/stvor-agent-connect "$ROOT/etc/rc.d/S99stvor-agent-connect"
echo '{"step":"join"}' > "$ROOT/opt/stvor-agent/connect/state.json"
: > "$FAKE/running-stvor-agent-connect"; : > "$FAKE/enabled-stvor-agent-connect"
: > "$FAKE/calls"
make_tgz 4.4.0
ht_hook install STVOR_AGENT_VERSION=4.4.0 STVOR_AGENT_SHA256="$TGZ_SHA" STVOR_AGENT_MIRROR="$MIRROR"
eq "upgrade до 4.4.0 посреди подключения — 0" 0 "$?"
wait
sleep 0.2
check_not "служба подключения не тронута при обновлении" ht_called '^init stvor-agent-connect '
eq "ссылка rc.d подключения на месте" ../init.d/stvor-agent-connect "$(readlink "$ROOT/etc/rc.d/S99stvor-agent-connect")"
eq "init подключения обновлён, 0755" -rwxr-xr-x "$(mode "$ROOT/etc/init.d/stvor-agent-connect")"
check "состояние подключения на месте" test -f "$ROOT/opt/stvor-agent/connect/state.json"
rm -f "$FAKE/running-stvor-agent-connect" "$FAKE/enabled-stvor-agent-connect"
check "токен меток на месте" grep -q "token=$TOKEN" "$ROOT/etc/stvor-agent/token"
setup
procd_up
HT_PHASE=build installed; eq "фаза build — 0" 0 "$?"
check_not "фаза build — без reload-apps" ht_called '^cream '

echo "== пользователь уже есть — не трогается и при remove =="
setup
printf 'stvor-telemetry:x:900:\n' >> "$ROOT/etc/group"
printf 'stvor-telemetry:x:900:900::/var:/bin/false\n' >> "$ROOT/etc/passwd"
installed; eq "install — 0" 0 "$?"
check "маркера нет" test ! -e "$S/user-created"
ht_hook remove; eq "remove — 0" 0 "$?"
check "чужой пользователь остался" grep -q '^stvor-telemetry:x:900:' "$ROOT/etc/passwd"

echo "== была только группа — пользователь создаётся, но remove их не снимает =="
setup
printf 'stvor-telemetry:x:901:\n' >> "$ROOT/etc/group"
installed; eq "install — 0" 0 "$?"
check "пользователь создан" grep -q '^stvor-telemetry:x:[0-9]*:901:' "$ROOT/etc/passwd"
check "маркера нет" test ! -e "$S/user-created"
ht_hook remove; eq "remove — 0" 0 "$?"
check "чужая группа осталась" grep -q '^stvor-telemetry:x:901:' "$ROOT/etc/group"

echo "== та же пара, но init-скрипт пропал — ставится заново =="
setup
installed
rm -f "$ROOT/etc/init.d/stvor-agent-telemetry"
: > "$FAKE/calls"
installed; eq "install — 0" 0 "$?"
check "скачано заново" ht_called '^curl '
check "init телеметрии вернулся" test -x "$ROOT/etc/init.d/stvor-agent-telemetry"

echo "== remove: disable, службы, файлы, токены, состояние, пользователь, метка =="
setup
procd_up
installed
mkdir -p "$ROOT/opt/stvor-agent/telemetry" "$ROOT/var/run/stvor-agent-telemetry"
echo id > "$ROOT/opt/stvor-agent/machine-id"
echo t > "$ROOT/etc/stvor-agent-telemetry/token"
: > "$FAKE/calls"
ht_hook remove; eq "remove — 0" 0 "$?"
check "stvor-agent disable" ht_called '^agent disable$'
check "служба остановлена" ht_called '^init stvor-agent stop$'
check "служба выключена" ht_called '^init stvor-agent disable$'
check "телеметрия выключена" ht_called '^init stvor-agent-telemetry disable$'
check "применитель остановлен" ht_called '^init stvor-agent-apply stop$'
check "применитель выключен" ht_called '^init stvor-agent-apply disable$'
check "служба подключения остановлена" ht_called '^init stvor-agent-connect stop$'
check "служба подключения выключена" ht_called '^init stvor-agent-connect disable$'
# Подключение не идёт дальше, пока агент выключается: остановлено до stvor-agent disable;
# выключается вместе с остальными, после выхода процессов stvor-telemetry.
first(){ grep -nE -- "$1" "$FAKE/calls" | head -n 1 | cut -d: -f1; }
check "служба подключения остановлена до stvor-agent disable" test "$(first '^init stvor-agent-connect stop$')" -lt "$(first '^agent disable$')"
for p in usr/bin/stvor-agent etc/init.d/stvor-agent etc/init.d/stvor-agent-apply etc/init.d/stvor-agent-connect etc/init.d/stvor-agent-telemetry etc/stvor-agent \
    etc/stvor-agent-telemetry opt/stvor-agent var/run/stvor-agent-telemetry \
    etc/cream/teleport-openwrt/command-labels.d/stvor_agent; do
    check "снято /$p" test ! -e "$ROOT/$p"
done
check_not "пользователь снят" grep -q '^stvor-telemetry:' "$ROOT/etc/passwd"
check_not "группа снята" grep -q '^stvor-telemetry:' "$ROOT/etc/group"
check_not "shadow очищен" grep -q '^stvor-telemetry:' "$ROOT/etc/shadow"
check "root на месте" grep -q '^root:' "$ROOT/etc/passwd"
check "метка снята с узла: reload-apps" ht_called '^cream run teleport-openwrt reload-apps$'
check "запись установленного снята" test ! -e "$S/installed"
check "пин снят" test ! -e "$S/installed-pin"

echo "== remove: применитель работает или включён — отказ, ничего не снято; иначе — снимается =="
# check_kept: отказ и ничего не снято.
check_kept(){
    check "$1 — отказ" test "$2" -ne 0
    check "$1 — сообщение о попытке и выход" grep -q 'идёт попытка применения.*stvor-agent-apply stop' "$ROOT/out"
    check_not "$1 — агент не выключен" ht_called '^agent disable$'
    check_not "$1 — службы не остановлены" ht_called '^init .* (stop|disable)$'
    for p in usr/bin/stvor-agent etc/init.d/stvor-agent etc/init.d/stvor-agent-apply opt/stvor-agent/apply/plan.json; do
        check "$1 — на месте /$p" test -e "$ROOT/$p"
    done
}
setup
procd_up
installed
mkdir -p "$ROOT/opt/stvor-agent/apply"; echo '{}' > "$ROOT/opt/stvor-agent/apply/plan.json"
: > "$FAKE/running-stvor-agent-apply"
: > "$FAKE/calls"
ht_hook remove; check_kept "работает" "$?"
rm -f "$FAKE/running-stvor-agent-apply"; : > "$FAKE/enabled-stvor-agent-apply"
: > "$FAKE/calls"
ht_hook remove; check_kept "включён" "$?"
rm -f "$FAKE/enabled-stvor-agent-apply"
: > "$FAKE/calls"
ht_hook remove; eq "plan.json без работающего и включённого применителя — 0" 0 "$?"
check "предупреждение о брошенной попытке" grep -q 'предупреждение: .*plan.json.*снимается' "$ROOT/out"
check "применитель остановлен" ht_called '^init stvor-agent-apply stop$'
check "снято /opt/stvor-agent" test ! -e "$ROOT/opt/stvor-agent"
setup
installed
: > "$FAKE/disable-fails"
ht_hook remove; eq "disable упал — remove всё равно 0" 0 "$?"
check "предупреждение" grep -q 'stvor-agent disable не прошёл' "$ROOT/out"
check "токен снят" test ! -e "$ROOT/etc/stvor-agent"
ht_hook remove; eq "повтор remove на пустом — 0" 0 "$?"

echo "== права состояния: восстановленный буфер пересоздаётся, содержимое root не трогает =="
# Восстановленное (keep.d 1.1.0, резервная копия) приходит 0:0 0755: служба телеметрии
# (stvor-telemetry) падала с permission denied. Дерево — пользователя: жёсткая ссылка
# или симлинк в буфере на файл root не должны отдать этот файл пользователю.
T="opt/stvor-agent/telemetry"
spoil_state(){
    local t="$ROOT/$T"
    mkdir -p "$t/buffer/q"
    chmod 0755 "$t" "$t/buffer" "$t/buffer/q"
    echo seg > "$t/buffer/q/0001"
    echo marker > "$t/token-rejected"
    echo 'root:secret' > "$ROOT/etc/root-file"; chmod 0600 "$ROOT/etc/root-file"
    ln -f "$ROOT/etc/root-file" "$t/buffer/hard"
    ln -sfn "$ROOT/etc/root-file" "$t/buffer/soft"
    echo id > "$ROOT/opt/stvor-agent/machine-id"; chmod 0600 "$ROOT/opt/stvor-agent/machine-id"
    rm -f "$FAKE/chown.argv"
}
owned(){ grep -qx -- "$1" "$FAKE/chown.argv"; }
check_reset(){
    local t="$ROOT/$T"
    eq "$1: telemetry 0700" drwx------ "$(mode "$t")"
    eq "$1: новый пустой buffer 0700" "drwx------ " "$(mode "$t/buffer") $(ls -A "$t/buffer")"
    eq "$1: machine-id 0640" -rw-r----- "$(mode "$ROOT/opt/stvor-agent/machine-id")"
    check "$1: machine-id root:stvor-telemetry" owned "0:stvor-telemetry -- $ROOT/opt/stvor-agent/machine-id"
    eq "$1: файл root цел" "-rw------- root:secret" "$(mode "$ROOT/etc/root-file") $(cat "$ROOT/etc/root-file")"
    check_not "$1: файл root не перевладевается" grep -q 'root-file' "$FAKE/chown.argv"
    check_not "$1: содержимое буфера не перевладевается" grep -q -- "$t/buffer/" "$FAKE/chown.argv"
    check_not "$1: без chown -R и -h" grep -qE -- '(^| )-[Rh]( |$)' "$FAKE/chown.argv"
    check "$1: маркер агента в telemetry остался" test -f "$t/token-rejected"
    check "$1: корзины не осталось" test -z "$(find "$ROOT/opt/stvor-agent" -maxdepth 1 -name '.trash.*')"
    # Порядок: telemetry закрыт root, buffer создан и отдан, telemetry отдан последним.
    eq "$1: chown по порядку" "0:0 -- $t
stvor-telemetry:stvor-telemetry -- $t/buffer
stvor-telemetry:stvor-telemetry -- $t" "$(grep -- " $t" "$FAKE/chown.argv")"
}
setup
installed
spoil_state
installed
eq "повторная установка — 0" 0 "$?"
check_reset "переустановка"
check "сказано о пересоздании" grep -q 'буфер телеметрии пересоздаётся' "$ROOT/out"
spoil_state
: > "$FAKE/calls"
ht_hook configure; eq "configure — 0" 0 "$?"
check_reset "configure"
check_not "configure — без сети" ht_called '^curl '
check_not "configure без procd — службы не трогаются" ht_called '^init '

echo "== права токенов и состояния после sysupgrade: каталоги tar 0755 — снова как пишет агент =="
# sysupgrade архивирует только файлы: каталоги токенов tar создаёт заново 0755 root, а
# агент не принимает токен в каталоге шире 0700. Права чинят install и configure;
# ссылки не разыменовываются (файл root по ссылке не меняется).
spoil_secrets(){
    local h="$ROOT/opt/stvor-agent"
    mkdir -p "$ROOT/etc/stvor-agent-telemetry" "$h"
    chmod 0755 "$ROOT/etc/stvor-agent" "$ROOT/etc/stvor-agent-telemetry" "$h"
    printf 'url=https://stvor.example.org/robot-api\ntoken=t\n' > "$ROOT/etc/stvor-agent-telemetry/token"
    echo '{"schema":1}' > "$h/state.json"; echo fp > "$h/telemetry-token.src"; echo '{"schema":1}' > "$h/last-good.json"
    echo key > "$ROOT/etc/stvor-agent/robot.key"; echo next > "$ROOT/etc/stvor-agent/robot.key.next"
    echo roots > "$ROOT/etc/stvor-agent/roots.pem"; chmod 0600 "$ROOT/etc/stvor-agent/roots.pem"
    chmod 0644 "$ROOT/etc/stvor-agent/robot.key" "$ROOT/etc/stvor-agent/robot.key.next"
    chmod 0644 "$ROOT/etc/stvor-agent/token" "$ROOT/etc/stvor-agent-telemetry/token" "$h/state.json" "$h/telemetry-token.src" "$h/last-good.json"
    rm -f "$FAKE/chown.argv"
}
check_secrets(){
    local h="$ROOT/opt/stvor-agent"
    eq "$1: /etc/stvor-agent 0700" drwx------ "$(mode "$ROOT/etc/stvor-agent")"
    check "$1: /etc/stvor-agent root" owned "0:0 -- $ROOT/etc/stvor-agent"
    eq "$1: токен меток 0600" -rw------- "$(mode "$ROOT/etc/stvor-agent/token")"
    check "$1: токен меток root" owned "0:0 -- $ROOT/etc/stvor-agent/token"
    for f in robot.key robot.key.next; do
        eq "$1: $f 0600" -rw------- "$(mode "$ROOT/etc/stvor-agent/$f")"
        check "$1: $f root" owned "0:0 -- $ROOT/etc/stvor-agent/$f"
    done
    eq "$1: roots.pem 0644" -rw-r--r-- "$(mode "$ROOT/etc/stvor-agent/roots.pem")"
    eq "$1: /etc/stvor-agent-telemetry 0750" drwxr-x--- "$(mode "$ROOT/etc/stvor-agent-telemetry")"
    eq "$1: токен телеметрии 0640" -rw-r----- "$(mode "$ROOT/etc/stvor-agent-telemetry/token")"
    check "$1: токен телеметрии root:stvor-telemetry" owned "0:stvor-telemetry -- $ROOT/etc/stvor-agent-telemetry/token"
    for f in state.json telemetry-token.src last-good.json; do
        eq "$1: $f 0600" -rw------- "$(mode "$h/$f")"
        check "$1: $f root" owned "0:0 -- $h/$f"
    done
    eq "$1: токен меток цел" "token=$TOKEN" "$(sed -n 2p "$ROOT/etc/stvor-agent/token")"
}
setup
installed
spoil_secrets
installed; eq "переустановка после sysupgrade — 0" 0 "$?"
check_secrets "переустановка"
spoil_secrets
ht_hook configure; eq "configure после sysupgrade — 0" 0 "$?"
check_secrets "configure"
# Ссылка вместо файла: не разыменовывается, файл root не меняется.
setup
installed
echo 'root:secret' > "$ROOT/etc/root-file"; chmod 0644 "$ROOT/etc/root-file"
rm -f "$ROOT/opt/stvor-agent/state.json"; ln -s "$ROOT/etc/root-file" "$ROOT/opt/stvor-agent/state.json"
rm -f "$FAKE/chown.argv"
ht_hook configure; eq "configure со ссылкой — 0" 0 "$?"
eq "файл root по ссылке не тронут" -rw-r--r-- "$(mode "$ROOT/etc/root-file")"
check_not "файл root не перевладевается" grep -q 'state.json\|root-file' "$FAKE/chown.argv"

echo "== права состояния: живая машина — служба телеметрии остановлена и запущена вновь =="
setup
procd_up
installed
spoil_state
: > "$FAKE/running-stvor-agent-telemetry"
: > "$FAKE/calls"
ht_hook configure; eq "configure — 0" 0 "$?"
wait
sleep 0.2
check "телеметрия остановлена" ht_called '^init stvor-agent-telemetry stop$'
check "телеметрия запущена" ht_called '^init stvor-agent-telemetry start$'
check_reset "живая машина"

echo "== права состояния: процессы пользователя не завершились — ничего не трогается =="
setup
installed
spoil_state
mkdir -p "$ROOT/proc/4242"
printf 'Name:\tstvor-agent\nUid:\t32768\t32768\t32768\t32768\n' > "$ROOT/proc/4242/status"
ht_fake sleep
ht_hook configure; check "configure — отказ" test "$?" -ne 0
check "сказано о процессах" grep -q 'процессы stvor-telemetry не завершились' "$ROOT/out"
check "буфер на месте" test -f "$ROOT/$T/buffer/q/0001"
check_not "telemetry не трогался" grep -q -- " $ROOT/$T" "$FAKE/chown.argv"

echo "== права состояния: дерево уже пользователя — не трогается =="
setup
printf 'stvor-telemetry:x:%s:\n' "$(id -g)" >> "$ROOT/etc/group"
printf 'stvor-telemetry:x:%s:%s::/var:/bin/false\n' "$(id -u)" "$(id -g)" >> "$ROOT/etc/passwd"
installed
mkdir -p "$ROOT/$T/buffer/q"; chmod 0700 "$ROOT/$T" "$ROOT/$T/buffer" "$ROOT/$T/buffer/q"
echo seg > "$ROOT/$T/buffer/q/0001"
rm -f "$FAKE/chown.argv"
ht_hook configure; eq "configure — 0" 0 "$?"
check "буфер сохранён" test -f "$ROOT/$T/buffer/q/0001"
check_not "telemetry не трогался" grep -q -- " $ROOT/$T" "$FAKE/chown.argv"
check_not "без сообщения о пересоздании" grep -q 'пересоздаётся' "$ROOT/out"

echo "== configure до install: пользователя нет — ничего =="
setup
rm -f "$FAKE/chown.argv"
ht_hook configure; eq "configure до install (нет пользователя) — 0" 0 "$?"
check "configure до install — сказано" grep -q 'пользователя stvor-telemetry нет' "$ROOT/out"
check "configure до install — chown не звался" test ! -e "$FAKE/chown.argv"

echo "== состояние подключения: install и configure не трогают /opt/stvor-agent/connect =="
# connect/ (0700 root) — код, секрет Teleport и шаг подключения; права ведёт агент.
setup
installed
C="$ROOT/opt/stvor-agent/connect"
mkdir -p "$C"; chmod 0700 "$C"
echo '{"step":"claim"}' > "$C/state.json"; echo code > "$C/code"; chmod 0600 "$C/state.json" "$C/code"
rm -f "$FAKE/chown.argv"
ht_hook configure; eq "configure с connect/ — 0" 0 "$?"
installed; eq "повтор install с connect/ — 0" 0 "$?"
eq "connect/ 0700" drwx------ "$(mode "$C")"
eq "connect/state.json 0600" -rw------- "$(mode "$C/state.json")"
eq "connect/code 0600" -rw------- "$(mode "$C/code")"
check_not "connect/ не перевладевается" grep -q -- "/opt/stvor-agent/connect" "$FAKE/chown.argv"

echo "== remove: дерево пользователя — через закрытую корзину, после выхода его процессов =="
setup
procd_up
installed
mkdir -p "$ROOT/opt/stvor-agent/telemetry/buffer" "$ROOT/var/run/stvor-agent-telemetry"
echo 'root:secret' > "$ROOT/etc/root-file"
ln -sfn "$ROOT/etc" "$ROOT/opt/stvor-agent/telemetry/buffer/etc"
ln -f "$ROOT/etc/root-file" "$ROOT/opt/stvor-agent/telemetry/buffer/hard"
ht_hook remove; eq "remove — 0" 0 "$?"
check "файл root цел" grep -qx 'root:secret' "$ROOT/etc/root-file"
check "каталог /etc цел" test -f "$ROOT/etc/passwd"
check "/opt/stvor-agent снят" test ! -e "$ROOT/opt/stvor-agent"
check "корзин в /opt нет" test -z "$(find "$ROOT/opt" -maxdepth 1 -name '.stvor-agent-trash.*')"
check "корзин в /var/run нет" test -z "$(find "$ROOT/var/run" -maxdepth 1 -name '.stvor-agent-trash.*')"
check "stop раньше disable" test "$(grep -n '^init stvor-agent-telemetry stop$' "$FAKE/calls" | cut -d: -f1)" \
    -lt "$(grep -n '^init stvor-agent-telemetry disable$' "$FAKE/calls" | cut -d: -f1)"

echo "== remove: процессы stvor-telemetry не выходят — отказ, ничего не снято =="
setup
procd_up
installed
mkdir -p "$ROOT/opt/stvor-agent/telemetry/buffer" "$ROOT/proc/4242"
printf 'Name:\tstvor-agent\nUid:\t32768\t32768\t32768\t32768\n' > "$ROOT/proc/4242/status"
ht_fake sleep
: > "$FAKE/calls"
ht_hook remove; check "remove — отказ" test "$?" -ne 0
check "сказано о процессах" grep -q 'процессы stvor-telemetry не завершились — ничего не снято' "$ROOT/out"
check "службы остановлены" ht_called '^init stvor-agent-telemetry stop$'
check "служба подключения остановлена" ht_called '^init stvor-agent-connect stop$'
check_not "службы не выключены" ht_called '^init .* disable$'
for p in usr/bin/stvor-agent etc/init.d/stvor-agent etc/init.d/stvor-agent-telemetry opt/stvor-agent/telemetry/buffer; do
    check "осталось /$p" test -e "$ROOT/$p"
done
check "пользователь остался" grep -q '^stvor-telemetry:' "$ROOT/etc/passwd"
check "запись установленного осталась" test -e "$S/installed"
rm -r -f "$ROOT/proc/4242"
ht_hook remove; eq "процессы ушли — повтор remove 0" 0 "$?"
check "теперь снято" test ! -e "$ROOT/opt/stvor-agent"

echo "== действие status: блок telemetry в stvor-agent status --json =="
status_doc(){
    {
        printf '{\n  "schema": 1,\n  "version": "4.1.0",\n  "service": "%s",\n  "enabled": %s,\n  "token": "ok",\n' "$2" "$1"
        printf '  "restart": {\n    "attempts": 0,\n    "paused_until": null\n  }'
        [[ -z "${3:-}" ]] || printf ',\n  "telemetry": {\n    "service": "%s",\n    "token": "%s",\n    "buffer": null\n  }' "$3" "$4"
        printf '\n}\n'
    } > "$FAKE/status.json"
}
# st: eval only over this file's own literal expressions, never outside input.
st(){ python3 -c 'import json, sys; d = json.load(open(sys.argv[1])); v = eval(sys.argv[2], {"d": d}); print(v if isinstance(v, str) else json.dumps(v))' "$ROOT/out" "$1"; }
setup
installed
status_doc true active active ok
ht_action status; eq "здоров — 0" 0 "$?"
eq "здоров — healthy, проблем нет, документ внутри" 'true [] 4.1.0' "$(st 'd["healthy"]') $(st 'd["problems"]') $(st 'd["agent"]["version"]')"
status_doc true active inactive absent
ht_action status; eq "телеметрия не работает — 1" 1 "$?"
eq "проблемы телеметрии" '["telemetry.service:inactive", "telemetry.token:absent"]' "$(st 'd["problems"]')"
status_doc false inactive active ok; echo 1 > "$FAKE/status-rc"
ht_action status; eq "агент не включён — 1" 1 "$?"
eq "проблемы агента" '["agent.enabled:false", "agent.service:inactive"]' "$(st 'd["problems"]')"
setup
ht_action status; eq "агента нет — 1" 1 "$?"
eq "not_installed" '["agent.not_installed"] null' "$(st 'd["problems"]') $(st 'd["agent"]')"

echo "== apply: перезапуск работающих фоном, без procd — ничего =="
setup
installed
: > "$FAKE/calls"
ht_hook apply; eq "apply без procd — 0" 0 "$?"
check_not "без procd — без restart" ht_called 'restart'
procd_up
: > "$FAKE/running-stvor-agent"
: > "$FAKE/running-stvor-agent-telemetry"
ht_hook apply STVOR_AGENT_INTERVAL=120; eq "apply — 0" 0 "$?"
wait
sleep 0.2
check "агент перезапущен" ht_called '^init stvor-agent restart$'
check "телеметрия перезапущена" ht_called '^init stvor-agent-telemetry restart$'
HT_PHASE=build ht_hook apply; eq "apply в build — 0" 0 "$?"
check "apply в build — сказано" grep -q 'фаза build' "$ROOT/out"

ht_done
