#!/usr/bin/env bash
# shellcheck disable=SC2016  # literal $… in fakes and python is the test data
# Тесты обёртки stvor-agent (cream/v1): манифест, пин каталога, хуки
# install/upgrade/remove/apply — на подменённом корне, с поддельными curl,
# dpkg, dpkg-query, systemctl и stvor-agent в PATH. Хук запускается так, как
# его зовёт cream (спека cream §6.3): окружение очищено, ключи домена —
# переменными, CREAM_EXT_DIR — копия расширения с тестовым пином. Пакет —
# подставной файл: проверяется, откуда он берётся, что сверяется по sha256 и
# уходит в dpkg -i, а не сам пакет (его тесты — в репозитории stvor-agent).
# root, systemd и сеть не нужны.
#
# Drop-in командной метки раскладывает cream (`files` манифеста), поэтому он
# проверяется по манифесту всегда, а живьём — настоящим cream в контейнере
# debian:12 (install кладёт файл, remove убирает), если есть cream:
# CREAM_DEB=<.deb> или кеш пина tools/cream-pin.env, и docker. Нет — строка
# «пропущено», не молчание.
#
#   extensions/debian/stvor-agent/tests/test-stvor-agent.sh        код 0 — все проверки прошли

set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
EXT="$(dirname "$HERE")"
REPO="$(cd "$EXT/../../.." && pwd)"

TMP="$(mktemp -d)"
trap 'rm -r -f -- "$TMP"' EXIT

pass=0; fail=0
ok(){ pass=$((pass + 1)); }
exec 3>&2
bad(){ fail=$((fail + 1)); echo "FAIL: $*" >&3; }
check(){ local what="$1"; shift; if "$@"; then ok; else bad "$what"; fi; }
check_not(){ local what="$1"; shift; if "$@"; then bad "$what"; else ok; fi; }
eq(){ local what="$1" want="$2" got="$3"; if [[ "$want" == "$got" ]]; then ok; else bad "$what: ждали [$want], получили [$got]"; fi; }

DIST=https://portal.example.org/dist
MIRROR=https://portal.example.org/dist/teleport
BASE_PATH="$PATH"
TOKEN="tok-$RANDOM$RANDOM-label-secret"

# ---------------------------------------------------------------------------
# A scratch root per scenario.
#   $ROOT/ext           copy of the extension (CREAM_EXT_DIR), test pin inside
#   $ROOT/bin           fakes, first in PATH
#   $FAKE/arch          dpkg --print-architecture (amd64 by default)
#   $FAKE/installed     version dpkg-query reports as installed (absent — none)
#   $FAKE/curl-fails    exists — every download fails
#   $FAKE/disable-fails exists — `stvor-agent disable` exits 1
#   $FAKE/deb-<arch>    what a download of stvor-agent_*_<arch>.deb returns
#   $FAKE/calls         one line per call of a fake, in order
#   $FAKE/<fake>.argv, $FAKE/<fake>.env   argv and environment of every call
new_root(){
    ROOT="$(mktemp -d "$TMP/root.XXXXXX")"
    FAKE="$ROOT/fake"
    mkdir -p "$ROOT/bin" "$FAKE" "$ROOT/tmp" "$ROOT/etc/stvor-agent"
    cp -a "$EXT" "$ROOT/ext"
    # As cream lays it: without tests/ (their literals are not files of the machine).
    rm -r -f -- "$ROOT/ext/tests"
    # The labels token of an enabled agent: no hook may touch it.
    printf 'url=https://portal.example.org/robot-api/v1/labels\ntoken=%s\n' "$TOKEN" > "$ROOT/etc/stvor-agent/token"
    local f
    for f in curl dpkg dpkg-query systemctl stvor-agent; do
        {
            echo '#!/usr/bin/env bash'
            printf 'FAKE=%q\n' "$FAKE"
            printf 'me=%q\n' "$f"
            echo 'printf "%s\n" "$*" >> "$FAKE/$me.argv"; env >> "$FAKE/$me.env"'
        } > "$ROOT/bin/$f"
    done
    cat >> "$ROOT/bin/curl" <<'EOF'
if [[ "${1:-}" == --version ]]; then
    echo "curl $(cat "$FAKE/curl.version" 2>/dev/null || echo 8.5.0) (x86_64-pc-linux-gnu) libcurl"; exit 0
fi
# $FAKE/needle: a secret; every file under the root holding it while curl runs
# (the header written to disk) is listed in $FAKE/curl.secret-files.
if [[ -f "$FAKE/needle" ]]; then
    { grep -rlF --exclude-dir=fake -f "$FAKE/needle" -- "$(dirname "$FAKE")" || true; } >> "$FAKE/curl.secret-files"
fi
out=""; url=""; wfmt=""
while (( $# )); do
    case "$1" in
        -o) out="$2"; shift 2 ;;
        -w) wfmt="$2"; shift 2 ;;
        -H) [[ "$2" == @* ]] && cat "${2#@}" >> "$FAKE/curl.headers"; shift 2 ;;
        --retry|--retry-delay|--connect-timeout|--speed-limit|--speed-time|--proto|--max-redirs) shift 2 ;;
        -*) shift ;;
        *) url="$1"; shift ;;
    esac
done
echo "curl $url" >> "$FAKE/calls"
# -w '%{http_code}': the status of the answer; $FAKE/curl-status — the distribution
# answers that (401, 404…), curl -f exits 22; $FAKE/curl-fails — no answer at all (000).
code(){ [[ "$wfmt" != '%{http_code}' ]] || printf '%s' "$1"; }
[[ -f "$FAKE/curl-fails" ]] && { code 000; exit 7; }
[[ -f "$FAKE/curl-status" ]] && { code "$(cat "$FAKE/curl-status")"; exit 22; }
code 200
case "$url" in
    *_amd64.deb) src="$FAKE/deb-amd64" ;;
    *_arm64.deb) src="$FAKE/deb-arm64" ;;
    *) exit 22 ;;
esac
[[ -n "$out" ]] || exit 2
cat "$src" > "$out"
EOF
    cat >> "$ROOT/bin/dpkg" <<'EOF'
case "$1" in
    --print-architecture) cat "$FAKE/arch" 2>/dev/null || echo amd64 ;;
    -i) echo "dpkg -i $(basename "$2") $(sha256sum < "$2" | cut -d' ' -f1)" >> "$FAKE/calls" ;;
    -r) echo "dpkg -r $2" >> "$FAKE/calls" ;;
    *) exit 2 ;;
esac
EOF
    cat >> "$ROOT/bin/dpkg-query" <<'EOF'
[[ -f "$FAKE/installed" ]] || { echo "dpkg-query: no packages found matching stvor-agent" >&2; exit 1; }
printf 'install ok installed %s' "$(cat "$FAKE/installed")"
EOF
    cat >> "$ROOT/bin/systemctl" <<'EOF'
echo "systemctl $*" >> "$FAKE/calls"
EOF
    cat >> "$ROOT/bin/stvor-agent" <<'EOF'
echo "stvor-agent $*" >> "$FAKE/calls"
if [[ "$*" == "status --json" ]]; then
    cat "$FAKE/status.json" 2>/dev/null
    exit "$(cat "$FAKE/status-rc" 2>/dev/null || echo 0)"
fi
[[ -f "$FAKE/disable-fails" && "$1" == disable ]] && exit 1
exit 0
EOF
    chmod +x "$ROOT/bin/"*
    echo "fake stvor-agent amd64 $RANDOM" > "$FAKE/deb-amd64"
    echo "fake stvor-agent arm64 $RANDOM" > "$FAKE/deb-arm64"
    SUM_AMD64="$(sha256sum < "$FAKE/deb-amd64" | cut -d' ' -f1)"
    SUM_ARM64="$(sha256sum < "$FAKE/deb-arm64" | cut -d' ' -f1)"
    pin 4.0.0 "$SUM_AMD64" "$SUM_ARM64"
}
# pin <version> <sum amd64> <sum arm64>: the catalog pin of the copy.
pin(){
    printf '# test pin\nSTVOR_AGENT_PIN_VERSION=%s\nSTVOR_AGENT_PIN_SHA256_AMD64=%s\nSTVOR_AGENT_PIN_SHA256_ARM64=%s\n' \
        "$1" "$2" "$3" > "$ROOT/ext/files/pin.env"
}
# hook <name> [KEY=VALUE…]: run a hook the way cream does — clean
# environment, every key of the domain present (empty by default).
hook(){
    local name="$1"; shift
    env -i PATH="$ROOT/bin:$BASE_PATH" LANG=C.UTF-8 TMPDIR="$ROOT/tmp" \
        CREAM_PHASE="${PHASE:-live}" CREAM_EXT=stvor-agent CREAM_EXT_VERSION=4.0.0 \
        CREAM_EXT_DIR="$ROOT/ext" CREAM_ETC_DIR="$ROOT/etc/cream/stvor-agent" \
        CREAM_STATE_DIR="$ROOT/var/lib/cream/ext/stvor-agent" CREAM_ROOT="$ROOT" \
        CREAM_CONFIG_FILE="$ROOT/etc/cream/stvor-agent/config" CREAM_SECRETS_FILE="$ROOT/etc/cream/stvor-agent/secrets" \
        STVOR_AGENT_VERSION= STVOR_AGENT_SHA256= STVOR_AGENT_MIRROR= STVOR_AGENT_DIST= STVOR_AGENT_DEB= STVOR_AGENT_AUTH_FILE= \
        STVOR_AGENT_INTERVAL=60 STVOR_AGENT_LOG_LEVEL=info \
        "$@" "$ROOT/ext/hooks/$name"
}
# action <name> [KEY=VALUE…]: run actions/<name> as `cream run` does; stdout only.
action(){
    local name="$1"; shift
    env -i PATH="$ROOT/bin:$BASE_PATH" LANG=C.UTF-8 TMPDIR="$ROOT/tmp" \
        CREAM_PHASE=live CREAM_EXT=stvor-agent CREAM_ACTION="$name" \
        CREAM_EXT_DIR="$ROOT/ext" CREAM_ROOT="$ROOT" "$@" "$ROOT/ext/actions/$name" 2>/dev/null
}
calls(){ cat "$FAKE/calls" 2>/dev/null; }
net(){ grep '^curl ' "$FAKE/calls" 2>/dev/null; }
installed(){ grep '^dpkg -[ir] ' "$FAKE/calls" 2>/dev/null; }
pure(){ bash -c 'source "$1"; shift; "$@"' _ "$EXT/files/agent.sh" "$@"; }
# token_leaked: the labels token in argv or environment of any fake.
token_leaked(){ grep -rqF -- "$TOKEN" "$FAKE"/*.argv "$FAKE"/*.env 2>/dev/null; }
workdir_left(){ [[ -n "$(ls -A "$ROOT/tmp")" ]]; }

# ===========================================================================
echo "== манифест =="
# manifest <python expression over m>: the expressions are this file's own
# literals, never outside input — eval is the point of the helper.
manifest(){
    python3 - "$EXT/extension.yaml" "$1" <<'PY'
import sys, yaml
m = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))
v = eval(sys.argv[2], {"m": m})
print(v if isinstance(v, str) else repr(v))
PY
}
eq "schema" cream/v1 "$(manifest 'm["schema"]')"
eq "name" stvor-agent "$(manifest 'm["name"]')"
check "version — 4.x (patch поднимает agent-bump)" grep -qE '^4\.[0-9]+\.[0-9]+$' <<< "$(manifest 'm["version"]')"
# 1.6.0: the hooks get the base and the key of the source (CREAM_SOURCE_DIST, CREAM_SOURCE_TOKEN).
eq "cream" '>=1.6.0' "$(manifest 'm["cream"]')"
eq "arch" "['amd64', 'arm64']" "$(manifest 'm["platform"]["arch"]')"
# Jetson Nano (L4T R32) is Ubuntu 20.04: the agent is a static Go binary, its
# unit (Type=exec, ProtectClock) needs systemd >= 245 — focal has 245.
eq "os: Debian >= 12, Ubuntu >= 20.04" "[{'id': 'debian', 'version': '>=12'}, {'id': 'ubuntu', 'version': '>=20.04'}]" \
    "$(manifest 'm["platform"]["os"]')"
eq "targets" "{'build': 'exec', 'live': 'yes'}" "$(manifest 'm["targets"]')"
eq "provides" "['stvor-agent']" "$(manifest 'm["provides"]')"
# Без жёсткой зависимости от teleport: скрипт установки портала ставит агент и
# делает enroll до `cream install teleport`; drop-in метки cream кладёт и без
# teleport (Р11), а render teleport подхватит его при своей установке.
eq "depends: нет (teleport ставится после агента)" "None" "$(manifest 'm.get("depends")')"
eq "хуки" "['apply', 'install', 'remove', 'upgrade']" "$(manifest 'sorted(m["hooks"])')"
eq "действия — только status (здоровье, cream v1 без хука check)" "['status']" "$(manifest 'sorted(m.get("actions") or {})')"
eq "status: json, без замка, только live" "json none ['live']" \
    "$(manifest '" ".join([m["actions"]["status"]["output"], m["actions"]["status"]["lock"], repr(m["actions"]["status"]["phases"])])')"
check "actions/status исполняемый" test -x "$EXT/actions/status"
# Пакет сам заводит пользователя телеметрии и включает её юнит (postinst):
# обёртка в это не вмешивается.
check_not "обёртка не маскирует юниты и не заводит пользователей" \
    grep -rqE '^[^#]*(systemctl[^#]* mask|useradd|groupadd|adduser|systemd-sysusers)' "$EXT/hooks" "$EXT/actions" "$EXT/files/agent.sh"
for h in install upgrade remove apply; do
    check "hooks/$h исполняемый" test -x "$EXT/hooks/$h"
done
eq "ключи scope: install" "['STVOR_AGENT_AUTH_FILE', 'STVOR_AGENT_DEB', 'STVOR_AGENT_DIST', 'STVOR_AGENT_MIRROR', 'STVOR_AGENT_SHA256', 'STVOR_AGENT_VERSION']" \
    "$(manifest 'sorted(k for k, d in m["config"]["keys"].items() if d.get("scope") == "install")')"
eq "ключи scope: config" "['STVOR_AGENT_INTERVAL', 'STVOR_AGENT_LOG_LEVEL', 'STVOR_AGENT_NEIGHBORS_OFF']" \
    "$(manifest 'sorted(k for k, d in m["config"]["keys"].items() if d.get("scope", "config") == "config")')"
eq "секретных ключей нет (токен — не ручка cream)" "[]" \
    "$(manifest '[k for k, d in m["config"]["keys"].items() if d.get("secret")]')"
eq "STVOR_AGENT_INTERVAL по умолчанию" 60 "$(manifest 'm["config"]["keys"]["STVOR_AGENT_INTERVAL"]["default"]')"
eq "STVOR_AGENT_LOG_LEVEL" "enum:info,debug info" \
    "$(manifest 'm["config"]["keys"]["STVOR_AGENT_LOG_LEVEL"]["type"] + " " + m["config"]["keys"]["STVOR_AGENT_LOG_LEVEL"]["default"]')"
# Range 60–600 of the interval, by the type's own regular expression.
interval_ok(){
    python3 - "$EXT/extension.yaml" "$1" <<'PY'
import re, sys, yaml
t = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))["config"]["keys"]["STVOR_AGENT_INTERVAL"]["type"]
assert t.startswith("re:"), t
sys.exit(0 if re.search(t[3:], sys.argv[2]) else 1)
PY
}
for v in 60 61 99 100 300 599 600; do check "интервал $v допустим" interval_ok "$v"; done
for v in 0 59 601 1000 6000 060 '' 6a; do check_not "интервал '$v' — отказ" interval_ok "$v"; done
# 5.4.0: the local ban of neighbour sources — a comma list of mdns, lldp, wifi, all; empty — the portal policy.
neighbors_ok(){
    python3 - "$EXT/extension.yaml" "$1" <<'PY'
import re, sys, yaml
k = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))["config"]["keys"]["STVOR_AGENT_NEIGHBORS_OFF"]
assert k["type"].startswith("re:") and k.get("default", "") == "" and k.get("empty") is True, k
sys.exit(0 if re.search(k["type"][3:], sys.argv[2]) else 1)
PY
}
for v in mdns lldp wifi all mdns,wifi lldp,mdns,wifi; do check "запрет соседей '$v' допустим" neighbors_ok "$v"; done
for v in 'mdns,' ',mdns' 'arp' 'MDNS' 'mdns wifi' 'mdns;id' '$(id)'; do check_not "запрет соседей '$v' — отказ" neighbors_ok "$v"; done
eq "files — только drop-in командной метки" \
    "[{'src': 'files/stvor_agent.command-label', 'dst': '/etc/cream/teleport/command-labels.d/stvor_agent', 'mode': '0644'}]" \
    "$(manifest 'm["files"]')"
eq "drop-in: команда метки" "command=/usr/bin/stvor-agent version --label" "$(cat "$EXT/files/stvor_agent.command-label")"
check_not "хуки сами не трогают command-labels.d (файлом владеет cream)" grep -rq 'command-labels' "$EXT/hooks" "$EXT/files/agent.sh"
check_not "systemctl в хуках — только --no-block" grep -rqE 'systemctl (try-restart|restart|reload)' "$EXT/hooks" "$EXT/files/agent.sh"

echo "== пин каталога =="
pinval(){ grep -E "^$1=" "$EXT/files/pin.env" | tail -n1 | cut -d= -f2-; }
check "PIN_VERSION — X.Y.Z" grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$' <<< "$(pinval STVOR_AGENT_PIN_VERSION)"
check "PIN_SHA256_AMD64 — 64 hex" grep -qE '^[0-9a-f]{64}$' <<< "$(pinval STVOR_AGENT_PIN_SHA256_AMD64)"
check "PIN_SHA256_ARM64 — 64 hex" grep -qE '^[0-9a-f]{64}$' <<< "$(pinval STVOR_AGENT_PIN_SHA256_ARM64)"
if grep -q 'FICTITIOUS' "$EXT/files/pin.env"; then
    check "фиктивный пин помечен и в README" grep -q 'фиктивный' "$EXT/README.md"
fi

echo "== источник: чистые функции =="
eq "имя пакета" stvor-agent_4.0.0_arm64.deb "$(pure sa_deb_name 4.0.0 arm64)"
eq "раздача — каталог версии" "$DIST/stvor-agent/v4.0.0/stvor-agent_4.0.0_amd64.deb" "$(pure sa_url 4.0.0 amd64 '' "$DIST")"
eq "зеркало — плоско" "$MIRROR/stvor-agent_4.0.0_amd64.deb" "$(pure sa_url 4.0.0 amd64 "$MIRROR")"
eq "зеркало со слешем" "$MIRROR/stvor-agent_4.0.1_arm64.deb" "$(pure sa_url 4.0.1 arm64 "$MIRROR/")"

# ===========================================================================
echo "== install: выбор источника и сверка суммы =="
new_root
out="$(hook install STVOR_AGENT_DIST="$DIST" 2>&1)"; rc=$?
eq "пин каталога — код 0" 0 "$rc"
eq "пин каталога — файл версии пина с раздачи" "curl $DIST/stvor-agent/v4.0.0/stvor-agent_4.0.0_amd64.deb" "$(net)"
eq "пин каталога — dpkg -i того самого файла" "dpkg -i stvor-agent_4.0.0_amd64.deb $SUM_AMD64" "$(installed)"
check_not "рабочий каталог убран" workdir_left
check "подсказка про enable" grep -q 'stvor-agent enable' <<< "$out"
check_not "службу хук не трогает" grep -q '^systemctl\|^stvor-agent' <<< "$(calls)"

new_root; echo arm64 > "$FAKE/arch"
hook install STVOR_AGENT_DIST="$DIST" >/dev/null 2>&1; rc=$?
eq "arm64 — код 0" 0 "$rc"
eq "arm64 — свой файл и своя сумма" "curl $DIST/stvor-agent/v4.0.0/stvor-agent_4.0.0_arm64.deb
dpkg -i stvor-agent_4.0.0_arm64.deb $SUM_ARM64" "$(calls)"

new_root
hook install STVOR_AGENT_MIRROR="$MIRROR/" >/dev/null 2>&1; rc=$?
eq "зеркало — код 0" 0 "$rc"
eq "зеркало — файл плоско в базе" "curl $MIRROR/stvor-agent_4.0.0_amd64.deb" "$(net)"
check "зеркало — curl -q первым (без ~/.curlrc), повтор на любой ошибке (обрыв HTTP/2, 429)" \
    grep -q -- '^-q -fL --retry 5 --retry-all-errors --retry-delay 5 ' "$FAKE/curl.argv"
# The key of the builder (sbk_ of the portal) from a build secret: the bearer of the
# download, on the stdin of curl (-H @-) — never in a file on the disk of the machine
# (a deleted file stays in its free blocks and in the image), nor in the argv of curl,
# nor in the environment. The key file itself is the caller's (outside the root).
KEY=sbk_AbCdEfGhIjKlMnOpQrStUvWxYz0123456789-_abcde
new_root; printf '%s\n' "$KEY" > "$TMP/dist.key"; printf '%s' "$KEY" > "$FAKE/needle"
out="$(hook install STVOR_AGENT_MIRROR="$MIRROR" STVOR_AGENT_AUTH_FILE="$TMP/dist.key" 2>&1)"; rc=$?
eq "ключ /dist — код 0" 0 "$rc"
check "ключ /dist — заголовок со stdin (-H @-)" grep -qF -- ' -H @- ' "$FAKE/curl.argv"
check "ключ /dist — curl -q первым (без ~/.curlrc)" grep -q -- '^-q -fL ' "$FAKE/curl.argv"
eq "ключ /dist — Authorization: Bearer" "Authorization: Bearer $KEY" "$(cat "$FAKE/curl.headers" 2>/dev/null)"
check "ключ /dist — файлы под корнем проверены во время curl" test -f "$FAKE/curl.secret-files"
eq "ключ /dist — во время curl ни одного файла с ключом" "" "$(cat "$FAKE/curl.secret-files" 2>/dev/null)"
check_not "ключ /dist — после хука ни одного файла с ключом" grep -rqF --exclude-dir=fake -- "$KEY" "$ROOT"
check_not "ключ /dist — не в argv" grep -qF -- "$KEY" "$FAKE/curl.argv"
check_not "ключ /dist — не в окружении curl" grep -qF -- "$KEY" "$FAKE/curl.env"
check_not "ключ /dist — не в журнале хука" grep -qF -- "$KEY" <<< "$out"
check "ключ /dist — только https, и в редиректе" grep -qF -- '--proto =https --proto-redir =https' "$FAKE/curl.argv"
# A key over plain http: a refusal before any network — the key is never sent in clear.
new_root; printf '%s\n' "$KEY" > "$ROOT/tmp/dist.key"
out="$(hook install STVOR_AGENT_MIRROR=http://portal.example.org/dist/teleport STVOR_AGENT_AUTH_FILE="$ROOT/tmp/dist.key" 2>&1)"; rc=$?
check "ключ /dist по http — отказ" test "$rc" -ne 0
eq "ключ /dist по http — без скачивания" "" "$(net)"
check "ключ /dist по http — причина" grep -qF "только https" <<< "$out"
# No file (a later upgrade without the secret): a warning, the download without it.
new_root
out="$(hook install STVOR_AGENT_MIRROR="$MIRROR" STVOR_AGENT_AUTH_FILE="$ROOT/tmp/none.key" 2>&1)"; rc=$?
eq "ключ /dist, файла нет — код 0" 0 "$rc"
check_not "ключ /dist, файла нет — без заголовка" test -s "$FAKE/curl.headers"
check "ключ /dist, файла нет — предупреждение" grep -qF "STVOR_AGENT_AUTH_FILE" <<< "$out"
# Not a token (a space, a quote): a refusal before any download.
new_root; printf 'sbk_a b\n' > "$ROOT/tmp/bad.key"
out="$(hook install STVOR_AGENT_MIRROR="$MIRROR" STVOR_AGENT_AUTH_FILE="$ROOT/tmp/bad.key" 2>&1)"; rc=$?
check "ключ /dist не того вида — отказ" test "$rc" -ne 0
eq "ключ /dist не того вида — без скачивания" "" "$(net)"
check_not "ключ /dist не того вида — значение не в журнале" grep -qF 'sbk_a b' <<< "$out"
# Length 16..512 is checked apart from the character class (musl rejects a bound over
# 255 — the same check as openwrt/stvor-agent-openwrt): the bounds and a foreign character.
kkey(){ head -c "$1" /dev/zero | tr '\0' k; }
for bad in "$(kkey 15)" "$(kkey 513)" "$(kkey 20)!"; do
    new_root; printf '%s\n' "$bad" > "$ROOT/tmp/bad.key"
    out="$(hook install STVOR_AGENT_MIRROR="$MIRROR" STVOR_AGENT_AUTH_FILE="$ROOT/tmp/bad.key" 2>&1)"; rc=$?
    check "ключ /dist длиной ${#bad} (${bad: -1}) — отказ" test "$rc" -ne 0
    eq "ключ /dist длиной ${#bad} — без скачивания" "" "$(net)"
    check "ключ /dist длиной ${#bad} — причина" grep -qF "в файле не ключ" <<< "$out"
    check_not "ключ /dist длиной ${#bad} — значение не в журнале" grep -qF -- "$bad" <<< "$out"
done
for n in 16 512; do
    new_root; printf '%s\n' "$(kkey "$n")" > "$TMP/dist.key"
    hook install STVOR_AGENT_MIRROR="$MIRROR" STVOR_AGENT_AUTH_FILE="$TMP/dist.key" >/dev/null 2>&1; rc=$?
    eq "ключ /dist длиной $n — код 0" 0 "$rc"
    eq "ключ /dist длиной $n — Authorization: Bearer" "Authorization: Bearer $(kkey "$n")" \
        "$(cat "$FAKE/curl.headers" 2>/dev/null)"
done
# Without a base the key has nowhere to go: no source — a refusal.
new_root; printf '%s\n' "$KEY" > "$ROOT/tmp/dist.key"
out="$(hook install STVOR_AGENT_AUTH_FILE="$ROOT/tmp/dist.key" 2>&1)"; rc=$?
check "ключ /dist без раздачи и зеркала — отказ" test "$rc" -ne 0
eq "ключ /dist без раздачи и зеркала — ничего не сделано" "" "$(calls)"
check_not "ключ /dist без раздачи и зеркала — ключ не в журнале" grep -qF -- "$KEY" <<< "$out"
# GitHub — only by an explicit mirror (the files of a release lie flat).
new_root; GH_MIRROR=https://github.com/iamletenkov/stvor-agent/releases/download/v4.0.0
hook install STVOR_AGENT_MIRROR="$GH_MIRROR" >/dev/null 2>&1; rc=$?
eq "GitHub — только явным зеркалом" "0 curl $GH_MIRROR/stvor-agent_4.0.0_amd64.deb" "$rc $(net)"
# No source at all (no DEB, DIST, MIRROR and no base of the cream source) — a refusal
# that names the sources, before any network: by the pin and by the explicit pair, by
# either hook, on a live machine and in a build.
for h in install upgrade; do
    for v in "" 4.0.0; do
        for ph in live build; do
            new_root; what="$h $ph, версия «$v», источника нет"
            out="$(PHASE="$ph" hook "$h" STVOR_AGENT_VERSION="$v" STVOR_AGENT_SHA256="${v:+$SUM_AMD64}" 2>&1)"; rc=$?
            check "$what — отказ" test "$rc" -ne 0
            eq "$what — ни сети, ни dpkg" "" "$(calls)"
            check "$what — причина" grep -qF 'источника нет' <<< "$out"
            for k in STVOR_AGENT_DIST STVOR_AGENT_DEB STVOR_AGENT_MIRROR 'cream source add'; do
                check "$what — назван $k" grep -qF "$k" <<< "$out"
            done
            check_not "$what — рабочего каталога нет" workdir_left
        done
    done
done
# STVOR_AGENT_DIST — the distribution of the portal: <DIST>/stvor-agent/v<version>/<file>,
# the version of the pair or of the catalog pin — a raise of the pin needs no new address.
new_root
hook install STVOR_AGENT_DIST="$DIST/" >/dev/null 2>&1; rc=$?
eq "раздача — код 0" 0 "$rc"
eq "раздача — путь по версии пина" "curl $DIST/stvor-agent/v4.0.0/stvor-agent_4.0.0_amd64.deb" "$(net)"
eq "раздача — dpkg -i" "dpkg -i stvor-agent_4.0.0_amd64.deb $SUM_AMD64" "$(installed)"
check "раздача — только https, и в редиректе" grep -qF -- '--proto =https --proto-redir =https' "$FAKE/curl.argv"
new_root; echo arm64 > "$FAKE/arch"
hook install STVOR_AGENT_DIST="$DIST" >/dev/null 2>&1
eq "раздача arm64 — свой файл" "curl $DIST/stvor-agent/v4.0.0/stvor-agent_4.0.0_arm64.deb" "$(net)"
new_root
echo "fake stvor-agent 4.1.0" > "$FAKE/deb-amd64"
hook install STVOR_AGENT_DIST="$DIST" STVOR_AGENT_VERSION=4.1.0 \
    STVOR_AGENT_SHA256="$(sha256sum < "$FAKE/deb-amd64" | cut -d' ' -f1)" >/dev/null 2>&1; rc=$?
eq "раздача, явная версия — код 0" 0 "$rc"
eq "раздача, явная версия — её каталог" "curl $DIST/stvor-agent/v4.1.0/stvor-agent_4.1.0_amd64.deb" "$(net)"
# The key of the builder to the distribution — the stdin of curl, as to a mirror.
new_root; printf '%s\n' "$KEY" > "$TMP/dist.key"; printf '%s' "$KEY" > "$FAKE/needle"
out="$(hook install STVOR_AGENT_DIST="$DIST" STVOR_AGENT_AUTH_FILE="$TMP/dist.key" 2>&1)"; rc=$?
eq "раздача с ключом — код 0" 0 "$rc"
eq "раздача с ключом — Authorization: Bearer" "Authorization: Bearer $KEY" "$(cat "$FAKE/curl.headers" 2>/dev/null)"
check "раздача с ключом — -H @-" grep -qF -- ' -H @- ' "$FAKE/curl.argv"
eq "раздача с ключом — ни одного файла с ключом во время curl" "" "$(cat "$FAKE/curl.secret-files" 2>/dev/null)"
check_not "раздача с ключом — не в argv" grep -qF -- "$KEY" "$FAKE/curl.argv"
check_not "раздача с ключом — не в журнале" grep -qF -- "$KEY" <<< "$out"
# One source: the distribution with a mirror or a local .deb — a refusal before any network.
new_root
out="$(hook install STVOR_AGENT_DIST="$DIST" STVOR_AGENT_MIRROR="$MIRROR" 2>&1)"; rc=$?
check "раздача и зеркало — отказ" test "$rc" -ne 0
check "раздача и зеркало — причина" grep -q 'взаимоисключ' <<< "$out"
eq "раздача и зеркало — без сети" "" "$(net)"
new_root; cp "$FAKE/deb-amd64" "$TMP/local.deb"
# A local .deb names exactly what goes on; a DIST or MIRROR next to it (the cream
# domain keeps the ones of the build) is ignored with a line, not a refusal.
out="$(hook install STVOR_AGENT_DIST="$DIST" STVOR_AGENT_DEB="$TMP/local.deb" 2>&1)"; rc=$?
eq "раздача и .deb — .deb главнее, без сети" "0 dpkg -i stvor-agent_4.0.0_amd64.deb $SUM_AMD64" "$rc $(calls)"
check "раздача и .deb — строка, что раздача не используется" grep -qF 'STVOR_AGENT_DIST не используется' <<< "$out"
# https only (the key goes there): http or a stray character — a refusal before any network.
for bad in http://portal.example.org/dist 'https://portal.example.org/dist?x=1' 'https://u@portal.example.org/dist'; do
    new_root
    out="$(hook install STVOR_AGENT_DIST="$bad" 2>&1)"; rc=$?
    check "раздача $bad — отказ" test "$rc" -ne 0
    eq "раздача $bad — без сети" "" "$(net)"
    check "раздача $bad — причина" grep -qF 'STVOR_AGENT_DIST' <<< "$out"
done
# curl 7.68 (Ubuntu 20.04, Jetson Nano) does not know --retry-all-errors.
new_root; echo 7.68.0 > "$FAKE/curl.version"
hook install STVOR_AGENT_DIST="$DIST" >/dev/null 2>&1; rc=$?
eq "curl 7.68 — код 0" 0 "$rc"
check "curl 7.68 — --retry 5 без --retry-all-errors" grep -q -- '^-q -fL --retry 5 --retry-delay 5 ' "$FAKE/curl.argv"
check_not "curl 7.68 — флага нет" grep -q -- '--retry-all-errors' "$FAKE/curl.argv"

new_root
cp "$FAKE/deb-amd64" "$TMP/local.deb"
hook install STVOR_AGENT_DEB="$TMP/local.deb" >/dev/null 2>&1; rc=$?
eq "STVOR_AGENT_DEB — код 0" 0 "$rc"
eq "STVOR_AGENT_DEB — сеть не трогалась" "" "$(net)"
eq "STVOR_AGENT_DEB — dpkg -i под именем пакета" "dpkg -i stvor-agent_4.0.0_amd64.deb $SUM_AMD64" "$(installed)"

new_root
echo other > "$TMP/other.deb"
out="$(hook install STVOR_AGENT_DEB="$TMP/other.deb" 2>&1)"; rc=$?
check "STVOR_AGENT_DEB чужой — отказ" test "$rc" -ne 0
check "STVOR_AGENT_DEB чужой — текст про sha256" grep -q 'sha256' <<< "$out"
eq "STVOR_AGENT_DEB чужой — dpkg не звался" "" "$(installed)"

new_root
out="$(hook install STVOR_AGENT_DEB=relative.deb 2>&1)"; rc=$?
check "STVOR_AGENT_DEB не абсолютный — отказ" test "$rc" -ne 0
new_root
out="$(hook install STVOR_AGENT_DEB="$TMP/nope.deb" 2>&1)"; rc=$?
check "STVOR_AGENT_DEB нет файла — отказ" test "$rc" -ne 0
eq "STVOR_AGENT_DEB нет файла — сеть не трогалась" "" "$(net)"

new_root; cp "$FAKE/deb-amd64" "$TMP/local.deb"
out="$(hook install STVOR_AGENT_DEB="$TMP/local.deb" STVOR_AGENT_MIRROR="$MIRROR" 2>&1)"; rc=$?
eq "STVOR_AGENT_DEB вместе с зеркалом — .deb главнее, без сети" "0 dpkg -i stvor-agent_4.0.0_amd64.deb $SUM_AMD64" "$rc $(calls)"
check "STVOR_AGENT_DEB вместе с зеркалом — строка" grep -qF 'STVOR_AGENT_MIRROR не используется' <<< "$out"
# The key file of a build next to a local .deb is not read (no download, no key).
new_root; printf 'sbk_a b\n' > "$ROOT/tmp/bad.key"; cp "$FAKE/deb-amd64" "$TMP/local.deb"
hook install STVOR_AGENT_DEB="$TMP/local.deb" STVOR_AGENT_DIST="$DIST" STVOR_AGENT_AUTH_FILE="$ROOT/tmp/bad.key" >/dev/null 2>&1; rc=$?
eq "STVOR_AGENT_DEB с раздачей и файлом ключа — ключ не читается" "0 dpkg -i stvor-agent_4.0.0_amd64.deb $SUM_AMD64" "$rc $(calls)"

new_root
check_not "зеркало с кавычкой — отказ" hook install STVOR_AGENT_MIRROR='https://x"y/dist' 2>/dev/null
eq "зеркало с кавычкой — ничего не сделано" "" "$(calls)"
new_root
check_not "зеркало не http(s) — отказ" hook install STVOR_AGENT_MIRROR='ftp://x.example.org/dist' 2>/dev/null

new_root
printf 'not the package\n' > "$FAKE/deb-amd64"
out="$(hook install STVOR_AGENT_DIST="$DIST" 2>&1)"; rc=$?
check "сумма не та — отказ" test "$rc" -ne 0
check "сумма не та — текст" grep -q 'sha256 пакета не совпал' <<< "$out"
eq "сумма не та — dpkg не звался" "" "$(installed)"
check_not "сумма не та — рабочий каталог убран" workdir_left

new_root; touch "$FAKE/curl-fails"
out="$(hook install STVOR_AGENT_DIST="$DIST" 2>&1)"; rc=$?
check "не скачался — отказ" test "$rc" -ne 0
check "не скачался — текст" grep -q 'не скачался' <<< "$out"
eq "не скачался — dpkg не звался" "" "$(installed)"

new_root; echo armhf > "$FAKE/arch"
check_not "armhf — отказ" hook install STVOR_AGENT_DIST="$DIST" 2>/dev/null
eq "armhf — сеть не трогалась" "" "$(net)"

echo "== install: пин и явные версия с суммой =="
new_root
X="$(printf 'a%.0s' {1..64})"
out="$(hook install STVOR_AGENT_DIST="$DIST" STVOR_AGENT_VERSION=4.0.1 2>&1)"; rc=$?
check "версия без суммы — отказ" test "$rc" -ne 0
check "версия без суммы — текст" grep -q 'STVOR_AGENT_SHA256' <<< "$out"
eq "версия без суммы — ничего не сделано" "" "$(calls)"
new_root
out="$(hook install STVOR_AGENT_DIST="$DIST" STVOR_AGENT_SHA256="$X" 2>&1)"; rc=$?
check "сумма без версии — отказ" test "$rc" -ne 0
check "сумма без версии — текст" grep -q 'STVOR_AGENT_VERSION' <<< "$out"
eq "сумма без версии — ничего не сделано" "" "$(calls)"

new_root
printf 'fake stvor-agent 4.1.0\n' > "$FAKE/deb-amd64"
S410="$(sha256sum < "$FAKE/deb-amd64" | cut -d' ' -f1)"
hook install STVOR_AGENT_DIST="$DIST" STVOR_AGENT_VERSION=4.1.0 STVOR_AGENT_SHA256="$S410" >/dev/null 2>&1; rc=$?
eq "явные версия и сумма — код 0" 0 "$rc"
eq "явные версия и сумма побеждают пин" "curl $DIST/stvor-agent/v4.1.0/stvor-agent_4.1.0_amd64.deb
dpkg -i stvor-agent_4.1.0_amd64.deb $S410" "$(calls)"

new_root
pin 4.0.0 "$X" "$SUM_ARM64"
out="$(hook install STVOR_AGENT_DIST="$DIST" STVOR_AGENT_VERSION=4.0.0 STVOR_AGENT_SHA256="$SUM_AMD64" 2>&1)"; rc=$?
eq "явная сумма побеждает пин той же версии" "dpkg -i stvor-agent_4.0.0_amd64.deb $SUM_AMD64" "$(installed)"

new_root
pin 4.0.0 "$X" "$SUM_ARM64"
out="$(hook install STVOR_AGENT_DIST="$DIST" STVOR_AGENT_SHA256="$SUM_AMD64" STVOR_AGENT_VERSION= 2>&1)"; rc=$?
check "неполная пара не добирается из пина — отказ" test "$rc" -ne 0

new_root; pin "" "$SUM_AMD64" "$SUM_ARM64"
out="$(hook install STVOR_AGENT_DIST="$DIST" 2>&1)"; rc=$?
check "пин без версии — отказ" test "$rc" -ne 0
check "пин без версии — текст про пин" grep -q 'пин' <<< "$out"
eq "пин без версии — сеть не трогалась" "" "$(net)"
new_root; pin 4.0.0 "$SUM_AMD64" ""; echo arm64 > "$FAKE/arch"
out="$(hook install STVOR_AGENT_DIST="$DIST" 2>&1)"; rc=$?
check "пин без суммы своей архитектуры — отказ" test "$rc" -ne 0
eq "пин без суммы своей архитектуры — сеть не трогалась" "" "$(net)"
new_root; pin 4.0.0 "$SUM_AMD64" ""
hook install STVOR_AGENT_DIST="$DIST" >/dev/null 2>&1; rc=$?
eq "пин без суммы чужой архитектуры — amd64 ставится" 0 "$rc"
new_root; pin 4.0 "$SUM_AMD64" "$SUM_ARM64"
check_not "пин: версия не X.Y.Z — отказ" hook install STVOR_AGENT_DIST="$DIST" 2>/dev/null
new_root; pin 4.0.0 "${SUM_AMD64:0:63}" "$SUM_ARM64"
check_not "пин: сумма не 64 hex — отказ" hook install STVOR_AGENT_DIST="$DIST" 2>/dev/null
eq "пин: сумма не 64 hex — сеть не трогалась" "" "$(net)"
new_root; rm "$ROOT/ext/files/pin.env"
check_not "нет files/pin.env — отказ" hook install STVOR_AGENT_DIST="$DIST" 2>/dev/null
new_root; rm "$ROOT/ext/files/pin.env"
hook install STVOR_AGENT_DIST="$DIST" STVOR_AGENT_VERSION=4.0.0 STVOR_AGENT_SHA256="$SUM_AMD64" >/dev/null 2>&1; rc=$?
eq "нет files/pin.env, явные версия и сумма — код 0" 0 "$rc"
new_root
check_not "STVOR_AGENT_VERSION не X.Y.Z — отказ" hook install STVOR_AGENT_DIST="$DIST" STVOR_AGENT_VERSION='4.0.0;x' STVOR_AGENT_SHA256="$SUM_AMD64" 2>/dev/null
check_not "STVOR_AGENT_SHA256 не hex — отказ" hook install STVOR_AGENT_DIST="$DIST" STVOR_AGENT_VERSION=4.0.0 STVOR_AGENT_SHA256=XYZ 2>/dev/null
eq "неверные ключи — ничего не сделано" "" "$(calls)"

echo "== install: повтор и обновление =="
new_root; echo 4.0.0 > "$FAKE/installed"
out="$(hook install 2>&1)"; rc=$?
eq "та же версия уже стоит — код 0" 0 "$rc"
eq "та же версия уже стоит — ни сети, ни dpkg" "" "$(calls)"
check "та же версия уже стоит — строка" grep -q 'уже установлен' <<< "$out"
new_root
PHASE=build hook install STVOR_AGENT_DIST="$DIST" >/dev/null 2>&1; rc=$?
eq "фаза build — пакет ставится" "0 dpkg -i stvor-agent_4.0.0_amd64.deb $SUM_AMD64" "$rc $(installed)"

echo "== пин каталога — только для первой установки (Stvor Р14) =="
# The package is in place and no version is named (neither the pair nor a local
# .deb): the version is the portal's assignment now, so a repeated install and an
# upgrade of the extension touch nothing — no download, no dpkg, no restart; the
# pin neither overtakes nor rolls back the assigned agent.
for h in install upgrade; do
    for have in 3.1.0 4.1.0; do
        new_root; echo "$have" > "$FAKE/installed"; mkdir -p "$ROOT/run/systemd/system"
        out="$(hook "$h" CREAM_PREV_VERSION=4.0.0 2>&1)"; rc=$?
        eq "$h, стоит $have, версии нет — код 0" 0 "$rc"
        eq "$h, стоит $have, версии нет — ни сети, ни dpkg, ни служб" "" "$(calls)"
        check "$h, стоит $have, версии нет — строка про первую установку" grep -qF 'только для первой установки' <<< "$out"
    done
done
# The source alone names no version (an image keeps STVOR_AGENT_DIST and the key
# file of its build in the cream domain): still nothing, and the key file of the
# build, gone on the machine, is not even looked at.
new_root; echo 3.1.0 > "$FAKE/installed"
out="$(hook upgrade STVOR_AGENT_DIST="$DIST" STVOR_AGENT_AUTH_FILE=/run/secrets/stvor-dist 2>&1)"; rc=$?
eq "upgrade, стоит, только раздача из сборки — код 0, ничего" "0 " "$rc $(calls)"
check_not "upgrade, стоит, только раздача — без предупреждения о ключе" grep -qF 'STVOR_AGENT_AUTH_FILE' <<< "$out"
new_root; echo 3.1.0 > "$FAKE/installed"
hook install STVOR_AGENT_MIRROR="$MIRROR" >/dev/null 2>&1; rc=$?
eq "install, стоит, только зеркало — код 0, ничего" "0 " "$rc $(calls)"
# The pin is not read when the package is in place.
new_root; echo 3.1.0 > "$FAKE/installed"; rm "$ROOT/ext/files/pin.env"
hook upgrade >/dev/null 2>&1; rc=$?
eq "upgrade, стоит, пина нет — код 0, ничего" "0 " "$rc $(calls)"
# A half pair is still a refusal, the package in place or not.
new_root; echo 3.1.0 > "$FAKE/installed"
check_not "стоит, неполная пара — отказ" hook upgrade STVOR_AGENT_VERSION=4.0.1 2>/dev/null
eq "стоит, неполная пара — ничего не сделано" "" "$(calls)"
# The pair of the domain is in place and no source (a robot put on from a release of
# GitHub, cream keeps its pair) — nothing to do, not a refusal.
for h in install upgrade; do
    new_root; echo 4.1.0 > "$FAKE/installed"
    hook "$h" STVOR_AGENT_VERSION=4.1.0 STVOR_AGENT_SHA256="$X" >/dev/null 2>&1; rc=$?
    eq "$h, пара домена уже стоит, источника нет — код 0, ничего" "0 " "$rc $(calls)"
    # Another version named and nowhere to take it from — a refusal, the package as it was.
    new_root; echo 4.0.0 > "$FAKE/installed"
    out="$(hook "$h" STVOR_AGENT_VERSION=4.1.0 STVOR_AGENT_SHA256="$X" 2>&1)"; rc=$?
    check "$h, названа другая версия, источника нет — отказ" test "$rc" -ne 0
    eq "$h, названа другая версия, источника нет — пакет не тронут" "" "$(calls)"
    check "$h, названа другая версия, источника нет — причина" grep -qF 'источника нет' <<< "$out"
done
# The assignment of the portal (the agent: the pair and the local .deb) works as before.
new_root; echo 3.1.0 > "$FAKE/installed"
printf 'fake stvor-agent 4.1.0\n' > "$TMP/assigned.deb"
S410="$(sha256sum < "$TMP/assigned.deb" | cut -d' ' -f1)"
hook install STVOR_AGENT_VERSION=4.1.0 STVOR_AGENT_SHA256="$S410" STVOR_AGENT_DEB="$TMP/assigned.deb" >/dev/null 2>&1; rc=$?
eq "назначение (пара и .deb) при стоящем пакете — ставится" "0 dpkg -i stvor-agent_4.1.0_amd64.deb $S410" "$rc $(calls)"
new_root; echo 4.1.0 > "$FAKE/installed"; cp "$FAKE/deb-amd64" "$TMP/pin.deb"
hook upgrade STVOR_AGENT_VERSION=4.0.0 STVOR_AGENT_SHA256="$SUM_AMD64" STVOR_AGENT_DEB="$TMP/pin.deb" >/dev/null 2>&1; rc=$?
eq "назначение ниже стоящего (откат) — ставится" "0 dpkg -i stvor-agent_4.0.0_amd64.deb $SUM_AMD64" "$rc $(calls)"
new_root; echo 3.1.0 > "$FAKE/installed"; cp "$FAKE/deb-amd64" "$TMP/pin.deb"
hook install STVOR_AGENT_DEB="$TMP/pin.deb" >/dev/null 2>&1; rc=$?
eq "явный .deb без пары при стоящем пакете — ставится (сверка по пину)" "0 dpkg -i stvor-agent_4.0.0_amd64.deb $SUM_AMD64" "$rc $(calls)"
new_root; echo 3.1.0 > "$FAKE/installed"
hook upgrade STVOR_AGENT_DIST="$DIST" STVOR_AGENT_VERSION=4.0.0 STVOR_AGENT_SHA256="$SUM_AMD64" >/dev/null 2>&1; rc=$?
eq "явная пара с раздачей при стоящем пакете — качается" "0 curl $DIST/stvor-agent/v4.0.0/stvor-agent_4.0.0_amd64.deb
dpkg -i stvor-agent_4.0.0_amd64.deb $SUM_AMD64" "$rc $(calls)"
# The first install — the pin, by either hook (a failed first install is retried by upgrade).
new_root
hook upgrade STVOR_AGENT_DIST="$DIST" >/dev/null 2>&1; rc=$?
eq "первая установка хуком upgrade — пин" "0 curl $DIST/stvor-agent/v4.0.0/stvor-agent_4.0.0_amd64.deb
dpkg -i stvor-agent_4.0.0_amd64.deb $SUM_AMD64" "$rc $(calls)"

echo "== install: метку применяет teleport, обёртка его не дёргает =="
# cream lays the drop-in before the install hook (spec cream §6.5); since
# teleport 4.0.2 its render keeps a command that does not exist yet and
# reload-apps (teleport-apps.path) is the one serialized point that applies it.
# A second start of teleport-apps.service from here only met the old process
# still draining after the first HUP and cost a restart (debian-12, 2026-10-19).
new_root; mkdir -p "$ROOT/run/systemd/system"
hook install STVOR_AGENT_DIST="$DIST" >/dev/null 2>&1; rc=$?
eq "live, systemd — код 0" 0 "$rc"
eq "live, systemd — только curl и dpkg, без teleport-apps.service" \
    "curl $DIST/stvor-agent/v4.0.0/stvor-agent_4.0.0_amd64.deb
dpkg -i stvor-agent_4.0.0_amd64.deb $SUM_AMD64" "$(calls)"
new_root; mkdir -p "$ROOT/run/systemd/system"; echo 3.1.0 > "$FAKE/installed"
hook upgrade STVOR_AGENT_DIST="$DIST" CREAM_PREV_VERSION=3.1.0 STVOR_AGENT_VERSION=4.0.0 STVOR_AGENT_SHA256="$SUM_AMD64" >/dev/null 2>&1; rc=$?
eq "upgrade, systemd — teleport-apps.service не трогается" "0 dpkg -i stvor-agent_4.0.0_amd64.deb $SUM_AMD64 " \
    "$rc $(installed) $(grep '^systemctl' "$FAKE/calls")"
check_not "в коде обёртки нет запуска teleport-apps.service" grep -qE "systemctl[^#]*teleport-apps" "$EXT/files/agent.sh" "$EXT"/hooks/*

echo "== источник cream: база и ключ (cream >= 1.6.0, Stvor Р14) =="
# The extension installed from a source with a base (and a key): cream gives the
# install/upgrade hooks CREAM_SOURCE_NAME, CREAM_SOURCE_DIST and CREAM_SOURCE_TOKEN.
# Nothing explicit — the .deb from <base>/stvor-agent/v<version>/, the key as the
# bearer on the stdin of curl, https only, the redirect too.
SKEY=sbk_SoUrCeKeY0123456789abcdefghijklmnopqrstuvwxyz-_AB
SRC_NOKEY=(CREAM_SOURCE_NAME=stvor CREAM_SOURCE_DIST="$DIST")
SRC_ENV=("${SRC_NOKEY[@]}" CREAM_SOURCE_TOKEN="$SKEY")
new_root; printf '%s' "$SKEY" > "$FAKE/needle"
out="$(hook install "${SRC_ENV[@]}" 2>&1)"; rc=$?
eq "источник с ключом — код 0" 0 "$rc"
eq "источник с ключом — .deb с базы источника по версии пина" \
    "curl $DIST/stvor-agent/v4.0.0/stvor-agent_4.0.0_amd64.deb
dpkg -i stvor-agent_4.0.0_amd64.deb $SUM_AMD64" "$(calls)"
eq "источник с ключом — Authorization: Bearer" "Authorization: Bearer $SKEY" "$(cat "$FAKE/curl.headers" 2>/dev/null)"
check "источник с ключом — заголовок со stdin (-H @-)" grep -qF -- ' -H @- ' "$FAKE/curl.argv"
check "источник с ключом — только https, и в редиректе" grep -qF -- '--proto =https --proto-redir =https' "$FAKE/curl.argv"
check_not "источник с ключом — не в argv curl" grep -qF -- "$SKEY" "$FAKE/curl.argv"
check_not "источник с ключом — не в окружении curl и dpkg" grep -qF -- "$SKEY" "$FAKE/curl.env" "$FAKE/dpkg.env"
check_not "источник с ключом — не в журнале хука" grep -qF -- "$SKEY" <<< "$out"
check "источник с ключом — файлы под корнем проверены во время curl" test -f "$FAKE/curl.secret-files"
eq "источник с ключом — во время curl ни одного файла с ключом" "" "$(cat "$FAKE/curl.secret-files" 2>/dev/null)"
check_not "источник с ключом — после хука ни одного файла с ключом" grep -rqF --exclude-dir=fake -- "$SKEY" "$ROOT"
check "источник с ключом — журнал называет источник" grep -qF 'источника stvor' <<< "$out"
# arm64 and the explicit pair — the same base, the version of the pair.
new_root; echo arm64 > "$FAKE/arch"
hook install "${SRC_ENV[@]}" >/dev/null 2>&1
eq "источник, arm64 — свой файл" "curl $DIST/stvor-agent/v4.0.0/stvor-agent_4.0.0_arm64.deb" "$(net)"
new_root; echo "fake stvor-agent 4.1.0" > "$FAKE/deb-amd64"
hook install "${SRC_ENV[@]}" STVOR_AGENT_VERSION=4.1.0 \
    STVOR_AGENT_SHA256="$(sha256sum < "$FAKE/deb-amd64" | cut -d' ' -f1)" >/dev/null 2>&1; rc=$?
eq "источник, явная пара — её каталог на базе" "0 curl $DIST/stvor-agent/v4.1.0/stvor-agent_4.1.0_amd64.deb" "$rc $(net)"
# Without the key (no key in auth.d, or its file gone — cream warns): not an error,
# the download without the header (Р13).
new_root
out="$(hook install "${SRC_NOKEY[@]}" 2>&1)"; rc=$?
eq "источник без ключа — код 0, с базы" "0 curl $DIST/stvor-agent/v4.0.0/stvor-agent_4.0.0_amd64.deb" "$rc $(net)"
check_not "источник без ключа — без заголовка" test -s "$FAKE/curl.headers"
check "источник без ключа — только https" grep -qF -- '--proto =https --proto-redir =https' "$FAKE/curl.argv"
# Without the base there is no source: a refusal before any network; a key without a
# base has no destination (cream does not pass it, the hook does not use it).
new_root
out="$(hook install CREAM_SOURCE_NAME=stvor CREAM_SOURCE_TOKEN="$SKEY" 2>&1)"; rc=$?
check "источник без базы — отказ" test "$rc" -ne 0
eq "источник без базы — ничего не сделано" "" "$(calls)"
check "источник без базы — причина" grep -qF 'источника нет' <<< "$out"
check_not "источник без базы — ключ не в журнале" grep -qF -- "$SKEY" <<< "$out"
# 401/403 of the distribution: a refusal that names the cause, the key not in it.
for st in 401 403; do
    new_root; echo "$st" > "$FAKE/curl-status"
    out="$(hook install "${SRC_ENV[@]}" 2>&1)"; rc=$?
    check "источник, $st — отказ" test "$rc" -ne 0
    check "источник, $st — причина с кодом" grep -qF "HTTP $st" <<< "$out"
    check "источник, $st — подсказка про ключ источника" grep -qF 'ключ источника stvor не принят' <<< "$out"
    check_not "источник, $st — ключа нет в выводе" grep -qF -- "$SKEY" <<< "$out"
    eq "источник, $st — dpkg не звался" "" "$(installed)"
    check_not "источник, $st — рабочий каталог убран" workdir_left
done
new_root; echo 401 > "$FAKE/curl-status"
out="$(hook install "${SRC_NOKEY[@]}" 2>&1)"; rc=$?
check "источник без ключа, 401 — отказ" test "$rc" -ne 0
check "источник без ключа, 401 — подсказка: ключа нет" grep -qF 'у источника stvor нет ключа' <<< "$out"
new_root; echo 404 > "$FAKE/curl-status"
out="$(hook install "${SRC_ENV[@]}" 2>&1)"; rc=$?
check "источник, 404 — отказ с кодом" grep -qF 'HTTP 404' <<< "$out"
# Explicit keys win over the source; the source key goes nowhere then.
new_root
hook install "${SRC_ENV[@]}" STVOR_AGENT_DIST=https://other.example.org/dist >/dev/null 2>&1; rc=$?
eq "явный DIST главнее источника" "0 curl https://other.example.org/dist/stvor-agent/v4.0.0/stvor-agent_4.0.0_amd64.deb" "$rc $(net)"
check_not "явный DIST — ключ источника туда не уходит" test -s "$FAKE/curl.headers"
new_root
hook install "${SRC_ENV[@]}" STVOR_AGENT_MIRROR="$MIRROR" >/dev/null 2>&1
eq "явное зеркало главнее источника" "curl $MIRROR/stvor-agent_4.0.0_amd64.deb" "$(net)"
check_not "явное зеркало — ключ источника туда не уходит" test -s "$FAKE/curl.headers"
new_root; cp "$FAKE/deb-amd64" "$TMP/local.deb"
hook install "${SRC_ENV[@]}" STVOR_AGENT_DEB="$TMP/local.deb" >/dev/null 2>&1; rc=$?
eq "явный .deb главнее источника — без сети" "0 dpkg -i stvor-agent_4.0.0_amd64.deb $SUM_AMD64" "$rc $(calls)"
# The base and the key are checked before any network; the key is not echoed.
for bad in http://portal.example.org/dist 'https://u@portal.example.org/dist' 'https://portal.example.org/dist?k=1'; do
    new_root
    out="$(hook install CREAM_SOURCE_NAME=stvor CREAM_SOURCE_DIST="$bad" 2>&1)"; rc=$?
    check "база источника $bad — отказ" test "$rc" -ne 0
    eq "база источника $bad — без сети" "" "$(net)"
    check "база источника $bad — причина" grep -qF 'CREAM_SOURCE_DIST' <<< "$out"
done
for bad in 'sbk_a b' "$(kkey 15)" "$(kkey 513)"; do
    new_root
    out="$(hook install "${SRC_NOKEY[@]}" CREAM_SOURCE_TOKEN="$bad" 2>&1)"; rc=$?
    check "ключ источника не того вида (${#bad}) — отказ" test "$rc" -ne 0
    eq "ключ источника не того вида (${#bad}) — без сети" "" "$(net)"
    check_not "ключ источника не того вида (${#bad}) — значение не в журнале" grep -qF -- "$bad" <<< "$out"
done
# An odd name of the source is not echoed as is.
new_root; echo 401 > "$FAKE/curl-status"
out="$(hook install CREAM_SOURCE_NAME='x;$(id)' CREAM_SOURCE_DIST="$DIST" 2>&1)"
check_not "имя источника не того вида — не в журнале" grep -qF 'x;$(id)' <<< "$out"
# The pin is for the first install only, from the source too (part 1).
new_root; echo 3.1.0 > "$FAKE/installed"
hook upgrade "${SRC_ENV[@]}" >/dev/null 2>&1; rc=$?
eq "стоит, источник с ключом, версии нет — ничего" "0 " "$rc $(calls)"
# The key never reaches a child: not in argv or environment of curl, dpkg, stvor-agent,
# nor of the coreutils the hook runs directly (not through sa_run) — the hook takes
# the key out of its environment first. Pass-through wrappers log their environment.
wrap_coreutils(){
    local c real
    for c in mktemp cp sha256sum grep tail basename rm; do
        real="$(command -v "$c")"
        {
            echo '#!/usr/bin/env bash'
            printf 'env >> %q\n' "$FAKE/core-$c.env"
            printf 'exec %q "$@"\n' "$real"
        } > "$ROOT/bin/$c"
        chmod +x "$ROOT/bin/$c"
    done
}
new_root; wrap_coreutils
hook install "${SRC_ENV[@]}" >/dev/null 2>&1; rc=$?
eq "ключ источника, обёртки coreutils — установка прошла" "0 dpkg -i stvor-agent_4.0.0_amd64.deb $SUM_AMD64" "$rc $(installed)"
check "ключ источника — coreutils вызывались" test -s "$FAKE/core-mktemp.env"
check_not "ключ источника — ни в argv, ни в окружении фейков" grep -rqF -- "$SKEY" "$FAKE"/*.argv "$FAKE"/*.env
check_not "ключ источника — CREAM_SOURCE_TOKEN снят до coreutils" grep -qF CREAM_SOURCE_TOKEN "$FAKE"/core-*.env
new_root; echo 3.1.0 > "$FAKE/installed"; wrap_coreutils
hook upgrade "${SRC_ENV[@]}" STVOR_AGENT_VERSION=4.0.0 STVOR_AGENT_SHA256="$SUM_AMD64" >/dev/null 2>&1
check_not "ключ источника, upgrade — снят до coreutils" grep -qF CREAM_SOURCE_TOKEN "$FAKE"/core-*.env

echo "== назначение после сборки: ключи установки из домена cream =="
# cream keeps the install keys in the domain and hands them to every later hook: the
# pair and the .deb of an applied assignment, the file long gone. A repeat with the same
# version — nothing to do, not a refusal of the missing file.
new_root; echo 4.1.0 > "$FAKE/installed"
out="$(hook upgrade STVOR_AGENT_VERSION=4.1.0 STVOR_AGENT_SHA256="$X" STVOR_AGENT_DEB="$TMP/gone.deb" 2>&1)"; rc=$?
eq "стоит назначенная версия, .deb назначения удалён — код 0, ничего" "0 " "$rc $(calls)"
check "стоит назначенная версия — строка" grep -q 'уже установлен' <<< "$out"
new_root; echo 4.0.0 > "$FAKE/installed"
out="$(hook upgrade STVOR_AGENT_VERSION=4.1.0 STVOR_AGENT_SHA256="$X" STVOR_AGENT_DEB="$TMP/gone.deb" 2>&1)"; rc=$?
check "стоит другая версия, .deb назначения удалён — отказ" test "$rc" -ne 0
check "стоит другая версия, .deb назначения удалён — причина" grep -qF 'файла нет' <<< "$out"

echo "== upgrade =="
new_root; echo 3.1.0 > "$FAKE/installed"
hook upgrade STVOR_AGENT_DIST="$DIST" CREAM_PREV_VERSION=3.1.0 STVOR_AGENT_VERSION=4.0.0 STVOR_AGENT_SHA256="$SUM_AMD64" >/dev/null 2>&1; rc=$?
eq "upgrade с явной парой — код 0" 0 "$rc"
eq "upgrade с явной парой — новый пакет тем же путём" "curl $DIST/stvor-agent/v4.0.0/stvor-agent_4.0.0_amd64.deb
dpkg -i stvor-agent_4.0.0_amd64.deb $SUM_AMD64" "$(calls)"
new_root; echo 4.0.0 > "$FAKE/installed"
hook upgrade CREAM_PREV_VERSION=4.0.0 >/dev/null 2>&1; rc=$?
eq "upgrade без новой версии агента — ничего" "0 " "$rc $(calls)"
new_root
check_not "upgrade с неполной парой — отказ" hook upgrade STVOR_AGENT_DIST="$DIST" STVOR_AGENT_VERSION=4.0.1 2>/dev/null

echo "== remove =="
new_root; echo 4.0.0 > "$FAKE/installed"
hook remove >/dev/null 2>&1; rc=$?
eq "remove — код 0" 0 "$rc"
eq "remove — disable, затем dpkg -r" "stvor-agent disable
dpkg -r stvor-agent" "$(calls)"
tel_dirs(){
    mkdir -p "$ROOT/etc/stvor-agent-telemetry" "$ROOT/var/lib/stvor-agent-telemetry"
    echo fp > "$ROOT/etc/stvor-agent-telemetry/token.sha256"
    echo buf > "$ROOT/var/lib/stvor-agent-telemetry/buffer"
}
tel_dirs_gone(){ [[ ! -e "$ROOT/etc/stvor-agent-telemetry" && ! -e "$ROOT/var/lib/stvor-agent-telemetry" ]]; }
new_root; echo 4.1.0 > "$FAKE/installed"; mkdir -p "$ROOT/run/systemd/system"; tel_dirs
hook remove >/dev/null 2>&1; rc=$?
eq "remove с systemd — код 0" 0 "$rc"
eq "remove с systemd — disable, стоп обоих юнитов, dpkg -r" "stvor-agent disable
systemctl stop stvor-agent.service stvor-agent-telemetry.service
dpkg -r stvor-agent" "$(calls)"
check "remove — каталоги телеметрии стёрты (cream не сообщает хуку --purge)" tel_dirs_gone
check "remove — токен меток пакета не трогает (его убирает disable)" test -e "$ROOT/etc/stvor-agent/token"
new_root; echo 4.1.0 > "$FAKE/installed"; tel_dirs
hook remove >/dev/null 2>&1
check "remove без systemd — каталоги телеметрии стёрты" tel_dirs_gone
check_not "remove без systemd — systemctl не зовётся" grep -q '^systemctl ' "$FAKE/calls"
new_root; tel_dirs
hook remove >/dev/null 2>&1
check "remove без пакета — каталоги телеметрии не трогает" test -e "$ROOT/var/lib/stvor-agent-telemetry/buffer"
new_root
hook remove >/dev/null 2>&1; rc=$?
eq "remove без пакета — код 0, ничего" "0 " "$rc $(calls)"
new_root; echo 4.0.0 > "$FAKE/installed"; touch "$FAKE/disable-fails"
out="$(hook remove 2>&1)"; rc=$?
check "disable не прошёл — отказ" test "$rc" -ne 0
eq "disable не прошёл — пакет не снят" "" "$(installed)"

echo "== apply =="
new_root; mkdir -p "$ROOT/run/systemd/system"
hook apply CREAM_CHANGED_KEYS=STVOR_AGENT_INTERVAL >/dev/null 2>&1; rc=$?
eq "apply — код 0" 0 "$rc"
eq "apply — неблокирующий try-restart обеих служб (телеметрия читает запрет mDNS)" "systemctl --no-block try-restart stvor-agent.service stvor-agent-telemetry.service" "$(calls)"
new_root
hook apply >/dev/null 2>&1; rc=$?
eq "apply без systemd — код 0, ничего" "0 " "$rc $(calls)"
new_root; mkdir -p "$ROOT/run/systemd/system"
PHASE=build hook apply >/dev/null 2>&1; rc=$?
eq "apply в фазе build — ничего" "0 " "$rc $(calls)"

echo "== действие status: блок telemetry в stvor-agent status --json =="
# status_doc <enabled> <service> [<telemetry service> <telemetry token>]: документ
# `stvor-agent status --json` схемы 1 в форме json.MarshalIndent агента (без
# блока telemetry — агент до 4.1.0).
status_doc(){
    {
        printf '{\n  "schema": 1,\n  "version": "4.1.0",\n  "service": "%s",\n  "enabled": %s,\n' "$2" "$1"
        printf '  "url": "https://portal.example.org/robot-api/v1/labels",\n  "token": "ok",\n'
        printf '  "teleport": {\n    "managed": {\n      "env": "prod",\n      "space": "sp-1"\n    },\n'
        printf '    "pending": false,\n    "joined": true,\n    "active": true\n  },\n'
        printf '  "restart": {\n    "attempts": 0,\n    "paused_until": null\n  }'
        if [[ -n "${3:-}" ]]; then
            printf ',\n  "telemetry": {\n    "service": "%s",\n    "token": "%s",\n' "$3" "$4"
            printf '    "last_send": {\n      "at": "2026-10-22T10:00:00Z",\n      "outcome": "ok",\n      "service": "x",\n      "http_status": 204\n    },\n'
            printf '    "buffer": null,\n    "detail_until": null\n  }'
        fi
        printf '\n}\n'
    } > "$FAKE/status.json"
}
# st <python expression over d>: field of the action's JSON output in $ROOT/st.
# st: eval only over this file's own literal expressions, never outside input.
st(){ python3 -c 'import json, sys; d = json.load(open(sys.argv[1])); v = eval(sys.argv[2], {"d": d}); print(v if isinstance(v, str) else json.dumps(v))' "$ROOT/st" "$1"; }
new_root; status_doc true active active ok
action status > "$ROOT/st"; rc=$?
eq "здоров — код 0" 0 "$rc"
eq "здоров — healthy, проблем нет" 'true []' "$(st 'd["healthy"]') $(st 'd["problems"]')"
eq "документ агента — внутри как есть" ok "$(st 'd["agent"]["telemetry"]["token"]')"
eq "схема ответа" 1 "$(st 'd["schema"]')"
new_root; status_doc true active inactive absent
action status > "$ROOT/st"; rc=$?
eq "телеметрия не работает — код 1" 1 "$rc"
eq "проблемы телеметрии" '["telemetry.service:inactive", "telemetry.token:absent"]' "$(st 'd["problems"]')"
new_root; status_doc true active failed rejected
action status > "$ROOT/st"
eq "отозванный токен телеметрии" '["telemetry.service:failed", "telemetry.token:rejected"]' "$(st 'd["problems"]')"
new_root; status_doc false inactive active ok; echo 1 > "$FAKE/status-rc"
action status > "$ROOT/st"; rc=$?
eq "агент не включён — код 1 (код status агента не ломает ответ)" 1 "$rc"
eq "проблемы агента" '["agent.enabled:false", "agent.service:inactive"]' "$(st 'd["problems"]')"
new_root; status_doc true active
action status > "$ROOT/st"; rc=$?
eq "агент до 4.1.0 (без блока telemetry) — здоров" "0 true" "$rc $(st 'd["healthy"]')"
new_root; echo 'stvor-agent: status: boom' > "$FAKE/status.json"; echo 2 > "$FAKE/status-rc"
action status > "$ROOT/st"; rc=$?
eq "status агента не ответил JSON — код 1" 1 "$rc"
eq "status_failed, агента нет в ответе" '["agent.status_failed"] null' "$(st 'd["problems"]') $(st 'd["agent"]')"
# PATH — только $ROOT/bin: на хосте разработчика может стоять настоящий агент.
new_root; rm -f "$ROOT/bin/stvor-agent"
for c in bash awk; do ln -s "$(command -v "$c")" "$ROOT/bin/$c"; done
action status PATH="$ROOT/bin" > "$ROOT/st"; rc=$?
eq "пакета нет — код 1, not_installed" '1 ["agent.not_installed"]' "$rc $(st 'd["problems"]')"

echo "== токен меток не уходит в dpkg и stvor-agent =="
# The token is on disk (enabled agent) and, as a canary, in the caller's
# environment: the hooks hand children a minimal environment of their own.
for scenario in install upgrade remove; do
    new_root
    [[ "$scenario" == remove ]] && echo 4.0.0 > "$FAKE/installed"
    hook "$scenario" STVOR_AGENT_DIST="$DIST" STVOR_AGENT_TOKEN="$TOKEN" LABEL_TOKEN="$TOKEN" >/dev/null 2>&1
    check "$scenario: фейки вызывались" test -s "$FAKE/calls"
    check_not "$scenario: токена нет в argv/окружении curl, dpkg, stvor-agent" token_leaked
done
new_root
hook install STVOR_AGENT_DIST="$DIST" STVOR_AGENT_TOKEN="$TOKEN" >/dev/null 2>&1
check_not "dpkg получает чистое окружение (без ключей домена)" grep -q '^STVOR_AGENT_' "$FAKE/dpkg.env"
check "файл токена хук не трогал" grep -qF "token=$TOKEN" "$ROOT/etc/stvor-agent/token"

# ===========================================================================
echo "== drop-in командной метки настоящим cream =="
cream_deb=""
if [[ -n "${CREAM_DEB:-}" ]]; then
    cream_deb="$CREAM_DEB"
else
    pv="$(grep -E '^CREAM_VERSION=' "$REPO/tools/cream-pin.env" | tail -n1 | cut -d= -f2-)"
    ps="$(grep -E '^CREAM_SHA256=' "$REPO/tools/cream-pin.env" | tail -n1 | cut -d= -f2-)"
    cached="$REPO/.cache/cream/cream_${pv}_amd64.deb"
    if [[ -n "$pv" && -f "$cached" ]] && echo "$ps  $cached" | sha256sum -c --status - 2>/dev/null; then
        cream_deb="$cached"
    fi
fi
if [[ -z "$cream_deb" || ! -f "$cream_deb" ]] || ! command -v docker >/dev/null 2>&1 \
   || ! docker info >/dev/null 2>&1; then
    echo "ПРОПУЩЕНО: drop-in живьём — нет cream (CREAM_DEB или кеш пина) или docker; проверен манифест" >&3
else
    # A catalog: a stub `teleport` 4.0.2 (the dependency) and this extension.
    CAT="$TMP/cat"
    mkdir -p "$CAT/extensions/teleport/hooks"
    printf 'schema: cream/v1\nname: cat\nversion: 0.0.0\nroots: [extensions]\n' > "$CAT/cream-catalog.yaml"
    cat > "$CAT/extensions/teleport/extension.yaml" <<'EOF'
schema: cream/v1
name: teleport
version: 4.0.2
summary: заглушка teleport для теста обёртки stvor-agent
cream: ">=1.0.0"
platform: {family: deb, arch: [amd64, arm64]}
hooks:
  install: {}
  remove: {}
EOF
    printf '#!/bin/sh\nexit 0\n' > "$CAT/extensions/teleport/hooks/install"
    cp "$CAT/extensions/teleport/hooks/install" "$CAT/extensions/teleport/hooks/remove"
    chmod +x "$CAT/extensions/teleport/hooks/"*
    cp -a "$EXT" "$CAT/extensions/stvor-agent"
    # The container: a real .deb stvor-agent 4.0.0 whose binary logs its
    # calls; cream installs stvor-agent from that .deb with explicit version
    # and sum BEFORE teleport (the portal install script enrolls first): the
    # drop-in lands in teleport's directory anyway (cream R11); then teleport;
    # removing teleport keeps the drop-in; then removes stvor-agent.
    inner='set -u
dpkg-deb -x /cream.deb /tmp/creamx && install -m 0755 /tmp/creamx/usr/bin/cream /usr/bin/cream
cp -a /src /tmp/cat
d=/tmp/pkg; mkdir -p $d/DEBIAN $d/usr/bin
printf "Package: stvor-agent\nVersion: 4.0.0\nArchitecture: amd64\nMaintainer: test <t@example.org>\nDescription: fake\n" > $d/DEBIAN/control
printf "#!/bin/sh\necho \"\$*\" >> /tmp/stvor-agent.calls\n" > $d/usr/bin/stvor-agent; chmod 0755 $d/usr/bin/stvor-agent
dpkg-deb --root-owner-group -b $d /tmp/stvor-agent_4.0.0_amd64.deb >/dev/null
sum=$(sha256sum /tmp/stvor-agent_4.0.0_amd64.deb | cut -d" " -f1)
r(){ "$@" >/tmp/out 2>&1; c=$?; [ $c -eq 0 ] || { echo "--- $* -> $c"; cat /tmp/out; }; return $c; }
res(){ if [ "$1" = 0 ]; then echo "CHECK ok $2"; else echo "CHECK fail $2"; fi; }
r cream system init; res $? "cream system init"
r cream source add dev --path /tmp/cat --sync; res $? "cream source add --sync"
r cream install stvor-agent STVOR_AGENT_DEB=/tmp/stvor-agent_4.0.0_amd64.deb STVOR_AGENT_VERSION=4.0.0 STVOR_AGENT_SHA256=$sum
res $? "cream install stvor-agent до teleport"
f=/etc/cream/teleport/command-labels.d/stvor_agent
[ "$(cat $f 2>/dev/null)" = "command=/usr/bin/stvor-agent version --label" ]; res $? "drop-in на месте после install"
[ "$(stat -c %a $f 2>/dev/null)" = 644 ]; res $? "drop-in 0644"
[ "$(dpkg-query -W -f="\${Status}" stvor-agent 2>/dev/null)" = "install ok installed" ]; res $? "пакет установлен"
r cream install teleport; res $? "cream install teleport после агента"
r cream install stvor-agent STVOR_AGENT_DEB=/tmp/stvor-agent_4.0.0_amd64.deb STVOR_AGENT_VERSION=4.0.0 STVOR_AGENT_SHA256=$sum
res $? "повтор install — код 0"
r cream set stvor-agent STVOR_AGENT_INTERVAL=120; res $? "cream set интервала"
grep -qx STVOR_AGENT_INTERVAL=120 /etc/cream/stvor-agent/config; res $? "интервал в /etc/cream/stvor-agent/config"
r cream set stvor-agent STVOR_AGENT_INTERVAL=30; [ $? -ne 0 ]; res $? "интервал 30 — отказ cream"
r cream set stvor-agent STVOR_AGENT_VERSION=4.0.1; [ $? -ne 0 ]; res $? "ключ scope: install через set — отказ cream"
r cream remove teleport; res $? "remove teleport при установленной обёртке — проходит (depends нет)"
[ "$(cat $f 2>/dev/null)" = "command=/usr/bin/stvor-agent version --label" ]; res $? "drop-in остаётся после remove teleport"
r cream remove stvor-agent; res $? "cream remove stvor-agent"
[ ! -e $f ]; res $? "drop-in убран remove"
grep -qx disable /tmp/stvor-agent.calls; res $? "remove звал stvor-agent disable"
! dpkg-query -W -f="\${Status}" stvor-agent 2>/dev/null | grep -q "^install ok installed"; res $? "пакет снят"
# Stvor Р14 and the install keys cream keeps in the domain (and hands to every later
# hook): an image put the package on and keeps STVOR_AGENT_DIST of its build; the
# package in place and no version — nothing, no network.
dpkg -i /tmp/stvor-agent_4.0.0_amd64.deb >/dev/null 2>&1
r cream install stvor-agent STVOR_AGENT_VERSION= STVOR_AGENT_SHA256= STVOR_AGENT_DEB= STVOR_AGENT_DIST=https://portal.invalid/dist
res $? "стоит пакет, раздача сборки без версии — install без сети"
grep -q "только для первой установки" /tmp/out; res $? "стоит пакет — пин не применяется"
# The assignment as the agent passes it (the pair, the .deb, MIRROR cleared): the DIST
# of the build is still in the domain and reaches the hook next to the .deb.
sed -i s/4.0.0/4.0.1/ $d/DEBIAN/control; dpkg-deb --root-owner-group -b $d /tmp/b.deb >/dev/null
s1=$(sha256sum /tmp/b.deb | cut -d" " -f1)
r cream install stvor-agent STVOR_AGENT_VERSION=4.0.1 STVOR_AGENT_SHA256=$s1 STVOR_AGENT_DEB=/tmp/b.deb STVOR_AGENT_MIRROR=
res $? "назначение с .deb при раздаче сборки в домене — ставится"
grep -q "STVOR_AGENT_DIST не используется" /tmp/out; res $? "раздача сборки из домена дошла до хука и не мешает"
[ "$(dpkg-query -W -f="\${Version}" stvor-agent)" = 4.0.1 ]; res $? "стоит назначенная 4.0.1"
# The .deb of the applied assignment is gone; the domain still names it.
mv /tmp/b.deb /tmp/b.gone
r cream install --reinstall stvor-agent; res $? "хук с .deb прежнего назначения из домена, файла нет — код 0"
r cream remove --purge stvor-agent; res $? "cream remove --purge"
# A source with a base and a key (cream >= 1.6.0): cream hands both to the hook; the key
# is not in the output. No network here — the download itself fails.
printf "%s\n" sbk_ContainerKey0123456789abcdef | cream source add keyed --path /tmp/cat --dist https://portal.invalid/dist --auth-stdin --sync >/tmp/out 2>&1
res $? "source add с базой и ключом"
cream install keyed/stvor-agent >/tmp/out 2>&1; [ $? -ne 0 ]; res $? "install из источника с базой идёт на базу (сети нет — отказ)"
grep -q "раздача источника keyed, с ключом источника" /tmp/out; res $? "хук получил базу и ключ источника"
! grep -q ContainerKey /tmp/out; res $? "ключа источника нет в выводе"
true'
    out="$(docker run --rm --network none -v "$cream_deb:/cream.deb:ro" -v "$CAT:/src:ro" \
        debian:12 sh -c "$inner" 2>&1)"
    n=0
    while IFS= read -r line; do
        case "$line" in
            "CHECK ok "*) ok; n=$((n + 1)) ;;
            "CHECK fail "*) bad "cream: ${line#CHECK fail }"; n=$((n + 1)) ;;
        esac
    done <<< "$out"
    eq "cream: все проверки контейнера отработали" 29 "$n"
    if (( fail )); then
        printf '%s\n' "$out" | grep -v '^CHECK ok ' >&3
    fi
fi

echo
echo "проверок: $((pass + fail)), не прошло: $fail"
(( fail == 0 ))
