# shellcheck shell=bash
# The stvor-agent package: which one, where from, how it goes on and off.
# Sourced by the hooks (hooks/install, upgrade, remove, apply); the pure
# functions are called by tests/test-stvor-agent.sh. The agent lives in its own
# repository and ships as stvor-agent_<version>_<arch>.deb:
# https://github.com/iamletenkov/stvor-agent
#
# Keys of the domain (cream passes them as environment, spec cream §6.3):
#   STVOR_AGENT_VERSION + STVOR_AGENT_SHA256  explicit version and sha256 of
#       the .deb of this machine's architecture; both or neither — neither
#       means the catalog pin files/pin.env, at the first install only (the
#       package in place and no version named — nothing to do, see sa_hook_install)
#   STVOR_AGENT_DIST    the distribution of the Stvor portal, https://<host>/dist:
#       the file is <DIST>/stvor-agent/v<version>/<deb name>, the version of the
#       pair or of the catalog pin — a raise of the pin needs no new address
#   STVOR_AGENT_MIRROR  deprecated: base URL, the file lies flat: <base>/<deb name>
#       (an address with the version in it breaks on every raise of the pin)
#   STVOR_AGENT_DEB     absolute path of a local .deb (offline); DIST, MIRROR and
#       DEB exclude each other
#   STVOR_AGENT_AUTH_FILE  absolute path of a file with the bearer of the mirror
#       (the key of the builder sbk_ of the portal /dist, a build secret): sent as
#       `Authorization: Bearer` on the stdin of curl (curl -H @-) — never in argv,
#       never in a file of this machine (a deleted file stays in the free blocks of
#       the disk and in an image built from it); only to an https
#       STVOR_AGENT_DIST or STVOR_AGENT_MIRROR, https in the redirect too. No file (a later upgrade
#       without the secret) — a warning and the download without it.
#   default source — the GitHub release of the version
# The labels token is never an input here: `stvor-agent enable` takes it on
# stdin. Children (curl, dpkg, stvor-agent) get a minimal environment of their
# own, so nothing the caller had in its environment reaches them.

SA_RELEASES=https://github.com/iamletenkov/stvor-agent/releases/download
RE_SA_VERSION='^[0-9]+\.[0-9]+\.[0-9]+$'
RE_SA_SHA256='^[0-9a-f]{64}$'
RE_SA_URL='^https?://[A-Za-z0-9._~:/%+-]+$'
# The key of the distribution: 16..512 of these characters. The length is checked
# apart, as in openwrt/stvor-agent-openwrt: the regex engine of musl rejects a bound
# over RE_DUP_MAX (255); the two wrappers keep one check.
RE_SA_BEARER='^[A-Za-z0-9._~+/=-]+$'
SA_BEARER_MIN=16
SA_BEARER_MAX=512
# STVOR_AGENT_DIST: https only (the key goes there), no userinfo, query or fragment.
RE_SA_DIST='^https://[A-Za-z0-9.:/-]+$'

# Units of the package: labels and, from 4.1.0, telemetry (Stvor ADR-0034).
SA_UNITS=(stvor-agent.service stvor-agent-telemetry.service)
SA_ROOT="${CREAM_ROOT:-}"
SA_ROOT="${SA_ROOT%/}"

sa_log(){ >&2 echo "stvor-agent: $*"; }
sa_die(){ >&2 echo "stvor-agent: ОШИБКА: $*"; exit 1; }

sa_deb_name(){ echo "stvor-agent_$1_$2.deb"; }
# sa_url <version> <arch> <mirror> [<dist>]
sa_url(){
    if [[ -n "${4:-}" ]]; then
        echo "${4%/}/stvor-agent/v$1/$(sa_deb_name "$1" "$2")"
    elif [[ -n "$3" ]]; then
        echo "${3%/}/$(sa_deb_name "$1" "$2")"
    else
        echo "$SA_RELEASES/v$1/$(sa_deb_name "$1" "$2")"
    fi
}
# sa_pin_get <file> <KEY>: the value of KEY= (data, not sourced).
sa_pin_get(){
    local line
    line="$(grep -E "^$2=" "$1" | tail -n1)" || true
    printf '%s' "${line#*=}"
}
# sa_run <command…>: a child with a minimal environment of its own.
sa_run(){ env -i "PATH=$PATH" LANG=C.UTF-8 DEBIAN_FRONTEND=noninteractive "$@"; }
sa_arch(){
    local a
    a="$(sa_run dpkg --print-architecture)" || return 1
    case "$a" in
        amd64|arm64) echo "$a" ;;
        *) sa_log "ОШИБКА: архитектура $a не поддерживается (amd64, arm64)"; return 1 ;;
    esac
}
# sa_installed_version: the installed version of the package, empty — none.
sa_installed_version(){
    local s
    s="$(sa_run dpkg-query -W -f='${Status} ${Version}' stvor-agent 2>/dev/null)" || return 0
    [[ "$s" == "install ok installed "* ]] && echo "${s#install ok installed }"
    return 0
}

# sa_select <arch>: sets SA_VERSION and SA_SHA256 — the explicit pair or the
# catalog pin. Exits on a half pair or an incomplete pin, before any network.
sa_select(){
    local arch="$1" v="${STVOR_AGENT_VERSION:-}" s="${STVOR_AGENT_SHA256:-}" pin key
    if [[ -n "$v" && -z "$s" ]]; then
        sa_die "STVOR_AGENT_VERSION=$v задан без STVOR_AGENT_SHA256 — задайте обе или ни одной (тогда пин каталога)"
    elif [[ -z "$v" && -n "$s" ]]; then
        sa_die "STVOR_AGENT_SHA256 задан без STVOR_AGENT_VERSION — задайте обе или ни одной (тогда пин каталога)"
    elif [[ -z "$v" ]]; then
        pin="$CREAM_EXT_DIR/files/pin.env"
        [[ -f "$pin" ]] || sa_die "нет пина каталога $pin — задайте STVOR_AGENT_VERSION и STVOR_AGENT_SHA256"
        key="STVOR_AGENT_PIN_SHA256_${arch^^}"
        v="$(sa_pin_get "$pin" STVOR_AGENT_PIN_VERSION)"
        s="$(sa_pin_get "$pin" "$key")"
        [[ -n "$v" && -n "$s" ]] \
            || sa_die "пин каталога неполон (STVOR_AGENT_PIN_VERSION, $key) — задайте STVOR_AGENT_VERSION и STVOR_AGENT_SHA256"
        sa_log "пин каталога: $v"
    fi
    [[ "$v" =~ $RE_SA_VERSION ]] || sa_die "версия агента '$v': ожидали X.Y.Z"
    [[ "$s" =~ $RE_SA_SHA256 ]] || sa_die "sha256 пакета агента: ожидали 64 hex"
    SA_VERSION="$v"
    SA_SHA256="$s"
}

# sa_check_source: STVOR_AGENT_DIST, STVOR_AGENT_MIRROR and STVOR_AGENT_DEB, before
# any network.
sa_check_source(){
    local mirror="${STVOR_AGENT_MIRROR:-}" deb="${STVOR_AGENT_DEB:-}" dist="${STVOR_AGENT_DIST:-}" src
    if [[ -n "$deb" && ( -n "$mirror" || -n "$dist" ) ]]; then
        sa_die "STVOR_AGENT_DEB взаимоисключающий с STVOR_AGENT_DIST и STVOR_AGENT_MIRROR — задайте один"
    fi
    [[ -z "$mirror" || "$mirror" =~ $RE_SA_URL ]] || sa_die "STVOR_AGENT_MIRROR='$mirror': ожидали http(s) URL"
    if [[ -n "$dist" ]]; then
        [[ -z "$mirror" ]] || sa_die "STVOR_AGENT_DIST и STVOR_AGENT_MIRROR взаимоисключающие — задайте один (MIRROR устарел)"
        [[ "$dist" =~ $RE_SA_DIST ]] || sa_die "STVOR_AGENT_DIST='$dist': ожидали https://<домен>/dist"
    elif [[ -n "$mirror" ]]; then
        sa_log "STVOR_AGENT_MIRROR устарел: адрес с версией ломается на подъёме пина — задайте STVOR_AGENT_DIST=https://<домен>/dist"
    fi
    src="${dist:-$mirror}"
    SA_BEARER=""
    if [[ -n "$src" && -n "${STVOR_AGENT_AUTH_FILE:-}" ]]; then
        if [[ -s "$STVOR_AGENT_AUTH_FILE" ]]; then
            IFS= read -r SA_BEARER < "$STVOR_AGENT_AUTH_FILE" || [[ -n "$SA_BEARER" ]] || SA_BEARER=""
            SA_BEARER="${SA_BEARER%$'\r'}"
            (( ${#SA_BEARER} >= SA_BEARER_MIN && ${#SA_BEARER} <= SA_BEARER_MAX )) && [[ "$SA_BEARER" =~ $RE_SA_BEARER ]] \
                || { SA_BEARER=""; sa_die "STVOR_AGENT_AUTH_FILE: в файле не ключ (одна строка, base64url/токен)"; }
            [[ "$src" == https://* ]] || sa_die "STVOR_AGENT_AUTH_FILE: ключ — только https, а зеркало $src"
        else
            sa_log "ВНИМАНИЕ: STVOR_AGENT_AUTH_FILE=$STVOR_AGENT_AUTH_FILE — файла нет, качаю без ключа"
        fi
    fi
    if [[ -n "$deb" ]]; then
        [[ "$deb" == /* ]] || sa_die "STVOR_AGENT_DEB=$deb: нужен абсолютный путь"
        [[ -f "$deb" ]] || sa_die "STVOR_AGENT_DEB=$deb: файла нет"
    fi
    return 0
}

# sa_curl_retry: --retry 5 and, from curl 7.71, --retry-all-errors (a stream cut
# mid-way — HTTP/2 error 92 on LTE — is retried too; 429 waits for Retry-After).
# curl 7.68 of Ubuntu 20.04 (Jetson Nano) does not know the flag and would refuse
# the whole call. Keep in step with curl_retry_flags of lib/teleport-core.sh.
sa_curl_retry(){
    local v maj min
    v="$(sa_run curl --version 2>/dev/null | head -n 1)" || v=""
    v="${v#curl }"; v="${v%%[!0-9.]*}"
    maj="${v%%.*}"; min="${v#*.}"; min="${min%%.*}"
    if [[ "$maj" =~ ^[0-9]+$ && "$min" =~ ^[0-9]+$ ]] && (( maj > 7 || (maj == 7 && min >= 71) )); then
        echo "--retry 5 --retry-all-errors"
    else
        echo "--retry 5"
    fi
}

# sa_with_bearer <command…>: the command with `Authorization: Bearer` of
# SA_BEARER on its stdin (for curl -H @-), none — the command as is. A pipe from
# the printf builtin: no file (not even the temporary file of a here-string, which
# bash < 5.1 — Ubuntu 20.04 — writes to TMPDIR), no argv of another process.
# curl reads the header while it parses its options, before any network.
sa_with_bearer(){
    if [[ -n "${SA_BEARER:-}" ]]; then
        printf 'Authorization: Bearer %s\n' "$SA_BEARER" | "$@"
    else
        "$@"
    fi
}

# sa_fetch <work dir> <arch>: the checked .deb, its path on stdout.
sa_fetch(){
    local work="$1" arch="$2" file url retry
    file="$work/$(sa_deb_name "$SA_VERSION" "$arch")"
    if [[ -n "${STVOR_AGENT_DEB:-}" ]]; then
        cp -- "$STVOR_AGENT_DEB" "$file" || return 1
    else
        command -v curl >/dev/null 2>&1 || { sa_log "ОШИБКА: нет curl — поставьте его или задайте STVOR_AGENT_DEB"; return 1; }
        url="$(sa_url "$SA_VERSION" "$arch" "${STVOR_AGENT_MIRROR:-}" "${STVOR_AGENT_DIST:-}")"
        sa_log "скачиваю $url"
        read -r -a retry <<< "$(sa_curl_retry)"
        local auth=()
        # The distribution, and any source with the key: https only, the redirect too.
        if [[ -n "${SA_BEARER:-}" || -n "${STVOR_AGENT_DIST:-}" ]]; then
            auth=(--proto "=https" --proto-redir "=https")
        fi
        [[ -z "${SA_BEARER:-}" ]] || auth+=(-H @-)
        # Stalls become retries instead of an endless wait.
        # -q first: no ~/.curlrc (a trace or -v there would write the key to a file).
        sa_with_bearer sa_run curl -q -fL "${retry[@]}" --retry-delay 5 "${auth[@]}" \
            --connect-timeout 30 --speed-limit 10240 --speed-time 60 \
            -o "$file" "$url" || { sa_log "ОШИБКА: пакет агента не скачался"; return 1; }
    fi
    if ! echo "$SA_SHA256  $file" | sha256sum -c --quiet - >/dev/null 2>&1; then
        sa_log "ОШИБКА: sha256 пакета не совпал (ждали $SA_SHA256)"
        return 1
    fi
    echo "$file"
}

# hooks/install, hooks/upgrade: .deb → sha256 → dpkg -i. The package's own
# postinst enables the unit and restarts the service if the agent is enabled;
# in a build (no systemd) it only links the unit.
#
# The catalog pin is for the first install only (Stvor ruling Р14): once the
# package is in place its version is the portal's assignment, which the agent
# passes as the explicit pair with a local .deb. So with the package in place and
# no version named — no STVOR_AGENT_VERSION/STVOR_AGENT_SHA256 and no
# STVOR_AGENT_DEB — a repeated install and an upgrade of the extension touch
# nothing: no pin read, no download, no dpkg, no restart. A source alone
# (STVOR_AGENT_DIST, STVOR_AGENT_MIRROR — an image keeps the ones of its build in
# the cream domain, its key file gone) names no version and changes nothing.
sa_hook_install(){
    local arch work deb have
    have="$(sa_installed_version)"
    if [[ -n "$have" && -z "${STVOR_AGENT_VERSION:-}${STVOR_AGENT_SHA256:-}${STVOR_AGENT_DEB:-}" ]]; then
        sa_log "stvor-agent $have уже установлен, версия не задана — пакет не трогаю: пин каталога — только для первой установки, дальше версию задаёт назначение портала (STVOR_AGENT_VERSION, STVOR_AGENT_SHA256, STVOR_AGENT_DEB)"
        return 0
    fi
    arch="$(sa_arch)" || exit 1
    sa_select "$arch"
    sa_check_source
    if [[ "$have" == "$SA_VERSION" ]]; then
        sa_log "stvor-agent $SA_VERSION уже установлен"
        return 0
    fi
    work="$(mktemp -d "${TMPDIR:-/var/tmp}/stvor-agent.XXXXXX")"
    # shellcheck disable=SC2064  # the path is fixed now, on purpose
    trap "rm -r -f -- '$work'" EXIT
    deb="$(sa_fetch "$work" "$arch")" || exit 1
    sa_run dpkg -i "$deb" || sa_die "dpkg -i $(basename "$deb") не прошёл"
    sa_log "установлен $(basename "$deb")${have:+ (было $have)}"
    sa_log "включение: printf '%s' '<токен>' | sudo stvor-agent enable 'URL=https://<портал>/robot-api/v1/labels'"
}

# The drop-in of the stvor_agent label is laid by cream before the install
# hook (spec cream §6.5). teleport >= 4.0.2 keeps a command that does not exist
# yet in its config, and its reload-apps (teleport-apps.path) is the one
# serialized point that applies the change — nothing to trigger from here.

# hooks/remove: the agent forgets its token and stops, then the package goes.
sa_hook_remove(){
    local have
    have="$(sa_installed_version)"
    if [[ -z "$have" ]]; then
        sa_log "пакет stvor-agent не установлен — снимать нечего"
        return 0
    fi
    if command -v stvor-agent >/dev/null 2>&1; then
        sa_run stvor-agent disable || sa_die "stvor-agent disable не прошёл — пакет не снят"
    fi
    # disable stops both services; the stop here is for an agent that was
    # never enabled or whose disable left a unit running (prerm of the package
    # disables them too, but only after this point).
    if [[ "${CREAM_PHASE:-live}" != build && -d "$SA_ROOT/run/systemd/system" ]]; then
        sa_run systemctl stop "${SA_UNITS[@]}" || sa_log "предупреждение: службы агента не остановились"
    fi
    sa_run dpkg -r stvor-agent || sa_die "dpkg -r stvor-agent не прошёл"
    # cream does not tell the hook about --purge; after disable the telemetry
    # directories hold only a fingerprint and the unsent buffer of a token that
    # is gone — what `dpkg --purge` of the package would remove.
    rm -r -f -- "$SA_ROOT/etc/stvor-agent-telemetry" "$SA_ROOT/var/lib/stvor-agent-telemetry"
    sa_log "пакет stvor-agent $have снят"
}

# hooks/apply: the service rereads /etc/cream/stvor-agent/config on restart.
# Never waits for systemd jobs (cream convention); no-op without systemd.
sa_hook_apply(){
    if [[ "${CREAM_PHASE:-live}" == build || ! -d "$SA_ROOT/run/systemd/system" ]]; then
        sa_log "systemd не запущен — настройки подхватит служба при старте"
        return 0
    fi
    sa_run systemctl --no-block try-restart stvor-agent.service stvor-agent-telemetry.service
}

# action status: `stvor-agent status --json` with the wrapper's verdict on
# stdout — {"schema":1,"healthy":…,"problems":[…],"agent":<document or null>}.
# Healthy: the agent is enabled and its service active and, when the document
# has the block `telemetry` (agent >= 4.1.0), the telemetry service active with
# its token ok. 0 — healthy, 1 — not (cream v1 has no check hook: health is the
# action status). The agent's own exit code (1 — not enabled) is not the verdict.
sa_status(){
    local doc="" problems=""
    if ! command -v stvor-agent >/dev/null 2>&1; then
        problems="agent.not_installed"
    else
        doc="$(sa_run stvor-agent status --json 2>/dev/null)" || true
        if [[ "$doc" == "{"*"}" ]]; then
            problems="$(sa_status_problems <<< "$doc")"
        else
            doc=""
            problems="agent.status_failed"
        fi
    fi
    sa_status_json "$problems" "$doc"
    [[ -z "$problems" ]]
}

# sa_status_problems: the document of `status --json` (json.MarshalIndent of
# the agent, two spaces) on stdin → one problem per line. Top-level keys are
# the lines indented by two spaces, the keys of `telemetry` by four.
sa_status_problems(){
    awk '
        function val(l) { sub(/^[^:]*: */, "", l); sub(/,$/, "", l); gsub(/[^A-Za-z0-9_.-]/, "", l); return l == "" ? "unknown" : l }
        /^  "telemetry": \{/ { tel = 1; seen = 1; next }
        tel && /^  \}/ { tel = 0; next }
        !tel && /^  "enabled": / { en = val($0) }
        !tel && /^  "service": / { svc = val($0) }
        tel && /^    "service": / { tsvc = val($0) }
        tel && /^    "token": / { ttok = val($0) }
        END {
            if (en != "true") print "agent.enabled:" (en == "" ? "unknown" : en)
            if (svc != "active") print "agent.service:" (svc == "" ? "unknown" : svc)
            if (seen && tsvc != "active") print "telemetry.service:" (tsvc == "" ? "unknown" : tsvc)
            if (seen && ttok != "ok") print "telemetry.token:" (ttok == "" ? "unknown" : ttok)
        }'
}

# sa_status_json <problems, one per line> <document or empty>.
sa_status_json(){
    local list="" p healthy=true
    while IFS= read -r p; do
        [[ -n "$p" ]] || continue
        list+="${list:+,}\"$p\""
        healthy=false
    done <<< "$1"
    printf '{"schema":1,"healthy":%s,"problems":[%s],"agent":%s}\n' "$healthy" "$list" "${2:-null}"
}
