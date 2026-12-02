#!/usr/bin/env bash
# shellcheck disable=SC2016  # literal $… in fakes is the test data
# Тесты расширения teleport (cream/v1): join без сети при первой загрузке
# (сеть — ждать, отказ кластера — не повторять), файлы состояния 0600,
# стирание секрета первого входа, тик повтора (join-retry), идемпотентность,
# блокировка cream вместо своей, status, render, хуки install/upgrade/remove/
# apply — на подменённом корне (CREAM_ROOT) с поддельными systemctl,
# journalctl, curl, teleport, dpkg и cream. root, systemd и сеть не нужны.
#
# Перенос stvor-agent tests/test-join.sh (3.x) на пути и имена cream: действия
# зовутся напрямую (actions/<имя>) с окружением, которое дал бы `cream run`;
# поддельный `cream set` пишет файл домена и журнал вызовов.
#
#   extensions/debian/teleport/tests/test-join.sh     код 0 — все проверки прошли

set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$(dirname "$HERE")"
REPO="$(cd "$SRC/../../.." && pwd)"

TMP="$(mktemp -d)"
PWN_DIR=""
trap 'rm -r -f -- "$TMP" ${PWN_DIR:+"$PWN_DIR"}' EXIT
# The extension as cream gets it: the shared core lib/teleport-core.sh laid into
# files/ (tools/stage-catalog.sh); the tree in git stays without it.
EXT="$("$REPO/tools/stage-catalog.sh" --ext "$SRC" "$TMP/staged")" || { echo "FAIL: stage-catalog" >&2; exit 1; }
# The library of the extension: its layer and the core (static checks read both).
LIB=("$EXT/files/teleport.sh" "$EXT/files/teleport-core.sh")

pass=0; fail=0
ok(){ pass=$((pass + 1)); }
# fd 3: the real stderr — a check called with 2>/dev/null must still report.
exec 3>&2
bad(){ fail=$((fail + 1)); echo "FAIL: $*" >&3; }
check(){ local what="$1"; shift; if "$@"; then ok; else bad "$what"; fi; }
check_not(){ local what="$1"; shift; if "$@"; then bad "$what"; else ok; fi; }
eq(){ local what="$1" want="$2" got="$3"; if [[ "$want" == "$got" ]]; then ok; else bad "$what: ждали [$want], получили [$got]"; fi; }
has(){ if grep -qF -- "$2" <<< "$3"; then ok; else bad "$1: нет [$2] в [$3]"; fi; }

SECRET='Zk3_q9-RobotSecret-0123456789abcdef'
JOIN_TOKEN='abcdefgh1-join-token'
PROXY=teleport.example.org:443
# The arguments of the firstboot line of Stvor, as is (ruling РТ1: one secret
# on stdin, TELEPORT_TOKEN — the bound_keypair token name).
STVOR_ARGS=(TELEPORT_PROXY="$PROXY" TELEPORT_JOIN_METHOD=bound_keypair TELEPORT_TOKEN=robot-lab-1
            TELEPORT_REGISTRATION_SECRET=- TELEPORT_ENV=dev TELEPORT_NODENAME=lab-1
            TELEPORT_LABELS=space=sp-0123abcd)

# ---------------------------------------------------------------------------
# Scratch root and fakes
# ---------------------------------------------------------------------------
# FAKE: switches and logs of the fakes.
#   net          curl: a code (6 DNS, 7 connect, 28 timeout, 60 TLS), "up" or
#                "html" (200 without server_version: a captive portal)
#   agent        what `systemctl start teleport.service` does:
#                  join   — the agent registers (host_uuid appears)
#                  refuse — the agent logs a refusal (journal.refuse)
#                  hang   — the agent logs a network error and keeps trying
#                  fail   — the start fails
#   active       exists — teleport.service is active
#   find         the body of /webapi/find with net=up (default: server 18.10.0)
#   journal      what journalctl prints
#   tarball      what curl -o downloads; cdn.sha256 — the .sha256 of the CDN
#   *.log        every call of systemctl, curl, cream, flock; ps.log — `ps`
#                snapshots taken by the fake teleport
BASE_PATH="$PATH"
new_root(){
    ROOT="$(mktemp -d "$TMP/root.XXXXXX")"
    FAKE="$ROOT/fake"
    mkdir -p "$ROOT/bin" "$FAKE" "$ROOT/opt/cream/ext" "$ROOT/usr/local/bin" \
        "$ROOT/etc/cream/teleport" "$ROOT/var/lib/cream/ext/teleport"
    cp -a "$EXT" "$ROOT/opt/cream/ext/teleport"
    rm -r -f -- "$ROOT/opt/cream/ext/teleport/tests"
    fake_teleport 18.10.0 "$ROOT/usr/local/bin/teleport"
    echo 7 > "$FAKE/net"
    echo join > "$FAKE/agent"
    cat > "$FAKE/curlcfg" <<'EOF'
#!/usr/bin/env bash
# curl -K -: the config on stdin into $FAKE/curl.config; its header and proxy
# values, unquoted (\c -> c), into $FAKE/curl.headers and $FAKE/curl.proxy. A quote
# not escaped inside a value — curl would end the string there: the line goes to
# $FAKE/curl.config-bad.
unq(){
    local s="$1" o="" i c
    for (( i = 0; i < ${#s}; i++ )); do
        c="${s:i:1}"
        if [[ "$c" == '\' ]]; then
            i=$((i + 1)); c="${s:i:1}"
        elif [[ "$c" == '"' ]]; then
            printf '%s\n' "$s" >> "$FAKE/curl.config-bad"
        fi
        o+="$c"
    done
    printf '%s\n' "$o"
}
while IFS= read -r l || [[ -n "$l" ]]; do
    printf '%s\n' "$l" >> "$FAKE/curl.config"
    case "$l" in
        'header = "'*'"') v="${l#'header = "'}"; unq "${v%'"'}" >> "$FAKE/curl.headers" ;;
        'proxy = "'*'"') v="${l#'proxy = "'}"; unq "${v%'"'}" >> "$FAKE/curl.proxy" ;;
    esac
done
EOF
    cat > "$ROOT/bin/curl" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == --version ]]; then
    [[ -f "$FAKE/curl.version.fail" ]] && exit 2
    if [[ -f "$FAKE/curl.version.raw" ]]; then cat "$FAKE/curl.version.raw"; exit 0; fi
    echo "curl $(cat "$FAKE/curl.version" 2>/dev/null || echo 8.5.0) (x86_64-pc-linux-gnu) libcurl"; exit 0
fi
echo "$*" >> "$FAKE/curl.log"
# $FAKE/needle: a secret; the files under the root holding it while curl runs.
if [[ -f "$FAKE/needle" ]]; then
    { grep -rlF --exclude-dir=fake -f "$FAKE/needle" -- "$(dirname "$FAKE")" || true; } >> "$FAKE/curl.secret-files"
fi
prev=""; for a in "$@"; do
    [[ "$prev" == -H && "$a" == @* ]] && cat "${a#@}" >> "$FAKE/curl.headers"
    [[ "$prev" == -K && "$a" == - ]] && FAKE="$FAKE" bash "$FAKE/curlcfg"
    prev="$a"
done
env | grep -iE '^(https?|all|no)_proxy=' >> "$FAKE/curl.env"
# $FAKE/needle in the environment of curl — a leak (the key of a cream source).
if [[ -f "$FAKE/needle" ]] && env | grep -qF -f "$FAKE/needle"; then echo curl >> "$FAKE/env-leak"; fi
# -w '%{http_code}' — the probe of a cream source base: the code of $FAKE/http-code
# (none — 302, the redirect to the signed link), nothing written.
for a in "$@"; do
    if [[ "$a" == -w ]]; then printf '%s' "$(cat "$FAKE/http-code" 2>/dev/null || echo 302)"; exit 0; fi
done
out=""; prev=""
for a in "$@"; do [[ "$prev" == -o ]] && out="$a"; prev="$a"; done
if [[ -n "$out" ]]; then
    [[ -f "$FAKE/tarball" ]] || exit 22
    # -C - continues the partial file; without it the file starts over. While
    # $FAKE/cuts > 0 a call writes half of what is left and fails as a cut
    # HTTP/2 stream (92).
    # $FAKE/norange: the server ignores ranges — a resume of a partial file is 33.
    if [[ -f "$FAKE/norange" && " $* " == *" -C - "* && -s "$out" ]]; then
        echo "norange" >> "$FAKE/curl.log"; exit 33
    fi
    [[ " $* " == *" -C - "* && -f "$out" ]] || : > "$out"
    have="$(stat -c %s "$out")"; total="$(stat -c %s "$FAKE/tarball")"
    cuts="$(cat "$FAKE/cuts" 2>/dev/null || echo 0)"
    if (( cuts > 0 )); then
        echo $((cuts - 1)) > "$FAKE/cuts"
        # $FAKE/token.next, $FAKE/roots.next: the agent writes its access token, its
        # pinned roots while this call runs.
        if [[ -f "$FAKE/token.next" ]]; then
            mkdir -p "$CREAM_ROOT/run/stvor-agent"
            cp -- "$FAKE/token.next" "$CREAM_ROOT/run/stvor-agent/access-token"
        fi
        if [[ -f "$FAKE/roots.next" ]]; then
            cp -- "$FAKE/roots.next" "$CREAM_ROOT/etc/stvor-agent/roots.pem"
        fi
        tail -c +$((have + 1)) "$FAKE/tarball" | head -c $(( (total - have) / 2 )) >> "$out"; exit 92
    fi
    tail -c +$((have + 1)) "$FAKE/tarball" >> "$out"; exit 0
fi
if [[ "${!#}" == *.sha256 ]]; then
    [[ -f "$FAKE/cdn.sha256" ]] || exit 22
    echo "$(cat "$FAKE/cdn.sha256")  teleport.tar.gz"; exit 0
fi
net="$(cat "$FAKE/net")"
if [[ "$net" == up ]]; then
    if [[ -f "$FAKE/find" ]]; then cat "$FAKE/find"; else echo '{"server_version":"18.10.0"}'; fi
    exit 0
fi
if [[ "$net" == html ]]; then echo '<html>captive portal</html>'; exit 0; fi
exit "$net"
EOF
    cat > "$ROOT/bin/journalctl" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$FAKE/journalctl.log"
cat "$FAKE/journal" 2>/dev/null
exit 0
EOF
    cat > "$ROOT/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$FAKE/systemctl.log"
args=" $* "
case "${1:-}" in
    is-active)
        [[ "${2:-}" == --quiet ]] && shift
        if [[ "${2:-}" == teleport.service ]]; then [[ -f "$FAKE/active" ]]; exit; fi
        echo active; exit 0 ;;
    is-enabled) echo disabled; exit 1 ;;
    show) exit 0 ;;
    start)
        [[ "$args" == *" teleport.service "* ]] || exit 0
        case "$(cat "$FAKE/agent")" in
            fail) exit 1 ;;
            join) mkdir -p "$CREAM_ROOT/var/lib/teleport"
                  echo 55555555-6666 > "$CREAM_ROOT/var/lib/teleport/host_uuid" ;;
            refuse) cp "$FAKE/journal.refuse" "$FAKE/journal" ;;
            hang) printf '%s\n' 'ERRO Failed to establish connection to cluster. identity:Instance error:[dial tcp 10.0.0.1:443: connect: connection refused]' > "$FAKE/journal" ;;
        esac
        touch "$FAKE/active" ;;
    stop) [[ "$args" == *" teleport.service "* ]] && rm -f "$FAKE/active" ;;
    disable) [[ "$args" == *" --now "* && "$args" == *" teleport.service "* ]] && rm -f "$FAKE/active" ;;
esac
exit 0
EOF
    # cream: only `set` is used by the extension. It writes the domain file
    # in the grammar of cream (bare or "…" with \" \\) and logs argv and the
    # inherited lock descriptor; KEY=- reads stdin (one trailing newline off).
    cat > "$ROOT/bin/cream" <<'EOF'
#!/usr/bin/env bash
printf 'cream %s lock_fd=%s\n' "$*" "${CREAM_LOCK_FD:-}" >> "$FAKE/cream.log"
[[ "${1:-}" == set ]] || { echo "fake cream: ${1:-} не поддержан" >&2; exit 64; }
shift
while [[ "${1:-}" == --* ]]; do shift; done
[[ "${1:-}" == teleport ]] || exit 66
shift
conf="$CREAM_ROOT/etc/cream/teleport/config"
declare -A V=()
if [[ -f "$conf" ]]; then
    while IFS= read -r line; do
        k="${line%%=*}"; v="${line#*=}"
        if [[ "$v" == \"*\" ]]; then v="${v:1:${#v}-2}"; v="${v//\\\"/\"}"; v="${v//\\\\/\\}"; fi
        V[$k]="$v"
    done < "$conf"
fi
for p in "$@"; do
    k="${p%%=*}"; v="${p#*=}"
    if [[ "$v" == - ]]; then v="$(cat)"; fi
    V[$k]="$v"
done
mkdir -p "$(dirname "$conf")"
tmp="$conf.tmp"
for k in $(printf '%s\n' "${!V[@]}" | sort); do
    v="${V[$k]}"
    if [[ "$v" =~ ^[A-Za-z0-9_./:,@%+=-]*$ ]]; then
        printf '%s=%s\n' "$k" "$v"
    else
        v="${v//\\/\\\\}"; v="${v//\"/\\\"}"
        printf '%s="%s"\n' "$k" "$v"
    fi
done > "$tmp"
chmod 0644 "$tmp"; mv -f "$tmp" "$conf"
echo "teleport: изменено"
EOF
    printf '#!/bin/sh\necho flock "$@" >> "$FAKE/flock.log"\nexit 0\n' > "$ROOT/bin/flock"
    printf '#!/bin/sh\necho amd64\n' > "$ROOT/bin/dpkg"
    # Waits count their sleeps: a fake sleep makes the 120 s join wait instant.
    printf '#!/bin/sh\necho sleep "$@" >> "$FAKE/sleep.log"\nexit 0\n' > "$ROOT/bin/sleep"
    chmod +x "$ROOT/bin/"*
    use_root "$ROOT"
}
# fake_teleport <version> <path>: `teleport version` that also snapshots argv
# of every process (the secret must never be in one).
fake_teleport(){
    cat > "$2" <<EOF
#!/bin/sh
ps -eo args >> "\$FAKE/ps.log" 2>/dev/null
if [ -f "\$FAKE/needle" ] && env | grep -qF -f "\$FAKE/needle"; then echo teleport >> "\$FAKE/env-leak"; fi
echo "Teleport v$1 git: go1.25"
EOF
    chmod +x "$2"
}
# Switch to a scratch root made earlier by new_root.
use_root(){
    ROOT="$1"; FAKE="$ROOT/fake"
    STAGED="$ROOT/opt/cream/ext/teleport"
    export FAKE CREAM_ROOT="$ROOT"
    export PATH="$ROOT/bin:$BASE_PATH"
    CONF="$ROOT/etc/cream/teleport/config"
    STATE="$ROOT/var/lib/cream/ext/teleport"
    PENDING="$STATE/join-pending"
    REFUSED="$STATE/join-refused"
    SECRET_FILE="$STATE/registration-secret"
    HOST_UUID="$ROOT/var/lib/teleport/host_uuid"
}
SYSTEMD=1
PHASE=live
# The environment `cream run` / a hook gets (cream spec §6.3, §7.2); lock/teleport
# as descriptor 9 for exclusive actions.
cream_env=()
mk_env(){
    cream_env=(CREAM_PHASE="$PHASE" CREAM_EXT=teleport CREAM_EXT_VERSION=4.0.0
        CREAM_EXT_DIR="$STAGED" CREAM_ETC_DIR="$ROOT/etc/cream/teleport" CREAM_STATE_DIR="$STATE"
        CREAM_ROOT="$ROOT" CREAM_CONFIG_FILE="$CONF" CREAM_SECRETS_FILE="$ROOT/etc/cream/teleport/secrets")
    # systemd "runs" in the scratch root: the sd_booted marker under it.
    if (( SYSTEMD )); then mkdir -p "$ROOT/run/systemd/system"; else rm -r -f -- "$ROOT/run"; fi
}
# tp <action> [args…] — `cream run teleport <action>`.
tp(){
    local a="$1"; shift
    mk_env
    case "$a" in
        join|join-retry|leave|scrub-token) cream_env+=(CREAM_LOCK_FD=9 CREAM_LOCK_MODE=exclusive) ;;
    esac
    env "${cream_env[@]}" CREAM_ACTION="$a" "$STAGED/actions/$a" "$@" 9>"$TMP/lock"
}
# hk <hook> [KEY=VALUE…] — a hook with these domain keys in the environment.
hk(){
    local h="$1"; shift
    mk_env
    env "${cream_env[@]}" "$@" "$STAGED/hooks/$h" 9>"$TMP/lock"
}
# The firstboot line of Stvor: printf without a newline into join.
stvor_line(){ printf '%s' "$SECRET" | tp join "${STVOR_ARGS[@]}" "$@"; }
# get KEY — the value in the domain file (the grammar of the fake cream).
get(){
    local v
    v="$(sed -n "s/^$1=//p" "$CONF" 2>/dev/null | tail -n 1)"
    if [[ "$v" == \"*\" ]]; then v="${v:1:${#v}-2}"; fi
    printf '%s' "$v"
}
field(){ sed -n "s/^$1=//p" "$2"; }
slog(){ cat "$FAKE/systemctl.log" 2>/dev/null; }
clog(){ cat "$FAKE/cream.log" 2>/dev/null; }
refusal_journal(){ printf '%s\n' "INFO Starting Teleport" "$1" > "$FAKE/journal.refuse"; }
# manifest_action <name> — the block of one action in extension.yaml.
manifest_action(){ sed -n "/^  $1:\$/,/^  [a-z-]*:\$/p" "$EXT/extension.yaml"; }
# json_ok <text> — exactly one JSON object.
json_ok(){ python3 -c 'import json,sys; o=json.loads(sys.stdin.read()); sys.exit(0 if isinstance(o, dict) else 1)' <<< "$1" 2>/dev/null; }
# json_get <text> <key>
json_get(){ python3 -c 'import json,sys; print(json.loads(sys.stdin.read()).get(sys.argv[1]))' "$2" <<< "$1" 2>/dev/null; }

# ===========================================================================
echo "== нет сети при первой загрузке: строка Stvor выходит с кодом 0 =="
for code in 6 7 28 60; do
    new_root
    echo "$code" > "$FAKE/net"
    msg="$(stvor_line 2>&1)"; rc=$?
    eq "curl $code: код 0" 0 "$rc"
    check "curl $code: файл ожидания есть" test -f "$PENDING"
done
# The last root of the loop is curl 60: a fresh machine's clock may be wrong.
check "curl 60: причина — TLS/часы" grep -q 'TLS' "$PENDING"

new_root
echo 6 > "$FAKE/net"
out="$(stvor_line 2>"$TMP/err")"; rc=$?
msg="$(cat "$TMP/err")"
eq "DNS: код 0" 0 "$rc"
check "DNS: понятное сообщение" grep -q 'сеть или прокси .* недоступны' <<< "$msg"
check "DNS: сообщение называет status" grep -q 'cream run teleport status' <<< "$msg"
check_not "секрет не попал в вывод" grep -qF "$SECRET" <<< "$msg$out"
check "DNS: stdout — один JSON-объект" json_ok "$out"
eq "DNS: JSON result" pending "$(json_get "$out" result)"
eq "DNS: JSON pending" True "$(json_get "$out" pending)"
eq "секрет сохранён" "$SECRET" "$(cat "$SECRET_FILE")"
eq "файл секрета 0600" 600 "$(stat -c %a "$SECRET_FILE")"
eq "файл ожидания 0600" 600 "$(stat -c %a "$PENDING")"
eq "каталог состояния 0700" 700 "$(stat -c %a "$(dirname "$PENDING")")"
check_not "секрета нет в домене: файла secrets нет" test -e "$ROOT/etc/cream/teleport/secrets"
check_not "секрета нет в файле ожидания" grep -qF "$SECRET" "$PENDING"
check_not "секрета нет в config" grep -qF "$SECRET" "$CONF"
eq "параметры: прокси" "$PROXY" "$(get TELEPORT_PROXY)"
eq "параметры: метод" bound_keypair "$(get TELEPORT_JOIN_METHOD)"
eq "параметры: имя токена" robot-lab-1 "$(get TELEPORT_TOKEN)"
eq "параметры: env" dev "$(get TELEPORT_ENV)"
eq "параметры: имя ноды" lab-1 "$(get TELEPORT_NODENAME)"
eq "параметры: метки" space=sp-0123abcd "$(get TELEPORT_LABELS)"
eq "попытка 1" 1 "$(field attempts "$PENDING")"
SINCE1="$(field since "$PENDING")"
check "причина — DNS" grep -q '^error=.*DNS' "$PENDING"
check "teleport.yaml ссылается на секрет" grep -q "registration_secret_path: \"/var/lib/cream/ext/teleport/registration-secret\"" "$ROOT/etc/teleport.yaml"
check "юниты повтора включены" grep -qx 'enable teleport-join.service teleport-join.timer' <<< "$(slog)"
check "таймер запущен без ожидания" grep -qx 'start --no-block teleport-join.timer' <<< "$(slog)"
check_not "агент не стартовал" grep -qx 'start teleport.service' <<< "$(slog)"
check_not "агент не включён" grep -qx 'enable teleport.service' <<< "$(slog)"
check_not "rollback убран" test -e "$STATE/rollback"
msg="$(tp status 2>&1)"
check "status: ждёт сети" grep -q 'Регистрация: ждёт сети — попыток 1' <<< "$msg"
check "status: последняя ошибка" grep -q 'последняя попытка: .*DNS' <<< "$msg"
check_not "status не печатает секрет" grep -qF "$SECRET" <<< "$msg"
# Новое (риск R4): запись ручек — вложенный cream set под унаследованной
# блокировкой, без своей flock; секрет не в argv ни одного процесса.
check "домен пишет вложенный cream set --no-apply --allow-readonly" \
    grep -q '^cream set --no-apply --allow-readonly teleport ' <<< "$(clog)"
check "вложенный cream set наследует блокировку (CREAM_LOCK_FD)" \
    grep -q '^cream set .* lock_fd=9$' <<< "$(clog)"
check_not "секрета нет в argv cream" grep -qF "$SECRET" <<< "$(clog)"
check "ps-снимок поддельного teleport сделан" test -s "$FAKE/ps.log"
check_not "секрета нет в argv процессов (ps)" grep -qF "$SECRET" "$FAKE/ps.log"
check_not "своей flock нет" test -e "$FAKE/flock.log"
check_not "файла .join.lock нет" test -n "$(find "$ROOT" -name '.join.lock' 2>/dev/null)"

DNS_ROOT="$ROOT"
new_root
echo html > "$FAKE/net"
msg="$(stvor_line 2>&1)"; rc=$?
eq "ответ не от Teleport: код 0" 0 "$rc"
check "ответ не от Teleport: ждёт" grep -q '^error=.*не от прокси Teleport' "$PENDING"
check_not "ответ не от Teleport: агент не стартовал" grep -qx 'start teleport.service' <<< "$(slog)"

echo "== тик повтора: сети всё ещё нет =="
# Back to the DNS root of above.
use_root "$DNS_ROOT"
: > "$FAKE/systemctl.log"
msg="$(tp join-retry 2>&1)"; rc=$?
eq "тик без сети — код 0" 0 "$rc"
eq "попытка 2" 2 "$(field attempts "$PENDING")"
check "тик пишет номер попытки" grep -q 'попыток: 2' <<< "$msg"
check_not "тик без сети агента не стартует" grep -q 'start teleport.service' <<< "$(slog)"
echo 28 > "$FAKE/net"
tp join-retry 2>/dev/null
eq "попытка 3" 3 "$(field attempts "$PENDING")"
check "последняя ошибка — таймаут" grep -q '^error=.*таймаут' "$PENDING"
eq "since — время первой попытки" "$SINCE1" "$(field since "$PENDING")"
eq "секрет на месте" "$SECRET" "$(cat "$SECRET_FILE")"

echo "== тик повтора: сеть появилась, регистрация =="
echo up > "$FAKE/net"; echo join > "$FAKE/agent"; : > "$FAKE/systemctl.log"
msg="$(tp join-retry 2>&1)"; rc=$?
eq "тик с сетью — код 0" 0 "$rc"
check "зарегистрирован" test -s "$HOST_UUID"
check_not "секрет стёрт" test -e "$SECRET_FILE"
check_not "файл ожидания убран" test -e "$PENDING"
check_not "отказа нет" test -e "$REFUSED"
check_not "teleport.yaml без пути секрета" grep -q 'registration_secret_path' "$ROOT/etc/teleport.yaml"
check "teleport.yaml: имя токена bound_keypair осталось" grep -q 'token_name: "robot-lab-1"' "$ROOT/etc/teleport.yaml"
check "агент стартовал" grep -qx 'start teleport.service' <<< "$(slog)"
check "агент включён" grep -qx 'enable teleport.service' <<< "$(slog)"
check "таймер выключен" grep -qx 'disable --now teleport-join.timer' <<< "$(slog)"
check "служба повтора выключена (без --now)" grep -qx 'disable teleport-join.service' <<< "$(slog)"
eq "имя токена осталось" robot-lab-1 "$(get TELEPORT_TOKEN)"
check "status: зарегистрирован" grep -q 'Регистрация: есть' <<< "$(tp status 2>&1)"

echo "== идемпотентность =="
: > "$FAKE/systemctl.log"
msg="$(tp join-retry 2>&1)"; rc=$?
eq "тик без ожидания — код 0" 0 "$rc"
check "тик без ожидания — нечего повторять" grep -q 'ждущего подключения нет' <<< "$msg"
check_not "тик без ожидания агента не трогает" grep -q 'teleport.service' <<< "$(slog)"
out="$(stvor_line 2>"$TMP/err")"; rc=$?
msg="$(cat "$TMP/err")"
eq "повтор строки Stvor на зарегистрированном — код 0" 0 "$rc"
check "повтор — уже зарегистрирован" grep -q 'уже зарегистрирован' <<< "$msg"
eq "повтор — JSON result" registered "$(json_get "$out" result)"
check_not "повтор не пишет секрет заново" test -e "$SECRET_FILE"
eq "регистрация цела" 55555555-6666 "$(cat "$HOST_UUID")"

echo "== агент зарегистрировался сам, пока join ждал =="
new_root
echo 7 > "$FAKE/net"
stvor_line >/dev/null 2>&1
mkdir -p "$ROOT/var/lib/teleport"; echo 77777777-8888 > "$HOST_UUID"
: > "$FAKE/systemctl.log"
check "scrub-token (path-юнит)" tp scrub-token 2>/dev/null
check_not "scrub-token: секрет стёрт" test -e "$SECRET_FILE"
check_not "scrub-token: ожидание снято" test -e "$PENDING"
check "scrub-token: таймер выключен" grep -qx 'disable --now teleport-join.timer' <<< "$(slog)"
new_root
echo 7 > "$FAKE/net"
stvor_line >/dev/null 2>&1
mkdir -p "$ROOT/var/lib/teleport"; echo 77777777-8888 > "$HOST_UUID"
msg="$(tp join-retry 2>&1)"; rc=$?
eq "тик после регистрации — код 0" 0 "$rc"
check_not "тик: секрет стёрт" test -e "$SECRET_FILE"
check_not "тик: ожидание снято" test -e "$PENDING"
check_not "тик не перезапускал агента" grep -qx 'start teleport.service' <<< "$(slog)"

echo "== отказ кластера при первом join: не повторять =="
refusals=(
    'ERRO Failed to establish connection to cluster. identity:Instance error:[a valid registration secret is required]|секрет регистрации неверен или истёк'
    'ERRO Can not join the cluster, the token is expired or not found. Regenerate the token and try again.|токен регистрации не найден'
    'ERRO Failed to establish connection to cluster. error:[access denied: no recovery attempts remaining]|токен уже использован'
    'ERRO Failed to establish connection to cluster. error:[can not join the cluster, the token does not allow role Node]|токен не подходит'
)
for entry in "${refusals[@]}"; do
    new_root
    echo up > "$FAKE/net"; echo refuse > "$FAKE/agent"
    refusal_journal "${entry%|*}"
    : > "$FAKE/systemctl.log"
    out="$(stvor_line 2>"$TMP/err")"; rc=$?
    msg="$(cat "$TMP/err")"
    want="${entry##*|}"
    check "отказ «$want»: код ≠ 0" test "$rc" -ne 0
    check "отказ «$want»: причина в выводе" grep -qF "$want" <<< "$msg"
    check "отказ «$want»: подсказка про новый секрет в Stvor" grep -q 'карточке робота Stvor' <<< "$msg"
    check "отказ «$want»: причина записана" grep -qF "reason=$want" "$REFUSED"
    eq "отказ «$want»: файл отказа 0600" 600 "$(stat -c %a "$REFUSED")"
    check_not "отказ «$want»: ожидания нет" test -e "$PENDING"
    check_not "отказ «$want»: секрет стёрт" test -e "$SECRET_FILE"
    check_not "отказ «$want»: повторы не включены" grep -q 'enable teleport-join' <<< "$(slog)"
    check "отказ «$want»: агент выключен" grep -qx 'disable --now teleport.service' <<< "$(slog)"
    check_not "отказ «$want»: агент не активен" test -e "$FAKE/active"
done
eq "отказ: JSON result" refused "$(json_get "$out" result)"
check "отказ: JSON reason — причина" grep -q 'токен не подходит' <<< "$(json_get "$out" reason)"
msg="$(tp status 2>&1)"
check "status: отказ и причина" grep -q 'Регистрация: отказ кластера — токен не подходит' <<< "$msg"
check "status: ответ агента" grep -q 'ответ агента: .*does not allow role' <<< "$msg"
check "status: что делать" grep -q 'карточке робота Stvor' <<< "$msg"

echo "== сеть, потом отказ: тик не повторяет =="
new_root
echo 6 > "$FAKE/net"
stvor_line >/dev/null 2>&1
echo up > "$FAKE/net"; echo refuse > "$FAKE/agent"
refusal_journal 'ERRO Failed to establish connection to cluster. error:[a valid registration secret is required]'
: > "$FAKE/systemctl.log"
msg="$(tp join-retry 2>&1)"; rc=$?
check "тик с отказом — код ≠ 0" test "$rc" -ne 0
check "тик: причина записана" grep -q 'reason=секрет регистрации неверен или истёк' "$REFUSED"
check_not "тик: ожидание снято" test -e "$PENDING"
check_not "тик: секрет стёрт" test -e "$SECRET_FILE"
check "тик: таймер выключен" grep -qx 'disable --now teleport-join.timer' <<< "$(slog)"
check "тик: агент выключен" grep -qx 'disable --now teleport.service' <<< "$(slog)"

echo "== прокси отвечает, регистрация не подтвердилась, отказа нет: ждать =="
new_root
echo up > "$FAKE/net"; echo hang > "$FAKE/agent"
msg="$(stvor_line 2>&1)"; rc=$?
eq "без подтверждения — код 0" 0 "$rc"
check "без подтверждения — ожидание" test -f "$PENDING"
check "ошибка агента записана" grep -q '^error=прокси отвечает, регистрация не подтвердилась.*connection refused' "$PENDING"
eq "без подтверждения — секрет на месте" "$SECRET" "$(cat "$SECRET_FILE")"
check "без подтверждения — повторы включены" grep -qx 'enable teleport-join.service teleport-join.timer' <<< "$(slog)"
check "агент оставлен работать" test -e "$FAKE/active"
: > "$FAKE/systemctl.log"
tp join-retry 2>/dev/null
check_not "тик не стартует работающий агент заново" grep -qx 'start teleport.service' <<< "$(slog)"
eq "тик: попытка 2" 2 "$(field attempts "$PENDING")"
# The agent registers on its own between the ticks.
mkdir -p "$ROOT/var/lib/teleport"; echo 99999999-0000 > "$HOST_UUID"
tp join-retry 2>/dev/null
check_not "после регистрации ожидание снято" test -e "$PENDING"
check_not "после регистрации секрет стёрт" test -e "$SECRET_FILE"

echo "== агент не стартовал: ждать, не отказ =="
new_root
echo up > "$FAKE/net"; echo fail > "$FAKE/agent"
msg="$(stvor_line 2>&1)"; rc=$?
eq "старт не удался — код 0" 0 "$rc"
check "старт не удался — ожидание" grep -q 'teleport.service не стартовал' "$PENDING"
check_not "старт не удался — не отказ" test -e "$REFUSED"

echo "== новый join снимает отказ =="
new_root
echo up > "$FAKE/net"; echo refuse > "$FAKE/agent"
refusal_journal 'ERRO Failed to establish connection to cluster. error:[a valid registration secret is required]'
stvor_line >/dev/null 2>&1
check "отказ записан" test -f "$REFUSED"
rm -f "$FAKE/journal"; echo join > "$FAKE/agent"
out="$(stvor_line 2>/dev/null)"; rc=$?
eq "join с новым секретом — код 0" 0 "$rc"
eq "join с новым секретом — JSON result" registered "$(json_get "$out" result)"
eq "join с новым секретом — JSON joined" True "$(json_get "$out" joined)"
check_not "отказ снят" test -e "$REFUSED"
check "зарегистрирован" test -s "$HOST_UUID"
check_not "секрет стёрт" test -e "$SECRET_FILE"

echo "== тик без секрета и без кластера =="
new_root
echo 7 > "$FAKE/net"
stvor_line >/dev/null 2>&1
rm -f "$SECRET_FILE"
msg="$(tp join-retry 2>&1)"; rc=$?
check "тик без секрета — код ≠ 0" test "$rc" -ne 0
check "тик без секрета — отказ записан" grep -q 'reason=секрета регистрации на машине нет' "$REFUSED"
check_not "тик без секрета — ожидание снято" test -e "$PENDING"

echo "== блокировка — cream: join и тик без своей flock =="
# Было: свой .join.lock, тик под чужой блокировкой — пропуск. Стало: cream
# держит lock/teleport (действия lock: exclusive, спека §10.6); у расширения
# ни flock, ни файла блокировки.
new_root
echo 7 > "$FAKE/net"
stvor_line >/dev/null 2>&1
msg="$(tp join-retry 2>&1)"; rc=$?
eq "тик — код 0" 0 "$rc"
eq "тик засчитан" 2 "$(field attempts "$PENDING")"
check_not "join и тик не зовут flock" test -e "$FAKE/flock.log"
check_not "в состоянии нет файла блокировки" test -n "$(find "$ROOT" -name '*.lock' 2>/dev/null)"
check_not "в коде нет flock" grep -q 'flock' "${LIB[@]}"
for a in join join-retry leave scrub-token reload-apps; do
    check "манифест: $a — lock: exclusive" grep -qx '    lock: exclusive' <<< "$(manifest_action "$a")"
done
for a in render status; do
    check "манифест: $a — lock: none" grep -qx '    lock: none' <<< "$(manifest_action "$a")"
done

echo "== leave снимает ожидание =="
: > "$FAKE/systemctl.log"
out="$(tp leave 2>/dev/null)"; rc=$?
eq "leave — код 0" 0 "$rc"
check "leave: stdout — один JSON-объект" json_ok "$out"
check_not "leave: ожидание снято" test -e "$PENDING"
check_not "leave: секрет стёрт" test -e "$SECRET_FILE"
check "leave: таймер повтора выключен" grep -qx 'disable --now teleport-join.timer' <<< "$(slog)"
eq "leave: прокси стёрт" "" "$(get TELEPORT_PROXY)"
eq "leave: имя токена стёрто" "" "$(get TELEPORT_TOKEN)"
check "status после leave: нет" grep -q 'Регистрация: нет' <<< "$(tp status 2>&1)"

echo "== без systemd (сборка образа): как раньше =="
new_root
SYSTEMD=0
echo 7 > "$FAKE/net"
out="$(stvor_line 2>"$TMP/err")"; rc=$?
msg="$(cat "$TMP/err")"
eq "без systemd — код 0" 0 "$rc"
check "без systemd — агент стартует при загрузке" grep -q 'systemd не запущен' <<< "$msg"
eq "без systemd — JSON result" written "$(json_get "$out" result)"
check_not "без systemd — ожидания нет" test -e "$PENDING"
check_not "без systemd — systemctl не зовётся" test -s "$FAKE/systemctl.log"
SYSTEMD=1

echo "== зарегистрированная машина: недоступный прокси — отказ, как раньше =="
new_root
echo up > "$FAKE/net"; echo join > "$FAKE/agent"
stvor_line >/dev/null 2>&1
echo 7 > "$FAKE/net"
msg="$(stvor_line TELEPORT_FORCE=1 2>&1)"; rc=$?
check "FORCE без сети на зарегистрированной — код ≠ 0" test "$rc" -ne 0
check "FORCE без сети — регистрацию не трогает" grep -q 'рабочую регистрацию не трогаю' <<< "$msg"
check_not "FORCE без сети — ожидания нет" test -e "$PENDING"
eq "FORCE без сети — регистрация цела" 55555555-6666 "$(cat "$HOST_UUID")"

echo "== версия кластера из /webapi/find — внешний ввод, не арифметика bash =="
# bash evaluates a[$(cmd)] inside (( )): a hostile proxy would run cmd as root.
# The marker path has no dots: the version is split on them.
PWN_DIR="$(mktemp -d /tmp/pwnXXXXXX)"
for v in 'a[$(touch PWN)]' '1.2.3$(touch PWN)' '18.10.0+x[$(touch PWN)]' '18.x.0' '99999999999.0.0'; do
    new_root
    pwn="$PWN_DIR/pwn"; rm -f -- "$pwn"
    printf '{"server_version":"%s"}\n' "${v//PWN/$pwn}" > "$FAKE/find"
    echo up > "$FAKE/net"; echo join > "$FAKE/agent"
    out="$(stvor_line 2>"$TMP/err")"; rc=$?
    msg="$(cat "$TMP/err")"
    check_not "версия '$v': команда не выполнена" test -e "$pwn"
    eq "версия '$v': код 0, ждём" 0 "$rc"
    eq "версия '$v': JSON result" pending "$(json_get "$out" result)"
    check "версия '$v': строка журнала о версии" grep -q 'версию не по форме X.Y.Z' <<< "$msg"
    check_not "версия '$v': агент не стартовал" grep -qx 'start teleport.service' <<< "$(slog)"
    tp join-retry >/dev/null 2>&1
    check_not "версия '$v': тик — команда не выполнена" test -e "$pwn"
    check "версия '$v': тик — ждёт дальше" grep -q '^error=.*не по форме' "$PENDING"
done
new_root
printf '{"server_version":"18.10.0-rc.1+abc"}\n' > "$FAKE/find"
echo up > "$FAKE/net"; echo join > "$FAKE/agent"
msg="$(stvor_line 2>&1)"; rc=$?
eq "версия с суффиксом -rc.1+abc — код 0" 0 "$rc"
check "версия с суффиксом — зарегистрирован" test -s "$HOST_UUID"
check "версия с суффиксом — в журнале X.Y.Z" grep -q 'кластер 18.10.0, агент' <<< "$msg"
new_root
printf '{"server_version":"20.0.0"}\n' > "$FAKE/find"
echo up > "$FAKE/net"
msg="$(stvor_line 2>&1)"; rc=$?
check "кластер 20.0.0 при агенте 18 — отказ" test "$rc" -ne 0
check "кластер 20.0.0 — текст про мажор" grep -q 'больше чем на мажор' <<< "$msg"
# Leading zeros are decimal: 18.09.0 is older than the agent 18.10.0 (no octal
# error), 18.010.0 is the same version.
new_root
printf '{"server_version":"18.09.0"}\n' > "$FAKE/find"
echo up > "$FAKE/net"; echo join > "$FAKE/agent"
msg="$(stvor_line 2>&1)"; rc=$?
check "кластер 18.09.0 при агенте 18.10.0 — отказ" test "$rc" -ne 0
check "кластер 18.09.0 — агент новее" grep -q 'новее кластера 18.09.0' <<< "$msg"
check_not "кластер 18.09.0 — без ошибки арифметики" grep -q 'value too great\|syntax error' <<< "$msg"
new_root
printf '{"server_version":"18.010.0"}\n' > "$FAKE/find"
echo up > "$FAKE/net"; echo join > "$FAKE/agent"
msg="$(stvor_line 2>&1)"; rc=$?
eq "кластер 18.010.0 (десятичная) — код 0" 0 "$rc"
check "кластер 18.010.0 — зарегистрирован" test -s "$HOST_UUID"
rm -r -f -- "$PWN_DIR"; PWN_DIR=""

echo "== метод token: join-токен — секрет первого входа (рулинг РТ1) =="
new_root
echo up > "$FAKE/net"; echo hang > "$FAKE/agent"
out="$(printf '%s\n' "$JOIN_TOKEN" | tp join TELEPORT_PROXY=teleport.example.org \
    TELEPORT_REGISTRATION_SECRET=- TELEPORT_NODENAME=robot-1 TELEPORT_ENV=dev \
    "TELEPORT_LABELS=site=lab space=sp-aaaaaaaa" 2>/dev/null)"; rc=$?
eq "token: код 0" 0 "$rc"
eq "token: метод" token "$(get TELEPORT_JOIN_METHOD)"
eq "token: TELEPORT_TOKEN пуст" "" "$(get TELEPORT_TOKEN)"
check_not "token: токена нет в домене" grep -qF "$JOIN_TOKEN" "$CONF"
check_not "token: токена нет в argv cream" grep -qF "$JOIN_TOKEN" <<< "$(clog)"
check_not "token: токена нет в argv процессов (ps)" grep -qF "$JOIN_TOKEN" "$FAKE/ps.log"
eq "token: токен в файле секрета" "$JOIN_TOKEN" "$(cat "$SECRET_FILE")"
eq "token: файл секрета 0600" 600 "$(stat -c %a "$SECRET_FILE")"
check "token: teleport.yaml — token_name" grep -q "token_name: \"$JOIN_TOKEN\"" "$ROOT/etc/teleport.yaml"
check "token: teleport.yaml — method token" grep -q 'method: token' "$ROOT/etc/teleport.yaml"
# test-map SA №215–217: join со старым набором ключей; списки — через пробел.
eq "join: метки записаны (№216)" "site=lab space=sp-aaaaaaaa" "$(get TELEPORT_LABELS)"
check "join: teleport.yaml собран со space (№217)" grep -q '"space": "sp-aaaaaaaa"' "$ROOT/etc/teleport.yaml"
check "join: teleport.yaml с site (№215)" grep -q '"site": "lab"' "$ROOT/etc/teleport.yaml"
mkdir -p "$ROOT/var/lib/teleport"; echo 11111111-2222 > "$HOST_UUID"
tp scrub-token 2>/dev/null
check_not "token: после регистрации секрет стёрт" test -e "$SECRET_FILE"
check_not "token: после регистрации токена нет в teleport.yaml" grep -qF "$JOIN_TOKEN" "$ROOT/etc/teleport.yaml"
check_not "token: после регистрации join_params нет" grep -q 'join_params' "$ROOT/etc/teleport.yaml"
new_root
msg="$(printf '%s' "$JOIN_TOKEN" | tp join TELEPORT_PROXY=teleport.example.org TELEPORT_TOKEN=abcdefgh1 \
    TELEPORT_REGISTRATION_SECRET=- 2>&1)"; rc=$?
check "token: TELEPORT_TOKEN у метода token — отказ" test "$rc" -ne 0
check "token: текст про секрет первого входа" grep -q 'TELEPORT_REGISTRATION_SECRET=-' <<< "$msg"
check_not "token: при отказе домен не тронут" test -e "$CONF"
msg="$(tp join TELEPORT_PROXY=teleport.example.org TELEPORT_REGISTRATION_SECRET="$JOIN_TOKEN" 2>&1 </dev/null)"; rc=$?
check "секрет значением в argv — отказ" test "$rc" -ne 0
check_not "секрет в argv — не записан" test -e "$SECRET_FILE"
msg="$(tp join TELEPORT_PROXY=teleport.example.org 2>&1 </dev/null)"; rc=$?
check "join без секрета первого входа — отказ" test "$rc" -ne 0
check "join без секрета — текст" grep -q 'нужен секрет первого входа' <<< "$msg"

echo "== TELEPORT_DEFER=1: записать, ничего не включать =="
new_root
echo up > "$FAKE/net"
out="$(stvor_line TELEPORT_DEFER=1 2>/dev/null)"; rc=$?
eq "defer: код 0" 0 "$rc"
eq "defer: JSON result" deferred "$(json_get "$out" result)"
check "defer: ожидание записано" test -f "$PENDING"
eq "defer: секрет записан" "$SECRET" "$(cat "$SECRET_FILE")"
check "defer: teleport.yaml собран" test -f "$ROOT/etc/teleport.yaml"
check_not "defer: systemctl не зовётся" test -s "$FAKE/systemctl.log"
check_not "defer: прокси не опрашивался" grep -qs webapi "$FAKE/curl.log"
msg="$(tp join-retry 2>&1)"; rc=$?
eq "defer: join-retry — код 0" 0 "$rc"
check "defer: join-retry зарегистрировал" test -s "$HOST_UUID"
check_not "defer: после регистрации ожидания нет" test -e "$PENDING"

echo "== имя ноды и метки по итоговым ручкам — в preflight, до записей =="
# fake_hostname <name>: `hostname -s` of the machine.
fake_hostname(){ printf '#!/bin/sh\necho %s\n' "$1" > "$ROOT/bin/hostname"; chmod +x "$ROOT/bin/hostname"; }
# A machine registered in old.example.org without TELEPORT_NODENAME (the name
# came from a good hostname); then the hostname turns bad_host and Stvor moves
# it to another proxy: join must fail with JSON before it touches anything.
moved_root(){
    new_root
    echo up > "$FAKE/net"; echo join > "$FAKE/agent"
    fake_hostname good-host
    printf '%s' "$SECRET" | tp join TELEPORT_PROXY=old.example.org TELEPORT_JOIN_METHOD=bound_keypair \
        TELEPORT_TOKEN=robot-lab-1 TELEPORT_REGISTRATION_SECRET=- TELEPORT_ENV=dev >/dev/null 2>&1 \
        || bad "moved_root: первый join"
    test -s "$HOST_UUID" || bad "moved_root: не зарегистрирован"
    cp -a "$CONF" "$TMP/conf.before"
    cp -a "$ROOT/etc/teleport.yaml" "$TMP/yaml.before"
    : > "$FAKE/systemctl.log"; : > "$FAKE/cream.log"
}
# untouched <what>: domain, teleport.yaml, registration and state as before.
untouched(){
    check "$1: домен не тронут" cmp -s "$TMP/conf.before" "$CONF"
    check "$1: teleport.yaml не тронут" cmp -s "$TMP/yaml.before" "$ROOT/etc/teleport.yaml"
    eq "$1: регистрация цела" 55555555-6666 "$(cat "$HOST_UUID" 2>/dev/null)"
    check_not "$1: rollback не создан" test -e "$STATE/rollback"
    check_not "$1: секрет не записан" test -e "$SECRET_FILE"
    check_not "$1: cream set не звался" test -s "$FAKE/cream.log"
    check_not "$1: агент не останавливался" grep -q 'stop teleport.service' <<< "$(slog)"
}
moved_root
fake_hostname bad_host
out="$(printf '%s' "$SECRET" | tp join TELEPORT_PROXY=new.example.org TELEPORT_JOIN_METHOD=bound_keypair \
    TELEPORT_TOKEN=robot-lab-1 TELEPORT_REGISTRATION_SECRET=- TELEPORT_ENV=dev 2>"$TMP/err")"; rc=$?
eq "hostname bad_host — код 1" 1 "$rc"
check "hostname bad_host — stdout один JSON-объект" json_ok "$out"
eq "hostname bad_host — JSON result" failed "$(json_get "$out" result)"
check "hostname bad_host — причина про имя ноды" grep -q 'имя ноды' <<< "$(json_get "$out" reason)"
untouched "hostname bad_host"
out="$(printf '%s' "$SECRET" | tp join TELEPORT_PROXY=new.example.org TELEPORT_JOIN_METHOD=bound_keypair \
    TELEPORT_TOKEN=robot-lab-1 TELEPORT_REGISTRATION_SECRET=- TELEPORT_NODENAME=lab-9 2>/dev/null)"; rc=$?
eq "hostname bad_host, но TELEPORT_NODENAME задан — код 0" 0 "$rc"
eq "TELEPORT_NODENAME задан — переезд состоялся" new.example.org:443 "$(get TELEPORT_PROXY)"

# The labels in the domain (a hand edit) are the final ones when join does not
# pass TELEPORT_LABELS: a reserved key fails before any write.
moved_root
sed -i '/^TELEPORT_LABELS=/d' "$CONF"; echo 'TELEPORT_LABELS=env=x' >> "$CONF"
cp -a "$CONF" "$TMP/conf.before"
out="$(printf '%s' "$SECRET" | tp join TELEPORT_PROXY=new.example.org TELEPORT_JOIN_METHOD=bound_keypair \
    TELEPORT_TOKEN=robot-lab-1 TELEPORT_REGISTRATION_SECRET=- 2>/dev/null)"; rc=$?
eq "метка env в домене — код 1" 1 "$rc"
eq "метка env в домене — JSON result" failed "$(json_get "$out" result)"
check "метка env в домене — причина" grep -q "TELEPORT_LABELS: ключ 'env' зарезервирован" <<< "$(json_get "$out" reason)"
untouched "метка env в домене"

echo "== секрет регистрации: граница 1000 знаков в манифесте и в скрипте =="
# RE2 of cream allows at most 1000 repetitions: both sides say {8,1000}.
eq "манифест: тип TELEPORT_REGISTRATION_SECRET" "TELEPORT_REGISTRATION_SECRET: {type: 're:^[[:graph:]]{8,1000}\$', secret: true}" \
    "$(manifest_action join | grep -o 'TELEPORT_REGISTRATION_SECRET: .*')"
check "скрипт: RE_REG_SECRET той же границы" grep -qx "RE_REG_SECRET='^\[\[:graph:\]\]{8,1000}\\\$'" "${LIB[@]}"
for n in 1000 1001; do
    new_root
    echo 7 > "$FAKE/net"
    long="$(printf 'k%.0s' $(seq "$n"))"
    out="$(printf '%s' "$long" | tp join "${STVOR_ARGS[@]}" 2>/dev/null)"; rc=$?
    if (( n == 1000 )); then
        eq "секрет 1000 знаков — код 0" 0 "$rc"
    else
        eq "секрет 1001 знак — код 1" 1 "$rc"
        eq "секрет 1001 знак — JSON failed" failed "$(json_get "$out" result)"
        check_not "секрет 1001 знак — не записан" test -e "$SECRET_FILE"
    fi
done

echo "== TELEPORT_FORCE и TELEPORT_DEFER — bool до арифметики =="
PWN_DIR="$(mktemp -d /tmp/pwnXXXXXX)"
for key in TELEPORT_FORCE TELEPORT_DEFER; do
    for v in 'a[$(touch PWN)]' 2 yes ' 1' ''; do
        new_root
        echo up > "$FAKE/net"; echo join > "$FAKE/agent"
        pwn="$PWN_DIR/pwn"; rm -f -- "$pwn"
        out="$(stvor_line "$key=${v//PWN/$pwn}" 2>"$TMP/err")"; rc=$?
        check_not "$key='$v': команда не выполнена" test -e "$pwn"
        eq "$key='$v': код 1" 1 "$rc"
        eq "$key='$v': JSON result" failed "$(json_get "$out" result)"
        check "$key='$v': причина называет ключ" grep -q "$key" <<< "$(json_get "$out" reason)"
        check_not "$key='$v': домен не тронут" test -e "$CONF"
        check_not "$key='$v': агент не тронут" test -s "$FAKE/systemctl.log"
    done
done
rm -r -f -- "$PWN_DIR"; PWN_DIR=""
new_root
echo up > "$FAKE/net"; echo join > "$FAKE/agent"
out="$(stvor_line TELEPORT_FORCE=0 TELEPORT_DEFER=0 2>/dev/null)"; rc=$?
eq "TELEPORT_FORCE=0 TELEPORT_DEFER=0 — код 0" 0 "$rc"
eq "TELEPORT_FORCE=0 TELEPORT_DEFER=0 — registered" registered "$(json_get "$out" result)"

echo "== render: без меток агента 3.x, os_logins из дерева расширения =="
new_root
echo up > "$FAKE/net"
stvor_line >/dev/null 2>&1
Y="$ROOT/etc/teleport.yaml"
check_not "render: нет managed_by" grep -q managed_by "$Y"
check_not "render: нет bisquite_agent_version" grep -q bisquite_agent_version "$Y"
check "render: os_logins — files/os-logins" grep -q 'command: \["/opt/cream/ext/teleport/files/os-logins"\]' "$Y"
check "render: env узла" grep -q '"env": "dev"' "$Y"
eq "render: teleport.yaml 0600" 600 "$(stat -c %a "$Y")"
mkdir -p "$ROOT/etc/cream/teleport/apps.d"
printf 'NAME=code-server\nURI=https://127.0.0.1:9002\nICON=mcpVscode\n' > "$ROOT/etc/cream/teleport/apps.d/code-server.conf"
chmod 0644 "$ROOT/etc/cream/teleport/apps.d/code-server.conf"
check "render из apps.d" tp render 2>/dev/null
check "render: приложение из /etc/cream/teleport/apps.d" grep -q 'name: "code-server-lab-1"' "$Y"
check "render: метки узла копируются в приложение" grep -q '"space": "sp-0123abcd"' <<< "$(sed -n '/name: "code-server-lab-1"/,$p' "$Y")"
echo 'TELEPORT_LABELS="app=x"' >> "$CONF"
check_not "render: зарезервированный ключ app — отказ" tp render 2>/dev/null
echo 'TELEPORT_LABELS="a=b\"c"' >> "$CONF"
check_not "render: значение не по типу — отказ" tp render 2>/dev/null
printf '%s\n' 'root:x:0:0::/root:/bin/bash' 'svc:x:999:999::/:/bin/bash' 'ann:x:1000:1000::/home/ann:/bin/bash' \
    'nob:x:65534:65534::/:/bin/bash' 'bot:x:1001:1001::/:/usr/sbin/nologin' > "$ROOT/etc/passwd"
eq "os-logins: root и uid ≥ 1000 с shell" "ann,root" "$(CREAM_ROOT="$ROOT" "$EXT/files/os-logins")"
# The uid field meets (( )): a[$(cmd)] there would run cmd; 01000 is decimal.
PWN_DIR="$(mktemp -d /tmp/pwnXXXXXX)"
printf '%s\n' 'root:x:0:0::/root:/bin/bash' "evil:x:a[\$(touch $PWN_DIR/pwn)]:0::/:/bin/bash" \
    'zed:x:01000:1000::/:/bin/bash' 'big:x:99999999999999999999:1:::/bin/bash' > "$ROOT/etc/passwd"
eq "os-logins: uid не цифрами — пропущен, 01000 — десятичный" "root,zed" "$(CREAM_ROOT="$ROOT" "$EXT/files/os-logins" 2>&1)"
check_not "os-logins: команда из uid не выполнена" test -e "$PWN_DIR/pwn"
rm -r -f -- "$PWN_DIR"; PWN_DIR=""

echo "== боевой скрипт без тестовых переключателей =="
check_not "teleport.sh: нет TELEPORT_TEST_*" grep -q 'TELEPORT_TEST_' "${LIB[@]}"
check "ожидание регистрации — 120 с, константа" grep -qx 'JOIN_TIMEOUT=120' "${LIB[@]}"
new_root
echo up > "$FAKE/net"; echo hang > "$FAKE/agent"
msg="$(stvor_line 2>&1)"
check "join ждёт до 120 с" grep -q 'жду регистрации (до 120 с)' <<< "$msg"
eq "join ждёт 60 снов по 2 с" 60 "$(grep -c '^sleep 2$' "$FAKE/sleep.log")"

echo "== хук apply: render и reload без ожидания =="
new_root
echo up > "$FAKE/net"
stvor_line >/dev/null 2>&1
: > "$FAKE/systemctl.log"
check "apply: код 0" hk apply 2>/dev/null
check "apply: reload-or-restart без ожидания" grep -qx -- '--no-block reload-or-restart teleport.service' <<< "$(slog)"
check_not "apply: в хуке нет systemctl без --no-block" \
    grep -nE '^[[:space:]]*systemctl (reload|restart|reload-or-restart) ' <(sed -n '/^cmd_apply(){/,/^}/p' "$EXT/files/teleport.sh")

echo "== хук install: бинарь Teleport =="
# make_tarball <version> [<build>] — a tarball with teleport/teleport of that
# version; <build> (a rebuild of the fork: stvor.3, stvor.4) is a comment line
# of the binary — the same version, another sum.
make_tarball(){
    local d; d="$(mktemp -d "$TMP/tar.XXXXXX")"
    mkdir -p "$d/teleport"
    fake_teleport "$1" "$d/teleport/teleport"
    [[ -z "${2:-}" ]] || echo "# build $2" >> "$d/teleport/teleport"
    # Reproducible: the same tarball made twice has the same sum (mtimes and the gzip
    # stamp would differ across a second boundary on a loaded host).
    tar --mtime=@0 --sort=name --owner=0 --group=0 --numeric-owner -cf - -C "$d" teleport | gzip -n > "$FAKE/tarball"
    TB_SHA="$(sha256sum "$FAKE/tarball" | cut -d' ' -f1)"
}
new_root
rm -f "$ROOT/usr/local/bin/teleport"
make_tarball 18.11.0
: > "$FAKE/systemctl.log"
msg="$(hk install TELEPORT_VERSION=18.11.0 TELEPORT_SHA256="$TB_SHA" TELEPORT_MIRROR=https://mirror.example.org 2>&1)"; rc=$?
eq "install: код 0" 0 "$rc"
check "install: бинарь на месте" grep -q 'v18.11.0' <<< "$("$ROOT/usr/local/bin/teleport" version)"
check "install: тарбол с зеркала" grep -q 'https://mirror.example.org/binaries/teleport/18.11.0/teleport-v18.11.0-linux-amd64-bin.tar.gz' "$FAKE/curl.log"
eq "install: apps.d 0755" 755 "$(stat -c %a "$ROOT/etc/cream/teleport/apps.d")"
eq "install: command-labels.d 0755" 755 "$(stat -c %a "$ROOT/etc/cream/teleport/command-labels.d")"
check "install: daemon-reload" grep -qx 'daemon-reload' <<< "$(slog)"
check "install: path-юниты включены" grep -qx 'enable --now teleport-apps.path teleport-token.path' <<< "$(slog)"
check_not "install: агент не стартует" grep -q 'teleport.service' <<< "$(slog)"
check_not "install: не регистрирует" test -e "$ROOT/etc/teleport.yaml"
: > "$FAKE/curl.log"
msg="$(hk install TELEPORT_VERSION=18.11.0 TELEPORT_SHA256="$TB_SHA" 2>&1)"; rc=$?
eq "install повторно: код 0" 0 "$rc"
check "install повторно: уже установлен" grep -q 'уже установлен' <<< "$msg"
check_not "install повторно: ничего не скачивал" test -s "$FAKE/curl.log"
make_tarball 18.12.0
: > "$FAKE/systemctl.log"
hk install TELEPORT_VERSION=18.12.0 TELEPORT_SHA256="$TB_SHA" TELEPORT_MIRROR=https://mirror.example.org >/dev/null 2>&1
check "install новой версии: бинарь сменился" grep -q 'v18.12.0' <<< "$("$ROOT/usr/local/bin/teleport" version)"
check "install новой версии: try-restart агента" grep -qx -- '--no-block try-restart teleport.service' <<< "$(slog)"
make_tarball 18.13.0
: > "$FAKE/curl.log"
echo "$TB_SHA" > "$FAKE/cdn.sha256"
# 5.0.0: the CDN only by an explicit TELEPORT_MIRROR=https://cdn.teleport.dev (its own layout).
check "install без суммы: .sha256 с CDN" hk install TELEPORT_VERSION=18.13.0 TELEPORT_MIRROR=https://cdn.teleport.dev 2>/dev/null
check "install с CDN: тарбол по раскладке CDN" grep -qE ' https://cdn\.teleport\.dev/teleport-v18\.13\.0-linux-amd64-bin\.tar\.gz$' "$FAKE/curl.log"
check "install без суммы: запрошен .sha256" grep -q 'teleport-v18.13.0-linux-amd64-bin.tar.gz.sha256' "$FAKE/curl.log"
check "install без суммы: в pin — сумма с CDN" grep -qx "TELEPORT_SHA256=$TB_SHA" "$STATE/installed-pin"

echo "== хук install: та же версия, другая сумма — тарбол заново и перезапуск =="
# 2026-10-26: форк v18.10.0-stvor.3 -> stvor.4 — X.Y.Z та же, TELEPORT_SHA256 другая;
# хук отвечал «уже установлен». Сумма поставленного тарбола — $STATE/installed-pin.
pin(){ cat "$STATE/installed-pin" 2>/dev/null | tr '\n' '|'; }
up_line(){ hk upgrade TELEPORT_VERSION=18.11.0 TELEPORT_MIRROR=https://mirror.example.org "$@" 2>&1; }
new_root
rm -f "$ROOT/usr/local/bin/teleport"
make_tarball 18.11.0 stvor.3; sha3="$TB_SHA"
hk install TELEPORT_VERSION=18.11.0 TELEPORT_SHA256="$sha3" TELEPORT_MIRROR=https://mirror.example.org >/dev/null 2>&1
eq "pin: версия и сумма поставленного тарбола" "TELEPORT_VERSION=18.11.0|TELEPORT_SHA256=$sha3|" "$(pin)"
eq "pin: 0600" 600 "$(stat -c %a "$STATE/installed-pin")"
make_tarball 18.11.0 stvor.4; sha4="$TB_SHA"
check "фикстура: у сборок разные суммы" test "$sha3" != "$sha4"
: > "$FAKE/curl.log"; : > "$FAKE/systemctl.log"
msg="$(up_line TELEPORT_SHA256="$sha4")"; rc=$?
eq "другая сумма: код 0" 0 "$rc"
check_not "другая сумма: не «уже установлен»" grep -q 'уже установлен' <<< "$msg"
check "другая сумма: тарбол скачан заново" grep -q 'teleport-v18.11.0-linux-amd64-bin.tar.gz' "$FAKE/curl.log"
check "другая сумма: бинарь новой сборки" grep -qx '# build stvor.4' "$ROOT/usr/local/bin/teleport"
check "другая сумма: try-restart агента" grep -qx -- '--no-block try-restart teleport.service' <<< "$(slog)"
check "другая сумма: сказано о пересборке" grep -q 'сумма набора сменилась' <<< "$msg"
eq "другая сумма: pin — новая сумма" "TELEPORT_VERSION=18.11.0|TELEPORT_SHA256=$sha4|" "$(pin)"
: > "$FAKE/curl.log"; : > "$FAKE/systemctl.log"
msg="$(up_line TELEPORT_SHA256="$sha4")"; rc=$?
eq "та же сумма: код 0" 0 "$rc"
check "та же сумма: уже установлен" grep -q 'уже установлен' <<< "$msg"
check_not "та же сумма: ничего не скачивал" test -s "$FAKE/curl.log"
check_not "та же сумма: без перезапуска" grep -q 'try-restart' <<< "$(slog)"
# Installed before the pin was recorded: the sum of the binary is unknown — with
# TELEPORT_SHA256 the tarball comes once more, then the pin holds.
rm -f "$STATE/installed-pin"
: > "$FAKE/curl.log"
msg="$(up_line TELEPORT_SHA256="$sha4")"; rc=$?
eq "pin нет: код 0" 0 "$rc"
check "pin нет: тарбол скачан" test -s "$FAKE/curl.log"
eq "pin нет: pin записан" "TELEPORT_VERSION=18.11.0|TELEPORT_SHA256=$sha4|" "$(pin)"
# Without TELEPORT_SHA256 (the .sha256 of the CDN): the version alone, as before.
: > "$FAKE/curl.log"
msg="$(up_line)"; rc=$?
check "без суммы, та же версия: уже установлен" grep -q 'уже установлен' <<< "$msg"
check_not "без суммы, та же версия: ничего не скачивал" test -s "$FAKE/curl.log"
# A pin of another version (the binary was replaced by hand): the tarball anew.
printf 'TELEPORT_VERSION=18.10.0\nTELEPORT_SHA256=%s\n' "$sha4" > "$STATE/installed-pin"
: > "$FAKE/curl.log"
up_line TELEPORT_SHA256="$sha4" >/dev/null
check "pin другой версии: тарбол скачан" test -s "$FAKE/curl.log"
# The sum does not match: the pin is not the new one — dropped before the download,
# so a replacement cut short never looks done (restore.sh of Stvor falls back to its recipe).
bad_sha="$(printf 'e%.0s' {1..64})"
make_tarball 18.12.0
msg="$(hk upgrade TELEPORT_VERSION=18.12.0 TELEPORT_SHA256="$bad_sha" TELEPORT_MIRROR=https://mirror.example.org 2>&1)"; rc=$?
check "сумма не совпала: отказ" test "$rc" -ne 0
check "сумма не совпала: текст" grep -q 'sha256 не совпал' <<< "$msg"
check_not "сумма не совпала: в pin нет новой версии" grep -qs '18.12.0' "$STATE/installed-pin"
check_not "сумма не совпала: в pin нет чужой суммы" grep -qs "$bad_sha" "$STATE/installed-pin"
check "сумма не совпала: pin снят до скачивания" test ! -e "$STATE/installed-pin"
check "сумма не совпала: прежний бинарь на месте" grep -q 'v18.11.0' <<< "$("$ROOT/usr/local/bin/teleport" version)"

new_root
rm -f "$ROOT/usr/local/bin/teleport"
make_tarball 18.11.0
msg="$(hk install TELEPORT_VERSION=18.11.0 TELEPORT_SHA256="$(printf '0%.0s' {1..64})" TELEPORT_MIRROR=https://mirror.example.org 2>&1)"; rc=$?
check "install: сумма не та — отказ" test "$rc" -ne 0
check "install: сумма не та — текст" grep -q 'sha256 не совпал' <<< "$msg"
check_not "install: сумма не та — бинаря нет" test -e "$ROOT/usr/local/bin/teleport"
: > "$FAKE/curl.log"
cp "$FAKE/tarball" "$TMP/local.tar.gz"
msg="$(hk install TELEPORT_VERSION=18.11.0 TELEPORT_SHA256="$TB_SHA" TELEPORT_MIRROR=https://mirror.example.org \
    TELEPORT_TARBALL="$TMP/local.tar.gz" 2>&1)"; rc=$?
check "install: TARBALL и MIRROR вместе — отказ" test "$rc" -ne 0
check "install: TARBALL и MIRROR — текст" grep -q 'взаимоисключимы' <<< "$msg"
check_not "install: TARBALL и MIRROR — без скачивания" test -s "$FAKE/curl.log"
msg="$(hk install TELEPORT_VERSION=18.11.0 TELEPORT_TARBALL="$TMP/local.tar.gz" 2>&1)"; rc=$?
check "install: TARBALL без суммы — отказ" test "$rc" -ne 0
msg="$(hk install TELEPORT_VERSION=18.11.0 TELEPORT_SHA256="$TB_SHA" TELEPORT_TARBALL="$TMP/local.tar.gz" 2>&1)"; rc=$?
eq "install: офлайн из TARBALL — код 0" 0 "$rc"
check "install: офлайн — бинарь на месте" grep -q 'v18.11.0' <<< "$("$ROOT/usr/local/bin/teleport" version)"
check_not "install: офлайн — curl не зовётся" test -s "$FAKE/curl.log"

echo "== хук install: раздача портала TELEPORT_DIST + TELEPORT_TAG =="
# The portal answers <base>/teleport/<tag>/<tarball> with 302 to a signed S3 link.
DIST=https://stvor.example.org/dist
TAG=v18.10.0-stvor.5
# agent_files [<proxy>] — what stvor-agent v2 lays: its config and the pinned roots.
agent_files(){
    mkdir -p "$ROOT/etc/stvor-agent"
    printf 'url=https://stvor.example.org/robot-api/v1\n' > "$ROOT/etc/stvor-agent/token"
    [[ -n "${1:-}" ]] && printf 'proxy=%s\r\n' "$1" >> "$ROOT/etc/stvor-agent/token"
    echo '-----BEGIN CERTIFICATE-----' > "$ROOT/etc/stvor-agent/roots.pem"
}
new_root
rm -f "$ROOT/usr/local/bin/teleport"
make_tarball 18.10.0 stvor.5
agent_files
msg="$(hk install TELEPORT_VERSION=18.10.0 TELEPORT_SHA256="$TB_SHA" TELEPORT_DIST="$DIST/" TELEPORT_TAG="$TAG" \
    HTTPS_PROXY=http://env-proxy:3128 https_proxy=http://env-proxy:3128 ALL_PROXY=http://env-proxy:3128 2>&1)"; rc=$?
eq "dist: код 0" 0 "$rc"
dl="$(grep -- ' -o ' "$FAKE/curl.log")"
check "dist: только корни агента (--cacert roots.pem)" grep -qF -- "--cacert $ROOT/etc/stvor-agent/roots.pem --capath " <<< "$dl"
check_not "dist: --capath не системный" grep -qE -- '--capath /etc/ssl' <<< "$dl"
check "dist: без proxy= — прокси явно нет" grep -qF -- "--noproxy *" <<< "$dl"
check_not "dist: прокси окружения curl не видит" test -s "$FAKE/curl.env"
check "dist: URL <база>/teleport/<тег>/<тарбол>" \
    grep -qE " https://stvor\.example\.org/dist/teleport/v18\.10\.0-stvor\.5/teleport-v18\.10\.0-linux-amd64-bin\.tar\.gz$" "$FAKE/curl.log"
check "dist: curl -q первым (без ~/.curlrc), идёт по редиректу" grep -qE -- '^-q -fL ' "$FAKE/curl.log"
check "dist: только https, и в редиректе" grep -q -- '--proto =https --proto-redir =https' "$FAKE/curl.log"
check "dist: бинарь сборки форка" grep -qx '# build stvor.5' "$ROOT/usr/local/bin/teleport"
check_not "dist: .sha256 с CDN не запрашивался" grep -q '\.sha256' "$FAKE/curl.log"
eq "dist: pin — сумма и тег сборки" "TELEPORT_VERSION=18.10.0|TELEPORT_SHA256=$TB_SHA|TELEPORT_TAG=$TAG|" "$(tr '\n' '|' < "$STATE/installed-pin")"
# A pin written before the tag was kept: the same set gains the tag without a download.
printf 'TELEPORT_VERSION=18.10.0\nTELEPORT_SHA256=%s\n' "$TB_SHA" > "$STATE/installed-pin"
: > "$FAKE/curl.log"
hk install TELEPORT_VERSION=18.10.0 TELEPORT_SHA256="$TB_SHA" TELEPORT_DIST="$DIST/" TELEPORT_TAG="$TAG" >/dev/null 2>&1
eq "dist: старый pin — код 0" 0 "$?"
check_not "dist: старый pin — без скачивания" grep -q ' -o ' "$FAKE/curl.log"
eq "dist: старый pin — тег дописан" "TELEPORT_VERSION=18.10.0|TELEPORT_SHA256=$TB_SHA|TELEPORT_TAG=$TAG|" "$(tr '\n' '|' < "$STATE/installed-pin")"
# proxy= of the agent config: passed to curl explicitly, the environment is not.
new_root
rm -f "$ROOT/usr/local/bin/teleport"
make_tarball 18.10.0 stvor.5
agent_files http://proxy.lan:3128
msg="$(hk install TELEPORT_VERSION=18.10.0 TELEPORT_SHA256="$TB_SHA" TELEPORT_DIST="$DIST/" TELEPORT_TAG="$TAG" \
    HTTPS_PROXY=http://env-proxy:3128 NO_PROXY='*' 2>&1)"; rc=$?
eq "dist, proxy=: код 0" 0 "$rc"
dl="$(grep -- ' -o ' "$FAKE/curl.log")"
eq "dist, proxy=: прокси из token — в конфиге stdin" "http://proxy.lan:3128" "$(cat "$FAKE/curl.proxy" 2>/dev/null)"
check "dist, proxy=: конфиг со stdin (-K -)" grep -qF -- " -K - " <<< "$dl"
check_not "dist, proxy=: прокси не в argv" grep -qF -- "proxy.lan" <<< "$dl"
check_not "dist, proxy=: без --noproxy" grep -qF -- "--noproxy" <<< "$dl"
check_not "dist, proxy=: прокси окружения curl не видит" test -s "$FAKE/curl.env"
# The user and password of the proxy are a secret too: the proxy goes on the stdin of
# curl in its config (-K -), never in the argv (/proc/*/cmdline is world-readable)
# nor in a file of the disk; a quote and a backslash in it are escaped.
new_root
rm -f "$ROOT/usr/local/bin/teleport"
make_tarball 18.10.0 stvor.5
PX='http://us"er:pa\ss@proxy.lan:3128'
agent_files "$PX"
printf '%s' 'pa\ss' > "$FAKE/needle"
msg="$(hk install TELEPORT_VERSION=18.10.0 TELEPORT_SHA256="$TB_SHA" TELEPORT_DIST="$DIST/" TELEPORT_TAG="$TAG" 2>&1)"; rc=$?
eq "dist, прокси с паролем: код 0" 0 "$rc"
eq "dist, прокси с паролем: адрес целиком в конфиге stdin" "$PX" "$(cat "$FAKE/curl.proxy" 2>/dev/null)"
check_not "dist, прокси с паролем: кавычка в значении экранирована" test -s "$FAKE/curl.config-bad"
check_not "dist, прокси с паролем: пароля нет в argv" grep -qF -- 'pa\ss' "$FAKE/curl.log"
check_not "dist, прокси с паролем: пароля нет в журнале" grep -qF -- 'pa\ss' <<< "$msg"
eq "dist, прокси с паролем: во время curl пароль только в конфиге агента" \
    "$ROOT/etc/stvor-agent/token" "$(sort -u "$FAKE/curl.secret-files" 2>/dev/null)"
# proxy= that is not an address: a refusal, not a download without the proxy.
new_root
rm -f "$ROOT/usr/local/bin/teleport"
make_tarball 18.10.0 stvor.5
agent_files 'http://a b'
msg="$(hk install TELEPORT_VERSION=18.10.0 TELEPORT_SHA256="$TB_SHA" TELEPORT_DIST="$DIST/" TELEPORT_TAG="$TAG" 2>&1)"; rc=$?
check "dist, кривой proxy=: отказ" test "$rc" -ne 0
has "dist, кривой proxy=: причина" "— не адрес" "$msg"
check_not "dist, кривой proxy=: без скачивания" grep -qs -- ' -o ' "$FAKE/curl.log"
# The access token of the agent (/run/stvor-agent/access-token, tmpfs): the bearer of
# the download, on the stdin of curl (-H @-) — never in a file of the disk (/var/tmp:
# a deleted file stays in the free blocks), nor in the argv of curl.
TOK=AbCdEfGhIjKlMnOpQrStUvWxYz0123456789-_abcde
new_root
rm -f "$ROOT/usr/local/bin/teleport"
make_tarball 18.10.0 stvor.5
agent_files; mkdir -p "$ROOT/run/stvor-agent"; printf '%s\n' "$TOK" > "$ROOT/run/stvor-agent/access-token"
printf '%s' "$TOK" > "$FAKE/needle"
msg="$(hk install TELEPORT_VERSION=18.10.0 TELEPORT_SHA256="$TB_SHA" TELEPORT_DIST="$DIST/" TELEPORT_TAG="$TAG" 2>&1)"; rc=$?
eq "dist, токен агента: код 0" 0 "$rc"
dl="$(grep -- ' -o ' "$FAKE/curl.log")"
check "dist, токен агента: заголовок в конфиге со stdin (-K -)" grep -qF -- " -K - " <<< "$dl"
check_not "dist, токен агента: заголовок не из файла" grep -qF -- "-H @" <<< "$dl"
check "dist, токен агента: файлы под корнем проверены во время curl" test -s "$FAKE/curl.secret-files"
eq "dist, токен агента: во время curl токен только в файле агента" \
    "$ROOT/run/stvor-agent/access-token" "$(sort -u "$FAKE/curl.secret-files" 2>/dev/null)"
check_not "dist, токен агента: токена нет в argv" grep -qF -- "$TOK" "$FAKE/curl.log"
check_not "dist, токен агента: токена нет в журнале" grep -qF -- "$TOK" <<< "$msg"
check "dist, токен агента: Authorization: Bearer" grep -qx "Authorization: Bearer $TOK" "$FAKE/curl.headers"
# A token file not of the form: no header (the portal answers 401 itself), no leak.
new_root
rm -f "$ROOT/usr/local/bin/teleport"
make_tarball 18.10.0 stvor.5
agent_files; mkdir -p "$ROOT/run/stvor-agent"; printf 'bad token\n' > "$ROOT/run/stvor-agent/access-token"
msg="$(hk install TELEPORT_VERSION=18.10.0 TELEPORT_SHA256="$TB_SHA" TELEPORT_DIST="$DIST/" TELEPORT_TAG="$TAG" 2>&1)"; rc=$?
eq "dist, кривой токен: код 0" 0 "$rc"
check_not "dist, кривой токен: без заголовка" test -s "$FAKE/curl.headers"
has "dist, кривой токен: предупреждение" "не токен" "$msg"
# The token lives minutes, the attempts of a large download may take longer: every
# attempt reads the token file again — the one the agent renewed meanwhile — and the
# header file holds only the current token.
TOK2=ZyXwVuTsRqPoNmLkJiHgFeDcBa9876543210_-edcba
new_root
rm -f "$ROOT/usr/local/bin/teleport"
make_tarball 18.10.0 stvor.5
agent_files; mkdir -p "$ROOT/run/stvor-agent"; printf '%s\n' "$TOK" > "$ROOT/run/stvor-agent/access-token"
printf '%s\n' "$TOK2" > "$FAKE/token.next"; echo 1 > "$FAKE/cuts"
msg="$(hk install TELEPORT_VERSION=18.10.0 TELEPORT_SHA256="$TB_SHA" TELEPORT_DIST="$DIST/" TELEPORT_TAG="$TAG" 2>&1)"; rc=$?
eq "dist, токен обновлён между попытками: код 0" 0 "$rc"
eq "dist, токен обновлён между попытками: две попытки" 2 "$(grep -c -- ' -o ' "$FAKE/curl.log")"
eq "dist, токен обновлён между попытками: заголовки попыток" \
    "Authorization: Bearer $TOK|Authorization: Bearer $TOK2" "$(paste -sd'|' "$FAKE/curl.headers")"
check_not "dist, токен обновлён между попытками: токенов нет в argv" grep -qE -- "$TOK|$TOK2" "$FAKE/curl.log"
check_not "dist, токен обновлён между попытками: ни одного файла заголовка" \
    grep -qE -- "-H @[^-]" "$FAKE/curl.log"
# No token yet when the download starts (the hook came right after the agent asked for
# it, before the file was written): the token written during the cut attempt goes with
# the next one.
new_root
rm -f "$ROOT/usr/local/bin/teleport"
make_tarball 18.10.0 stvor.5
agent_files
printf '%s\n' "$TOK" > "$FAKE/token.next"; echo 1 > "$FAKE/cuts"
msg="$(hk install TELEPORT_VERSION=18.10.0 TELEPORT_SHA256="$TB_SHA" TELEPORT_DIST="$DIST/" TELEPORT_TAG="$TAG" 2>&1)"; rc=$?
eq "dist, токен появился между попытками: код 0" 0 "$rc"
eq "dist, токен появился между попытками: две попытки" 2 "$(grep -c -- ' -o ' "$FAKE/curl.log")"
check_not "dist, токен появился между попытками: первая без заголовка" \
    grep -qF -- "-K -" <<< "$(grep -m1 -- ' -o ' "$FAKE/curl.log")"
eq "dist, токен появился между попытками: вторая с Bearer" \
    "Authorization: Bearer $TOK" "$(paste -sd'|' "$FAKE/curl.headers")"
# The same for the pinned roots of the agent (a stand with its own CA): written during
# the cut attempt — the next one trusts only them.
new_root
rm -f "$ROOT/usr/local/bin/teleport"
make_tarball 18.10.0 stvor.5
agent_files; rm -f "$ROOT/etc/stvor-agent/roots.pem"
echo '-----BEGIN CERTIFICATE-----' > "$FAKE/roots.next"; echo 1 > "$FAKE/cuts"
msg="$(hk install TELEPORT_VERSION=18.10.0 TELEPORT_SHA256="$TB_SHA" TELEPORT_DIST="$DIST/" TELEPORT_TAG="$TAG" 2>&1)"; rc=$?
eq "dist, корни появились между попытками: код 0" 0 "$rc"
check_not "dist, корни появились между попытками: первая по системным" \
    grep -qF -- "--cacert" <<< "$(grep -m1 -- ' -o ' "$FAKE/curl.log")"
check "dist, корни появились между попытками: вторая только по корням агента" \
    grep -qF -- "--cacert $ROOT/etc/stvor-agent/roots.pem --capath " <<< "$(grep -- ' -o ' "$FAKE/curl.log" | tail -n 1)"
# A token file that turned bad between attempts: the attempt goes with the token read
# before (the portal judges it), not without one.
new_root
rm -f "$ROOT/usr/local/bin/teleport"
make_tarball 18.10.0 stvor.5
agent_files; mkdir -p "$ROOT/run/stvor-agent"; printf '%s\n' "$TOK" > "$ROOT/run/stvor-agent/access-token"
printf 'bad token\n' > "$FAKE/token.next"; echo 1 > "$FAKE/cuts"
msg="$(hk install TELEPORT_VERSION=18.10.0 TELEPORT_SHA256="$TB_SHA" TELEPORT_DIST="$DIST/" TELEPORT_TAG="$TAG" 2>&1)"; rc=$?
eq "dist, токен испорчен между попытками: код 0" 0 "$rc"
eq "dist, токен испорчен между попытками: прежний токен" \
    "Authorization: Bearer $TOK|Authorization: Bearer $TOK" "$(paste -sd'|' "$FAKE/curl.headers")"
# No agent at all (installed without a binding ticket): the system roots, https only,
# no proxy — Teleport does not depend on the agent.
new_root
rm -f "$ROOT/usr/local/bin/teleport"
make_tarball 18.10.0 stvor.5
rm -r -f "$ROOT/etc/stvor-agent"
msg="$(hk install TELEPORT_VERSION=18.10.0 TELEPORT_SHA256="$TB_SHA" TELEPORT_DIST="$DIST/" TELEPORT_TAG="$TAG" \
    HTTPS_PROXY=http://env-proxy:3128 2>&1)"; rc=$?
eq "dist без агента: код 0" 0 "$rc"
dl="$(grep -- ' -o ' "$FAKE/curl.log")"
check_not "dist без агента: без --cacert" grep -qF -- "--cacert" <<< "$dl"
check_not "dist без агента: без --capath" grep -qF -- "--capath" <<< "$dl"
check "dist без агента: только https, и в редиректе" grep -qF -- '--proto =https --proto-redir =https' <<< "$dl"
check "dist без агента: прокси явно нет" grep -qF -- "--noproxy *" <<< "$dl"
check_not "dist без агента: прокси окружения curl не видит" test -s "$FAKE/curl.env"
check_not "dist без агента: без заголовка" grep -qF -- "-H @" <<< "$dl"
check "dist без агента: бинарь сборки форка" grep -qx '# build stvor.5' "$ROOT/usr/local/bin/teleport"
# The agent config without roots.pem (not registered yet): the system roots, its proxy=.
new_root
rm -f "$ROOT/usr/local/bin/teleport"
make_tarball 18.10.0 stvor.5
agent_files http://proxy.lan:3128; rm -f "$ROOT/etc/stvor-agent/roots.pem"
msg="$(hk install TELEPORT_VERSION=18.10.0 TELEPORT_SHA256="$TB_SHA" TELEPORT_DIST="$DIST/" TELEPORT_TAG="$TAG" 2>&1)"; rc=$?
eq "dist без roots.pem: код 0" 0 "$rc"
dl="$(grep -- ' -o ' "$FAKE/curl.log")"
check_not "dist без roots.pem: без --cacert" grep -qF -- "--cacert" <<< "$dl"
eq "dist без roots.pem: прокси из token в конфиге stdin" "http://proxy.lan:3128" "$(cat "$FAKE/curl.proxy" 2>/dev/null)"
check_not "dist без roots.pem: прокси не в argv" grep -qF -- "proxy.lan" <<< "$dl"
# The sum still guards the tarball on the system roots.
new_root
rm -f "$ROOT/usr/local/bin/teleport"
make_tarball 18.10.0 stvor.5
msg="$(hk install TELEPORT_VERSION=18.10.0 TELEPORT_SHA256="$(printf '0%.0s' {1..64})" TELEPORT_DIST="$DIST/" TELEPORT_TAG="$TAG" 2>&1)"; rc=$?
check "dist без агента, чужая сумма: отказ" test "$rc" -ne 0
has "dist без агента, чужая сумма: причина" "sha256 не совпал" "$msg"
check_not "dist без агента, чужая сумма: бинаря нет" test -e "$ROOT/usr/local/bin/teleport"
# The mirror and the CDN are not the portal: the system roots, no --cacert.
check_not "зеркало: без корней агента" grep -qs -- '--cacert' <<< "$(grep -h -- 'mirror.example.org' "$TMP"/root.*/fake/curl.log 2>/dev/null)"
# refuse <what> <text> KEY=VALUE… — install refused before any download.
refuse(){
    local what="$1" text="$2"; shift 2
    : > "$FAKE/curl.log"
    msg="$(hk install TELEPORT_VERSION=18.10.0 "$@" 2>&1)"; rc=$?
    check "$what: отказ" test "$rc" -ne 0
    has "$what: текст" "$text" "$msg"
    check_not "$what: без скачивания" test -s "$FAKE/curl.log"
}
# 5.0.0: DIST without a tag takes the tag of the catalog pin — of its version only.
refuse "DIST без TAG, версия не пина" "без TELEPORT_TAG" TELEPORT_SHA256="$TB_SHA" TELEPORT_DIST="$DIST"
# 5.0.0: a tag without a source at the first install — the base of the bound agent; no agent — a refusal.
refuse "TAG без DIST и TARBALL, агента нет" "укажите TELEPORT_DIST (раздача Stvor) или TELEPORT_MIRROR" TELEPORT_SHA256="$TB_SHA" TELEPORT_TAG="$TAG"
refuse "MIRROR и TAG" "только с TELEPORT_DIST или TELEPORT_TARBALL" TELEPORT_SHA256="$TB_SHA" TELEPORT_TAG="$TAG" \
    TELEPORT_MIRROR=https://mirror.example.org
refuse "DIST и MIRROR" "взаимоисключим" TELEPORT_SHA256="$TB_SHA" TELEPORT_DIST="$DIST" TELEPORT_TAG="$TAG" \
    TELEPORT_MIRROR=https://mirror.example.org
cp "$FAKE/tarball" "$TMP/local.tar.gz"
refuse "DIST и TARBALL" "взаимоисключим" TELEPORT_SHA256="$TB_SHA" TELEPORT_DIST="$DIST" TELEPORT_TAG="$TAG" \
    TELEPORT_TARBALL="$TMP/local.tar.gz"
refuse "DIST по http" "ожидали https" TELEPORT_SHA256="$TB_SHA" TELEPORT_DIST=http://stvor.example.org/dist TELEPORT_TAG="$TAG"
refuse "тег не форка" "vX.Y.Z-stvor.N" TELEPORT_SHA256="$TB_SHA" TELEPORT_DIST="$DIST" TELEPORT_TAG=v18.10.0
refuse "тег другой версии" "TELEPORT_VERSION=18.10.0" TELEPORT_SHA256="$TB_SHA" TELEPORT_DIST="$DIST" TELEPORT_TAG=v18.11.0-stvor.1
refuse "DIST без суммы" "TELEPORT_DIST без TELEPORT_SHA256" TELEPORT_DIST="$DIST" TELEPORT_TAG="$TAG"
refuse "TARBALL и TAG без суммы" "TELEPORT_TARBALL без TELEPORT_SHA256" TELEPORT_TAG="$TAG" \
    TELEPORT_TARBALL="$TMP/local.tar.gz"
refuse "TARBALL и тег другой версии" "TELEPORT_VERSION=18.10.0" TELEPORT_SHA256="$TB_SHA" \
    TELEPORT_TAG=v18.11.0-stvor.1 TELEPORT_TARBALL="$TMP/local.tar.gz"

echo "== хук install: локальный TELEPORT_TARBALL + TELEPORT_TAG (тег — только происхождение) =="
new_root
rm -f "$ROOT/usr/local/bin/teleport"
make_tarball 18.10.0 stvor.5
cp "$FAKE/tarball" "$TMP/local.tar.gz"
: > "$FAKE/curl.log"
msg="$(hk install TELEPORT_VERSION=18.10.0 TELEPORT_SHA256="$TB_SHA" TELEPORT_TARBALL="$TMP/local.tar.gz" \
    TELEPORT_TAG="$TAG" 2>&1)"; rc=$?
eq "tarball+tag: код 0" 0 "$rc"
check "tarball+tag: бинарь сборки форка" grep -qx '# build stvor.5' "$ROOT/usr/local/bin/teleport"
check_not "tarball+tag: curl не зовётся" test -s "$FAKE/curl.log"
eq "tarball+tag: pin — сумма и тег сборки" "TELEPORT_VERSION=18.10.0|TELEPORT_SHA256=$TB_SHA|TELEPORT_TAG=$TAG|" "$(tr '\n' '|' < "$STATE/installed-pin")"
# The same set under a new tag: the pin is rewritten, the binary stays (no unpack).
rm -f "$TMP/local.tar.gz"
before="$(stat -c %Y.%i "$ROOT/usr/local/bin/teleport")"
msg="$(hk install TELEPORT_VERSION=18.10.0 TELEPORT_SHA256="$TB_SHA" TELEPORT_TARBALL="$TMP/local.tar.gz" \
    TELEPORT_TAG=v18.10.0-stvor.6 2>&1)"; rc=$?
eq "tarball+новый тег: код 0" 0 "$rc"
eq "tarball+новый тег: бинарь не переставлен" "$before" "$(stat -c %Y.%i "$ROOT/usr/local/bin/teleport")"
eq "tarball+новый тег: pin переписан" "TELEPORT_VERSION=18.10.0|TELEPORT_SHA256=$TB_SHA|TELEPORT_TAG=v18.10.0-stvor.6|" "$(tr '\n' '|' < "$STATE/installed-pin")"

echo "== 5.0.0: пин форка каталога =="
# The pin of the catalog: the fork build of Stvor, sums from SHA256SUMS of the release
# iamletenkov/teleport-oidc v18.11.1-stvor.4 (arm64 066471… is the vanilla 18.11.1 — not this).
PIN_FILE="$EXT/files/fork-pin.env"
eq "пин: версия" 18.11.1 "$(field TELEPORT_VERSION "$PIN_FILE")"
eq "пин: тег форка" v18.11.1-stvor.4 "$(field TELEPORT_TAG "$PIN_FILE")"
eq "пин: сумма amd64" 15e261a09b4591bf314d7dabe01926306fd6cf45205bcfdedf0448ddbe9b092b "$(field TELEPORT_SHA256_AMD64 "$PIN_FILE")"
eq "пин: сумма arm64" dc0e9dfedc94b601bc10b01e118841a8e78c5ea70e0658333204ab81779beaa5 "$(field TELEPORT_SHA256_ARM64 "$PIN_FILE")"
eq "пин: только эти четыре строки" "TELEPORT_SHA256_AMD64|TELEPORT_SHA256_ARM64|TELEPORT_TAG|TELEPORT_VERSION" \
    "$(grep -vE '^(#|$)' "$PIN_FILE" | cut -d= -f1 | LC_ALL=C sort | paste -sd'|')"
check "манифест: версия 5.0.0" grep -qx 'version: 5.0.0' "$EXT/extension.yaml"
check "манифест: TELEPORT_VERSION без версии по умолчанию" \
    grep -qE '^    TELEPORT_VERSION: \{.*default: "", empty: true' "$EXT/extension.yaml"

echo "== 5.0.0: первая установка без источника — раздача портала привязанного агента =="
# test_pin <version> <tag> <sha amd64> <sha arm64> — the pin of the staged copy (the
# tarballs of the tests are fakes: their sums are not the release's).
test_pin(){
    printf 'TELEPORT_VERSION=%s\nTELEPORT_TAG=%s\nTELEPORT_SHA256_AMD64=%s\nTELEPORT_SHA256_ARM64=%s\n' \
        "$1" "$2" "$3" "$4" > "$STAGED/files/fork-pin.env"
}
# agent_bound — stvor-agent v2 enrolled: url=<base>/robot-api/v1/labels, roots, access token.
agent_bound(){
    mkdir -p "$ROOT/etc/stvor-agent" "$ROOT/run/stvor-agent"
    printf 'url=https://stvor.example.org/robot-api/v1/labels\n' > "$ROOT/etc/stvor-agent/token"
    echo '-----BEGIN CERTIFICATE-----' > "$ROOT/etc/stvor-agent/roots.pem"
    printf '%s\n' "$TOK" > "$ROOT/run/stvor-agent/access-token"
}
PTAG=v18.11.1-stvor.4
OTHER_SHA="$(printf 'a%.0s' {1..64})"
new_root
rm -f "$ROOT/usr/local/bin/teleport"
make_tarball 18.11.1 stvor.4
test_pin 18.11.1 "$PTAG" "$TB_SHA" "$OTHER_SHA"
agent_bound
msg="$(hk install 2>&1)"; rc=$?
eq "по умолчанию: код 0" 0 "$rc"
check "по умолчанию: URL — раздача портала агента, тег пина" \
    grep -qE " https://stvor\.example\.org/dist/teleport/v18\.11\.1-stvor\.4/teleport-v18\.11\.1-linux-amd64-bin\.tar\.gz$" "$FAKE/curl.log"
check_not "по умолчанию: cdn.teleport.dev не зовётся" grep -q 'cdn\.teleport\.dev' "$FAKE/curl.log"
check_not "по умолчанию: .sha256 не запрашивался" grep -q '\.sha256' "$FAKE/curl.log"
check "по умолчанию: только https, и в редиректе" grep -q -- '--proto =https --proto-redir =https' "$FAKE/curl.log"
check "по умолчанию: токен агента — Bearer" grep -qx "Authorization: Bearer $TOK" "$FAKE/curl.headers"
check "по умолчанию: бинарь сборки форка" grep -qx '# build stvor.4' "$ROOT/usr/local/bin/teleport"
eq "по умолчанию: pin — версия, сумма amd64 и тег пина" "TELEPORT_VERSION=18.11.1|TELEPORT_SHA256=$TB_SHA|TELEPORT_TAG=$PTAG|" "$(pin)"
# arm64: the sum of its line of the pin.
new_root
rm -f "$ROOT/usr/local/bin/teleport"
printf '#!/bin/sh\necho arm64\n' > "$ROOT/bin/dpkg"
make_tarball 18.11.1 stvor.4
test_pin 18.11.1 "$PTAG" "$OTHER_SHA" "$TB_SHA"
agent_bound
msg="$(hk install 2>&1)"; rc=$?
eq "arm64: код 0" 0 "$rc"
check "arm64: тарбол linux-arm64" grep -qE "/teleport/v18\.11\.1-stvor\.4/teleport-v18\.11\.1-linux-arm64-bin\.tar\.gz$" "$FAKE/curl.log"
eq "arm64: pin — сумма arm64" "TELEPORT_VERSION=18.11.1|TELEPORT_SHA256=$TB_SHA|TELEPORT_TAG=$PTAG|" "$(pin)"
# Another architecture: no sum in the pin — a refusal before the download.
new_root
rm -f "$ROOT/usr/local/bin/teleport"
printf '#!/bin/sh\necho armhf\n' > "$ROOT/bin/dpkg"
make_tarball 18.11.1 stvor.4
test_pin 18.11.1 "$PTAG" "$TB_SHA" "$TB_SHA"
agent_bound
msg="$(hk install 2>&1)"; rc=$?
check "armhf: отказ" test "$rc" -ne 0
has "armhf: причина" "armhf" "$msg"
check_not "armhf: без скачивания" test -s "$FAKE/curl.log"
check_not "armhf: бинаря нет" test -e "$ROOT/usr/local/bin/teleport"
# No agent and no source: a clear refusal, no CDN, nothing half-installed.
new_root
rm -f "$ROOT/usr/local/bin/teleport"
make_tarball 18.11.1 stvor.4
test_pin 18.11.1 "$PTAG" "$TB_SHA" "$TB_SHA"
echo "$TB_SHA" > "$FAKE/cdn.sha256"
msg="$(hk install 2>&1)"; rc=$?
check "без агента и источника: отказ" test "$rc" -ne 0
has "без агента и источника: текст" "укажите TELEPORT_DIST (раздача Stvor) или TELEPORT_MIRROR" "$msg"
check_not "без агента и источника: без скачивания" test -s "$FAKE/curl.log"
check_not "без агента и источника: бинаря нет" test -e "$ROOT/usr/local/bin/teleport"
check_not "без агента и источника: pin нет" test -e "$STATE/installed-pin"
# The agent config holds no https address: a refusal, not a guess.
mkdir -p "$ROOT/etc/stvor-agent"; printf 'url=http://stvor.example.org/robot-api/v1/labels\n' > "$ROOT/etc/stvor-agent/token"
msg="$(hk install 2>&1)"; rc=$?
check "url= агента не https: отказ" test "$rc" -ne 0
has "url= агента не https: причина" "url=" "$msg"
check_not "url= агента не https: без скачивания" test -s "$FAKE/curl.log"
# An explicit version outside the pin, no tag: the pin does not name that build.
agent_bound
msg="$(hk install TELEPORT_VERSION=18.12.0 2>&1)"; rc=$?
check "версия не пина без тега: отказ" test "$rc" -ne 0
has "версия не пина без тега: причина" "без TELEPORT_TAG" "$msg"
check_not "версия не пина без тега: без скачивания" test -s "$FAKE/curl.log"

echo "== 5.0.0: явный TELEPORT_DIST без тега и суммы — из пина; явные побеждают =="
new_root
rm -f "$ROOT/usr/local/bin/teleport"
make_tarball 18.11.1 stvor.4
test_pin 18.11.1 "$PTAG" "$TB_SHA" "$OTHER_SHA"
msg="$(hk install TELEPORT_DIST=https://other.example.org/dist 2>&1)"; rc=$?
eq "DIST из пина: код 0" 0 "$rc"
check "DIST из пина: URL явной базы, тег пина" \
    grep -qE " https://other\.example\.org/dist/teleport/v18\.11\.1-stvor\.4/teleport-v18\.11\.1-linux-amd64-bin\.tar\.gz$" "$FAKE/curl.log"
eq "DIST из пина: pin" "TELEPORT_VERSION=18.11.1|TELEPORT_SHA256=$TB_SHA|TELEPORT_TAG=$PTAG|" "$(pin)"
# An explicit tag of another build: the sum of the pin is not its sum.
new_root
rm -f "$ROOT/usr/local/bin/teleport"
make_tarball 18.11.1 stvor.5
test_pin 18.11.1 "$PTAG" "$TB_SHA" "$OTHER_SHA"
msg="$(hk install TELEPORT_DIST=https://other.example.org/dist TELEPORT_TAG=v18.11.1-stvor.5 2>&1)"; rc=$?
check "DIST, чужой тег без суммы: отказ" test "$rc" -ne 0
has "DIST, чужой тег без суммы: причина" "TELEPORT_DIST без TELEPORT_SHA256" "$msg"
check_not "DIST, чужой тег без суммы: без скачивания" test -s "$FAKE/curl.log"
msg="$(hk install TELEPORT_DIST=https://other.example.org/dist TELEPORT_TAG=v18.11.1-stvor.5 TELEPORT_SHA256="$TB_SHA" 2>&1)"; rc=$?
eq "DIST, явные тег и сумма: код 0" 0 "$rc"
eq "DIST, явные тег и сумма: pin" "TELEPORT_VERSION=18.11.1|TELEPORT_SHA256=$TB_SHA|TELEPORT_TAG=v18.11.1-stvor.5|" "$(pin)"
# The CDN — explicit, the version of the pin, the .sha256 of the CDN (the fork sum is not it).
new_root
rm -f "$ROOT/usr/local/bin/teleport"
make_tarball 18.11.1
test_pin 18.11.1 "$PTAG" "$OTHER_SHA" "$OTHER_SHA"
echo "$TB_SHA" > "$FAKE/cdn.sha256"
msg="$(hk install TELEPORT_MIRROR=https://cdn.teleport.dev/ 2>&1)"; rc=$?
eq "CDN явно: код 0" 0 "$rc"
check "CDN явно: тарбол с CDN по его раскладке" \
    grep -qE ' https://cdn\.teleport\.dev/teleport-v18\.11\.1-linux-amd64-bin\.tar\.gz$' "$FAKE/curl.log"
check "CDN явно: сумма — .sha256 CDN" grep -q 'teleport-v18\.11\.1-linux-amd64-bin\.tar\.gz\.sha256' "$FAKE/curl.log"
eq "CDN явно: pin без тега" "TELEPORT_VERSION=18.11.1|TELEPORT_SHA256=$TB_SHA|" "$(pin)"

echo "== 5.0.0: upgrade 4.x → 5.0.0 — бинарь на месте: без сети и без перезапуска =="
# offline_upgrade <what> KEY=VALUE… — teleport.service runs, the network is down, no
# tarball anywhere; the catalog pin names another build. The hook must not download,
# restart or refuse — whatever the stored keys of 4.x are.
offline_upgrade(){
    local what="$1"; shift
    rm -f "$FAKE/tarball"; echo 7 > "$FAKE/net"; touch "$FAKE/active"
    test_pin 18.11.1 "$PTAG" "$OTHER_SHA" "$OTHER_SHA"
    : > "$FAKE/curl.log"; : > "$FAKE/systemctl.log"
    local before pin_before
    before="$(sha256sum < "$ROOT/usr/local/bin/teleport")"; pin_before="$(pin)"
    msg="$(hk upgrade "$@" 2>&1)"; rc=$?
    eq "$what: код 0" 0 "$rc"
    check_not "$what: без сети" test -s "$FAKE/curl.log"
    check_not "$what: без перезапуска" grep -qE 'restart' <<< "$(slog)"
    eq "$what: бинарь тот же" "$before" "$(sha256sum < "$ROOT/usr/local/bin/teleport")"
    eq "$what: pin тот же" "$pin_before" "$(pin)"
}
# (а) the image line TELEPORT_VERSION=18.10.0 (vanilla, no sum), no agent.
new_root
printf 'TELEPORT_VERSION=18.10.0\nTELEPORT_SHA256=%s\n' "$(printf 'b%.0s' {1..64})" > "$STATE/installed-pin"
offline_upgrade "класс (а) 18.10.0 официальный" TELEPORT_VERSION=18.10.0
has "класс (а): сказано, что бинарь не трогаю" "уже установлен" "$msg"
# The same without an installed pin (installed before 4.2.1) and with nothing stored.
new_root
offline_upgrade "класс (а) без pin и ключей"
# (б) the vanilla 18.11.1 — the version of the pin, another sum; the agent is bound.
new_root
fake_teleport 18.11.1 "$ROOT/usr/local/bin/teleport"
printf 'TELEPORT_VERSION=18.11.1\nTELEPORT_SHA256=%s\n' "$(printf 'c%.0s' {1..64})" > "$STATE/installed-pin"
agent_bound
offline_upgrade "класс (б) 18.11.1 официальный" TELEPORT_VERSION=18.11.1
# (в) connected: put by the connect script from TELEPORT_TARBALL + TELEPORT_TAG, the file is gone.
new_root
make_tarball 18.11.1 stvor.4
cp "$FAKE/tarball" "$TMP/conn.tar.gz"
hk install TELEPORT_VERSION=18.11.1 TELEPORT_SHA256="$TB_SHA" TELEPORT_TARBALL="$TMP/conn.tar.gz" TELEPORT_TAG="$PTAG" >/dev/null 2>&1
rm -f "$TMP/conn.tar.gz"
agent_bound
offline_upgrade "класс (в) подключённый" TELEPORT_VERSION=18.11.1 TELEPORT_SHA256="$TB_SHA" \
    TELEPORT_TARBALL="$TMP/conn.tar.gz" TELEPORT_TAG="$PTAG"
has "класс (в): уже установлен" "уже установлен" "$msg"
# A stored version other than the binary, no source: nothing changes, the operator is told why.
new_root
offline_upgrade "версия в настройках другая, источника нет" TELEPORT_VERSION=18.12.0
has "версия другая: предупреждение" "без источника" "$msg"
# The upgrade of a running agent still renders and reloads (not restarts) it.
new_root
echo up > "$FAKE/net"; echo join > "$FAKE/agent"
stvor_line >/dev/null 2>&1
offline_upgrade "зарегистрированный узел"
check "зарегистрированный узел: reload, не restart" grep -qx -- '--no-block reload teleport.service' <<< "$(slog)"
# An explicit sum not in place and no source: a refusal before any download.
new_root
rm -f "$FAKE/tarball"; : > "$FAKE/curl.log"
msg="$(hk upgrade TELEPORT_VERSION=18.10.0 TELEPORT_SHA256="$OTHER_SHA" 2>&1)"; rc=$?
check "явная сумма без источника: отказ" test "$rc" -ne 0
has "явная сумма без источника: причина" "источника нет" "$msg"
check_not "явная сумма без источника: без скачивания" test -s "$FAKE/curl.log"

echo "== 5.0.0: источник cream — база и ключ (cream 1.6.0) =="
check "манифест: cream >= 1.6.0" grep -qx 'cream: ">=1.6.0"' "$EXT/extension.yaml"
# cream 1.6.0 gives the install/upgrade hook of a source with a base or a key
# CREAM_SOURCE_NAME, CREAM_SOURCE_DIST and CREAM_SOURCE_TOKEN (cream ADR 0006, Р6).
SDIST=https://build.example.org/dist
STOK=sbk_SourceKey0123456789abcdefABCDEF
SRC_ENV=(CREAM_SOURCE_NAME=stvor CREAM_SOURCE_DIST="$SDIST" CREAM_SOURCE_TOKEN="$STOK")
# spy_env — coreutils under the root that note it in $FAKE/env-leak when $FAKE/needle
# is in their environment: the key must leave the environment before any child runs.
spy_env(){
    local c real renv rgrep
    renv="$(PATH="$BASE_PATH" command -v env)"; rgrep="$(PATH="$BASE_PATH" command -v grep)"
    for c in dirname basename mktemp install tar gzip sha256sum cut tr grep head tail awk rm mkdir cp stat env id; do
        [[ -e "$ROOT/bin/$c" ]] && continue
        real="$(PATH="$BASE_PATH" command -v "$c")" || continue
        printf '#!/bin/sh\nif %s | %s -qF -f "$FAKE/needle"; then echo %s >> "$FAKE/env-leak"; fi\nexec %s "$@"\n' \
            "$renv" "$rgrep" "$c" "$real" > "$ROOT/bin/$c"
        chmod +x "$ROOT/bin/$c"
    done
}
# src_root — no Teleport yet, the tarball of the pin build, the key as the needle.
src_root(){
    new_root
    rm -f "$ROOT/usr/local/bin/teleport"
    make_tarball 18.11.1 stvor.4
    test_pin 18.11.1 "$PTAG" "$TB_SHA" "$OTHER_SHA"
    printf '%s' "$STOK" > "$FAKE/needle"
    spy_env
}
# no_key_leak <what> — the key nowhere but in the config on the stdin of curl.
no_key_leak(){
    check_not "$1: ключа нет в argv curl" grep -qF -- "$STOK" "$FAKE/curl.log"
    check_not "$1: ключа нет в выводе" grep -qF -- "$STOK" <<< "$msg"
    check_not "$1: ключа нет в окружении детей" test -s "$FAKE/env-leak"
    check_not "$1: ключа нет в файлах под корнем" test -s "$FAKE/curl.secret-files"
    check_not "$1: ключа нет в pin" grep -qsF -- "$STOK" "$STATE/installed-pin"
}
src_url=" https://build\.example\.org/dist/teleport/v18\.11\.1-stvor\.4/teleport-v18\.11\.1-linux-amd64-bin\.tar\.gz$"
# The first install from the base and the key of the source, no agent.
src_root
msg="$(hk install "${SRC_ENV[@]}" 2>&1)"; rc=$?
eq "источник: код 0" 0 "$rc"
check "источник: тарбол с базы источника, тег пина" grep -qE "$src_url" "$FAKE/curl.log"
eq "источник: заголовок — ключ источника" "Authorization: Bearer $STOK" "$(sort -u "$FAKE/curl.headers" 2>/dev/null)"
check "источник: только https, и в редиректе" grep -q -- '--proto =https --proto-redir =https' "$FAKE/curl.log"
check_not "источник: заголовок не уходит на чужой хост редиректа" grep -q -- '--location-trusted' "$FAKE/curl.log"
check_not "источник: cdn.teleport.dev не зовётся" grep -q 'cdn\.teleport\.dev' "$FAKE/curl.log"
has "источник: сказано, откуда" "источника stvor" "$msg"
eq "источник: pin — версия, сумма и тег пина" "TELEPORT_VERSION=18.11.1|TELEPORT_SHA256=$TB_SHA|TELEPORT_TAG=$PTAG|" "$(pin)"
no_key_leak "источник"
# The key of the source wins over url= and the token of a bound agent.
src_root
agent_bound
msg="$(hk install "${SRC_ENV[@]}" 2>&1)"; rc=$?
eq "источник и агент: код 0" 0 "$rc"
check "источник и агент: база источника" grep -qE "$src_url" "$FAKE/curl.log"
check_not "источник и агент: раздача агента не зовётся" grep -q 'stvor\.example\.org' "$FAKE/curl.log"
eq "источник и агент: заголовок — только ключ источника" "Authorization: Bearer $STOK" "$(sort -u "$FAKE/curl.headers" 2>/dev/null)"
no_key_leak "источник и агент"
# A base without a key is no error (Р13): no Authorization, not the agent's token either.
src_root
agent_bound
msg="$(hk install CREAM_SOURCE_NAME=stvor CREAM_SOURCE_DIST="$SDIST" 2>&1)"; rc=$?
eq "база без ключа: код 0" 0 "$rc"
check "база без ключа: база источника" grep -qE "$src_url" "$FAKE/curl.log"
check_not "база без ключа: без Authorization" grep -qs 'Authorization' "$FAKE/curl.headers"
has "база без ключа: сказано" "без ключа" "$msg"
# A key without a base is not used: the agent's distribution with the agent's token.
src_root
agent_bound
msg="$(hk install CREAM_SOURCE_NAME=stvor CREAM_SOURCE_TOKEN="$STOK" 2>&1)"; rc=$?
eq "ключ без базы: код 0" 0 "$rc"
check "ключ без базы: раздача агента" grep -qE " https://stvor\.example\.org/dist/teleport/" "$FAKE/curl.log"
eq "ключ без базы: заголовок — токен агента" "Authorization: Bearer $TOK" "$(sort -u "$FAKE/curl.headers" 2>/dev/null)"
no_key_leak "ключ без базы"
src_root
msg="$(hk install CREAM_SOURCE_NAME=stvor CREAM_SOURCE_TOKEN="$STOK" 2>&1)"; rc=$?
check "ключ без базы и агента: отказ" test "$rc" -ne 0
has "ключ без базы и агента: текст" "укажите TELEPORT_DIST (раздача Stvor) или TELEPORT_MIRROR" "$msg"
check_not "ключ без базы и агента: без скачивания" test -s "$FAKE/curl.log"
no_key_leak "ключ без базы и агента"
# The distribution refuses the key: a clear refusal, nothing installed.
src_refused(){ # <what> <code> <text> [env…]
    local what="$1" code="$2" text="$3"; shift 3
    src_root
    echo "$code" > "$FAKE/http-code"
    msg="$(hk install "$@" 2>&1)"; rc=$?
    check "$what: отказ" test "$rc" -ne 0
    has "$what: текст" "$text" "$msg"
    check_not "$what: бинаря нет" test -e "$ROOT/usr/local/bin/teleport"
    check_not "$what: pin нет" test -e "$STATE/installed-pin"
    check_not "$what: тарбол не качался" grep -q -- ' -C - ' "$FAKE/curl.log"
    no_key_leak "$what"
}
src_refused "401 с ключом" 401 "ключ источника stvor не принят" "${SRC_ENV[@]}"
src_refused "403 с ключом" 403 "ключ источника stvor не принят" "${SRC_ENV[@]}"
src_refused "401 без ключа" 401 "у источника stvor нет ключа" CREAM_SOURCE_NAME=stvor CREAM_SOURCE_DIST="$SDIST"
src_refused "404" 404 "нет на раздаче" "${SRC_ENV[@]}"
# Explicit keys win over the source: its key never goes to another base.
src_root
msg="$(hk install "${SRC_ENV[@]}" TELEPORT_DIST=https://other.example.org/dist 2>&1)"; rc=$?
eq "явный DIST и источник: код 0" 0 "$rc"
check "явный DIST и источник: явная база" grep -qE " https://other\.example\.org/dist/teleport/" "$FAKE/curl.log"
check_not "явный DIST и источник: база источника не зовётся" grep -q 'build\.example\.org' "$FAKE/curl.log"
check_not "явный DIST и источник: ключ источника не ушёл" grep -qsF -- "$STOK" "$FAKE/curl.headers"
no_key_leak "явный DIST и источник"
src_root
echo "$TB_SHA" > "$FAKE/cdn.sha256"
msg="$(hk install "${SRC_ENV[@]}" TELEPORT_MIRROR=https://mirror.example.org TELEPORT_SHA256="$TB_SHA" 2>&1)"; rc=$?
eq "явный MIRROR и источник: код 0" 0 "$rc"
check "явный MIRROR и источник: зеркало" grep -q 'https://mirror\.example\.org/binaries/teleport/18\.11\.1/' "$FAKE/curl.log"
check_not "явный MIRROR и источник: ключ источника не ушёл" grep -qsF -- "$STOK" "$FAKE/curl.headers"
no_key_leak "явный MIRROR и источник"
src_root
cp "$FAKE/tarball" "$TMP/src-local.tar.gz"
msg="$(hk install "${SRC_ENV[@]}" TELEPORT_TARBALL="$TMP/src-local.tar.gz" TELEPORT_SHA256="$TB_SHA" TELEPORT_TAG="$PTAG" 2>&1)"; rc=$?
eq "явный TARBALL и источник: код 0" 0 "$rc"
check_not "явный TARBALL и источник: без сети" test -s "$FAKE/curl.log"
no_key_leak "явный TARBALL и источник"
# External values are checked before the network: a base not https or with
# credentials, a key not of the form.
src_bad(){ # <what> <text> [env…]
    local what="$1" text="$2"; shift 2
    src_root
    msg="$(hk install "$@" 2>&1)"; rc=$?
    check "$what: отказ" test "$rc" -ne 0
    has "$what: текст" "$text" "$msg"
    check_not "$what: без сети" test -s "$FAKE/curl.log"
}
src_bad "база http" "CREAM_SOURCE_DIST" CREAM_SOURCE_NAME=stvor CREAM_SOURCE_DIST=http://build.example.org/dist CREAM_SOURCE_TOKEN="$STOK"
src_bad "база с учётными данными" "CREAM_SOURCE_DIST" CREAM_SOURCE_NAME=stvor CREAM_SOURCE_DIST=https://u:p@build.example.org/dist
src_bad "база с запросом" "CREAM_SOURCE_DIST" CREAM_SOURCE_NAME=stvor CREAM_SOURCE_DIST='https://build.example.org/dist?x=1'
src_bad "ключ короткий" "CREAM_SOURCE_TOKEN" CREAM_SOURCE_NAME=stvor CREAM_SOURCE_DIST="$SDIST" CREAM_SOURCE_TOKEN=short
src_bad "ключ с переводом строки" "CREAM_SOURCE_TOKEN" CREAM_SOURCE_NAME=stvor CREAM_SOURCE_DIST="$SDIST" \
    CREAM_SOURCE_TOKEN="$STOK"$'\n'"header = \"X: y\""
check_not "ключ с переводом строки: значения нет в выводе" grep -qF -- 'X: y' <<< "$msg"
# A name of the source not of the form is not echoed.
src_root
msg="$(hk install CREAM_SOURCE_NAME='a$(id)b' CREAM_SOURCE_DIST="$SDIST" CREAM_SOURCE_TOKEN="$STOK" 2>&1)"; rc=$?
eq "кривое имя источника: код 0" 0 "$rc"
check_not "кривое имя источника: не в выводе" grep -qF -- 'a$(id)b' <<< "$msg"
# The binary in place: nothing is downloaded, even from a source with a key (Р14).
new_root
printf '%s' "$STOK" > "$FAKE/needle"
spy_env
offline_upgrade "бинарь на месте, источник с ключом" "${SRC_ENV[@]}"
no_key_leak "бинарь на месте, источник с ключом"
new_root
printf '%s' "$STOK" > "$FAKE/needle"
spy_env
rm -f "$FAKE/tarball"; : > "$FAKE/curl.log"
msg="$(hk install "${SRC_ENV[@]}" 2>&1)"; rc=$?
eq "повторный install, источник с ключом: код 0" 0 "$rc"
check_not "повторный install, источник с ключом: без сети" test -s "$FAKE/curl.log"
no_key_leak "повторный install, источник с ключом"

echo "== хук install: обрыв на LTE — повтор с докачкой =="
new_root
rm -f "$ROOT/usr/local/bin/teleport"
make_tarball 18.11.0
echo 2 > "$FAKE/cuts"
msg="$(hk install TELEPORT_VERSION=18.11.0 TELEPORT_SHA256="$TB_SHA" TELEPORT_MIRROR=https://mirror.example.org 2>&1)"; rc=$?
eq "обрыв: код 0" 0 "$rc"
eq "обрыв: три вызова curl" 3 "$(grep -c 'teleport-v18.11.0-linux-amd64-bin.tar.gz' "$FAKE/curl.log")"
check "обрыв: каждый — повтор на любой ошибке" bash -c '! grep -v -- "--retry 5 --retry-all-errors" "$1"' _ "$FAKE/curl.log"
check "обрыв: каждый — докачка частичного файла" bash -c '! grep -v -- " -C - -o " "$1"' _ "$FAKE/curl.log"
check "обрыв: тарбол собран из частей (сумма сошлась)" grep -q 'v18.11.0' <<< "$("$ROOT/usr/local/bin/teleport" version)"
check "обрыв: пауза перед докачкой растёт" grep -qx 'sleep 5|sleep 10' <<< "$(grep -E '^sleep (5|10)$' "$FAKE/sleep.log" | paste -s -d '|' -)"
has "обрыв: попытка в журнале" "попытка 1/5" "$msg"
new_root
rm -f "$ROOT/usr/local/bin/teleport"
make_tarball 18.11.0
echo 9 > "$FAKE/cuts"
msg="$(hk install TELEPORT_VERSION=18.11.0 TELEPORT_SHA256="$TB_SHA" TELEPORT_MIRROR=https://mirror.example.org 2>&1)"; rc=$?
check "попытки кончились: отказ" test "$rc" -ne 0
eq "попытки кончились: пять вызовов curl" 5 "$(grep -c 'teleport-v18.11.0' "$FAKE/curl.log")"
has "попытки кончились: текст" "тарбол не скачался" "$msg"
check_not "попытки кончились: pin не записан" test -e "$STATE/installed-pin"
# curl 7.68 (focal, Jetson Nano) does not know --retry-all-errors and would refuse the call.
new_root
rm -f "$ROOT/usr/local/bin/teleport"
make_tarball 18.13.0
echo 7.68.0 > "$FAKE/curl.version"
echo "$TB_SHA" > "$FAKE/cdn.sha256"
msg="$(hk install TELEPORT_VERSION=18.13.0 TELEPORT_MIRROR=https://cdn.teleport.dev 2>&1)"; rc=$?
eq "curl 7.68: код 0" 0 "$rc"
check "curl 7.68: --retry 5 есть" bash -c '! grep -v -- "--retry 5 " "$1"' _ "$FAKE/curl.log"
check_not "curl 7.68: без --retry-all-errors" grep -q -- '--retry-all-errors' "$FAKE/curl.log"
check "curl 7.68: .sha256 тоже с повтором" grep -q -- '--retry 5 .*\.sha256$' "$FAKE/curl.log"
# retry_all <what> — install over a fresh root; prints yes when the download had --retry-all-errors.
retry_all(){
    new_root
    rm -f "$ROOT/usr/local/bin/teleport"
    make_tarball 18.11.0
    "$@"
    hk install TELEPORT_VERSION=18.11.0 TELEPORT_SHA256="$TB_SHA" TELEPORT_MIRROR=https://mirror.example.org >/dev/null 2>&1 \
        || { echo "install-failed"; return; }
    if grep -q -- '--retry-all-errors' "$FAKE/curl.log"; then echo yes; else echo no; fi
}
eq "curl 7.71.0 — граница: флаг есть" yes "$(retry_all eval 'echo 7.71.0 > "$FAKE/curl.version"')"
eq "curl 7.70.9 — флага нет" no "$(retry_all eval 'echo 7.70.9 > "$FAKE/curl.version"')"
eq "curl 8.0.0 — флаг есть" yes "$(retry_all eval 'echo 8.0.0 > "$FAKE/curl.version"')"
eq "curl --version с ошибкой — запасной --retry 5" no "$(retry_all eval ': > "$FAKE/curl.version.fail"')"
eq "curl --version — мусор: запасной --retry 5" no "$(retry_all eval 'echo "garbage x.y" > "$FAKE/curl.version.raw"')"
eq "curl --version — пусто: запасной --retry 5" no "$(retry_all eval ': > "$FAKE/curl.version.raw"')"

echo "== хук install: сервер без Range (curl 33) — частичный файл сброшен, заново с нуля =="
new_root
rm -f "$ROOT/usr/local/bin/teleport"
make_tarball 18.11.0
echo 1 > "$FAKE/cuts"; : > "$FAKE/norange"
msg="$(hk install TELEPORT_VERSION=18.11.0 TELEPORT_SHA256="$TB_SHA" TELEPORT_MIRROR=https://mirror.example.org 2>&1)"; rc=$?
eq "33: код 0" 0 "$rc"
eq "33: три вызова — обрыв, отказ докачки, с нуля" 3 "$(grep -c 'tar\.gz$' "$FAKE/curl.log")"
check "33: сервер отказал в докачке" grep -qx norange "$FAKE/curl.log"
has "33: в журнале код" "curl 33" "$msg"
check "33: сумма сошлась — бинарь на месте" grep -q 'v18.11.0' <<< "$("$ROOT/usr/local/bin/teleport" version)"

new_root
mkdir -p "$ROOT/var/lib/teleport"; echo 12345678-0000 > "$HOST_UUID"
PHASE=build; SYSTEMD=0
msg="$(hk install 2>&1)"; rc=$?
PHASE=live; SYSTEMD=1
check "install в build с регистрацией — отказ" test "$rc" -ne 0
check "install в build с регистрацией — текст" grep -q 'одной нодой на все копии' <<< "$msg"

echo "== хук remove: регистрация, бинарь и состояние стёрты =="
new_root
echo up > "$FAKE/net"; echo join > "$FAKE/agent"
stvor_line >/dev/null 2>&1
: > "$FAKE/systemctl.log"
check "remove: код 0" hk remove 2>/dev/null
check_not "remove: регистрации нет" test -e "$HOST_UUID"
check_not "remove: бинаря нет" test -e "$ROOT/usr/local/bin/teleport"
check_not "remove: состояния нет" test -e "$STATE"
check_not "remove: teleport.yaml нет" test -e "$ROOT/etc/teleport.yaml"
check "remove: агент выключен" grep -qx 'disable --now teleport.service' <<< "$(slog)"
check "remove: path-юниты выключены" grep -qx 'disable --now teleport-apps.path teleport-token.path' <<< "$(slog)"

echo "== типы ручек: teleport.sh и extension.yaml совпадают =="
while IFS= read -r line; do
    key="${line%%]=*}"; key="${key#*[}"; t="${line#*]=}"
    t="${t#\'}"; t="${t%\'}"
    if [[ "$t" == bool ]]; then
        check "тип $key — bool в манифесте" grep -qE "^    $key: \{type: bool" "$EXT/extension.yaml"
    else
        check "тип $key совпадает с манифестом" grep -qF "$key: {type: '$t'" "$EXT/extension.yaml"
    fi
done < <(cat "${LIB[@]}" | sed -n '/^declare -A KEY_TYPE=(/,/^)/p' | grep -E '^\s+\[TELEPORT_')

echo "== юниты =="
U="$EXT/files"
check "служба повтора: после network-online" grep -qx 'After=network-online.target' "$U/teleport-join.service"
check "служба повтора: Wants network-online" grep -qx 'Wants=network-online.target' "$U/teleport-join.service"
check "служба повтора: условие — файл ожидания" grep -qx 'ConditionPathExists=/var/lib/cream/ext/teleport/join-pending' "$U/teleport-join.service"
check "служба повтора: зовёт join-retry через cream, ждёт блокировку join (≥ 6m)" \
    grep -qx 'ExecStart=/usr/bin/cream run --lock-timeout 6m teleport join-retry' "$U/teleport-join.service"
# The wait for the lock (6 min) plus the action itself (timeout 5m) fit the unit.
eq "служба повтора: TimeoutStartSec вмещает ожидание и действие" "TimeoutStartSec=12min" \
    "$(grep '^TimeoutStartSec=' "$U/teleport-join.service")"
check "служба повтора: при каждой загрузке" grep -qx 'WantedBy=multi-user.target' "$U/teleport-join.service"
check "таймер: раз в минуту" grep -qx 'OnCalendar=minutely' "$U/teleport-join.timer"
check "путь файла ожидания — тот же, что в библиотеке" grep -q 'JOIN_PENDING="$STATE/join-pending"' "${LIB[@]}"
check "teleport.service: ExecStartPre — render через cream" grep -qx 'ExecStartPre=/usr/bin/cream run teleport render' "$U/teleport.service"
check "teleport.service: ExecReload — render через cream" grep -qx 'ExecReload=/usr/bin/cream run teleport render' "$U/teleport.service"
# A restart inside set-managed: lock ≤ 20 s + restart + confirmation ≤ 30 s
# within the 90 s of the stvor-agent adapter; the default stop is 90 s alone.
check "teleport.service: TimeoutStopSec=30s" grep -qx 'TimeoutStopSec=30s' "$U/teleport.service"
# HUP without /bin/kill (procps is not in minimal images) and to the newest
# Teleport process, not the MainPID that may be draining: the action `hup`
# (lock: none, the bash builtin kill), after render.
eq "teleport.service: ExecReload — render, затем cream run teleport hup" "render hup" \
    "$(grep '^ExecReload=' "$U/teleport.service" | sed 's/.*teleport render$/render/; s/.*teleport hup$/hup/' | tr '\n' ' ' | sed 's/ $//')"
# Every command an Exec* line of a unit runs exists on the machine: cream, the
# Teleport binary of the extension, systemctl of systemd, or platform.commands.
unit_cmds_unknown="$(python3 - "$EXT" <<'PY'
import glob, os, sys, yaml
ext = sys.argv[1]
m = yaml.safe_load(open(os.path.join(ext, "extension.yaml")))
known = set(m["platform"].get("commands", [])) | {"cream", "teleport", "systemctl"}
bad = []
for u in sorted(glob.glob(os.path.join(ext, "files", "teleport*.service"))):
    for line in open(u):
        k, _, v = line.strip().partition("=")
        if k.startswith("Exec") and v:
            cmd = os.path.basename(v.lstrip("-@:+!").split()[0])
            if cmd not in known:
                bad.append(f"{os.path.basename(u)}:{cmd}")
print(" ".join(bad))
PY
)"
eq "Exec* юнитов зовут только известные команды" "" "$unit_cmds_unknown"
# validate.unit_lock warns about teleport-join.service (join-retry),
# teleport-token.service (scrub-token) and teleport-apps.service (reload-apps):
# exclusive actions from Exec*. The
# deadlock of §7.3 needs a lock holder that waits for the job of such a unit;
# here none does — only enable/disable and --no-block starts of the timer.
# Keep it so: no blocking start/restart/reload of these units anywhere.
check_not "держатель блокировки не ждёт job юнитов повтора, стирания и приложений" \
    bash -c "grep -hE 'systemctl[^#]*(start|restart|reload|enable --now)[^#]*(JOIN_SERVICE|JOIN_TIMER|teleport-join|teleport-token\.service|teleport-apps\.service)' \
        \"\$1\"/files/teleport.sh \"\$1\"/files/teleport-core.sh \"\$1\"/hooks/* \"\$1\"/actions/* | grep -v -- --no-block" _ "$EXT"
check "teleport-apps.path: apps.d" grep -qx 'PathChanged=/etc/cream/teleport/apps.d' "$U/teleport-apps.path"
check "teleport-apps.path: command-labels.d" grep -qx 'PathChanged=/etc/cream/teleport/command-labels.d' "$U/teleport-apps.path"
check "teleport-apps.service: reload-apps, ждёт блокировку" grep -qx 'ExecStart=/usr/bin/cream run --lock-timeout 6m teleport reload-apps' "$U/teleport-apps.service"
check "teleport-token.service: RemainAfterExit" grep -qx 'RemainAfterExit=yes' "$U/teleport-token.service"
check "teleport-token.service: scrub-token ждёт блокировку join" \
    grep -qx 'ExecStart=/usr/bin/cream run --lock-timeout 6m teleport scrub-token' "$U/teleport-token.service"
check_not "юниты без путей bisquite" grep -q bisquite "$U"/teleport*.service "$U"/teleport*.path "$U"/teleport*.timer
if command -v systemd-analyze >/dev/null 2>&1; then
    check "systemd-analyze verify юнитов" bash -c '
        d="$(mktemp -d)"; cp "$1"/teleport*.service "$1"/teleport*.path "$1"/teleport*.timer "$d/"
        sed -i "s|/usr/bin/cream|/bin/true|; s|/usr/local/bin/teleport|/bin/true|" "$d"/*
        out="$(cd "$d" && systemd-analyze verify --man=no ./teleport.service ./teleport-join.service ./teleport-join.timer \
            ./teleport-apps.path ./teleport-apps.service ./teleport-token.path ./teleport-token.service 2>&1)"
        rc=$?; rm -r -f -- "$d"; [[ $rc -eq 0 ]] || { echo "$out" >&2; exit 1; }' _ "$U"
fi

echo
echo "проверок: $((pass + fail)), не прошло: $fail"
(( fail == 0 ))
