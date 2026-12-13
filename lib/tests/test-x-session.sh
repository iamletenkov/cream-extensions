#!/usr/bin/env bash
# shellcheck disable=SC2016  # literal $… in bash -c and the names under test are the test data
# Tests of the shared library lib/x-session.sh (spec 2026-11-12-existing-desktop
# §4.2) on a substituted root with fake loginctl, pgrep, xdpyinfo and getent:
# the seat0 session of a user (Seat=seat0, Class=user, Remote=no; active before
# online; the columns of list-sessions never read), the active session of seat0,
# the display (logind Display → the user's Xorg: :N in argv, its lock file or socket → :0 with a
# passing authority; Wayland — no display looked for) and the authority
# candidates. Every call runs in a fresh bash with `set -euo pipefail`, the way
# a consumer's hook sources it: no failure of logind may kill the caller.
#
#   lib/tests/test-x-session.sh     code 0 — every check passed
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="$(dirname "$HERE")/x-session.sh"

TMP="$(mktemp -d)"
# Real listeners (xlisten) live in the background until the end.
LPIDS=()
cleanup(){ local p; for p in "${LPIDS[@]}"; do kill "$p" 2>/dev/null; done; rm -r -f -- "$TMP"; }
trap cleanup EXIT
ME="$(id -u)"
BOB=$((ME + 1))

pass=0; fail=0
ok(){ pass=$((pass + 1)); }
bad(){ fail=$((fail + 1)); echo "FAIL: $*" >&2; }
eq(){ if [[ "$2" == "$3" ]]; then ok; else bad "$1: ждали [$2], получили [$3]"; fi; }
has(){ if grep -qF -- "$2" <<< "$3"; then ok; else bad "$1: нет [$2] в [$3]"; fi; }
hasnt(){ if grep -qF -- "$2" <<< "$3"; then bad "$1: есть [$2] в [$3]"; else ok; fi; }

# new_root: a root with fake commands; fixtures are files of $ROOT/fake.
#   fake/user.<name>       output of `loginctl show-user` (absent — not logged in)
#   fake/session.<sid>     output of `loginctl show-session`
#   fake/seat.seat0        output of `loginctl show-seat`
#   fake/no-logind         loginctl fails as without a bus
#   fake/pgrep.u<uid>      pids of `pgrep -u <uid> -x Xorg`; fake/pgrep.all — of `pgrep -x Xorg`
#   fake/x.<display>       the authority path xdpyinfo accepts for that display
new_root(){
    ROOT="$(mktemp -d "$TMP/root.XXXXXX")"
    FAKE="$ROOT/fake"
    mkdir -p "$ROOT/bin" "$FAKE" "$ROOT/home/alice" "$ROOT/home/bob" "$ROOT/proc/net"
    # The header only: a machine has /proc/net/unix, X listeners come by xsock.
    echo "Num       RefCount Protocol Flags    Type St Inode Path" > "$ROOT/proc/net/unix"
    cat > "$ROOT/bin/loginctl" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$FAKE/loginctl.log"
[[ -e "$FAKE/no-logind" ]] && { echo "Failed to connect to bus: No such file or directory" >&2; exit 1; }
cmd="$1"; target="${!#}"
case "$cmd" in
    show-user) f="$FAKE/user.$target" ;;
    show-session) f="$FAKE/session.$target" ;;
    show-seat) f="$FAKE/seat.$target" ;;
    *) echo "fake loginctl: $cmd не поддержан" >&2; exit 1 ;;
esac
[[ -f "$f" ]] || { echo "Failed to get: $target" >&2; exit 1; }
cat "$f"
EOF
    cat > "$ROOT/bin/pgrep" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$FAKE/pgrep.log"
f="$FAKE/pgrep.all"
[[ "$1" == -u ]] && f="$FAKE/pgrep.u$2"
[[ -s "$f" ]] || exit 1
cat "$f"
EOF
    cat > "$ROOT/bin/xdpyinfo" <<'EOF'
#!/usr/bin/env bash
echo "${XAUTHORITY:-} $*" >> "$FAKE/xdpyinfo.log"
[[ "$1" == -display ]] || exit 1
# Debian 13 accepts unix/:N but rejects unix:N. Also forbid plain :N (TCP fallback).
[[ "$2" == unix/:* ]] || exit 1
d="${2#unix/}"
[[ -f "$FAKE/x.$d" && "$(cat "$FAKE/x.$d")" == "${XAUTHORITY:-}" ]]
EOF
    # The access control of a display as xhost prints it: enabled, unless
    # fake/noac.<display> (a server started with -ac).
    cat > "$ROOT/bin/xhost" <<'EOF'
#!/usr/bin/env bash
echo "${XAUTHORITY:-} ${DISPLAY:-}" >> "$FAKE/xhost.log"
[[ "${DISPLAY:-}" == unix/:* ]] || exit 1
d="${DISPLAY#unix/}"
[[ $# -eq 0 && -f "$FAKE/x.$d" && "$(cat "$FAKE/x.$d")" == "${XAUTHORITY:-}" ]] || exit 1
if [[ -e "$FAKE/noac.$d" ]]; then
    echo "access control disabled, clients can connect from any host"
else
    echo "access control enabled, only authorized clients can connect"
    echo "SI:localuser:alice"
fi
EOF
    # perl is the real one (the probe asks the kernel, SO_PEERCRED), with a uid
    # override like stat's: fake/peeruid.<pid> holds the uid a listener of
    # root (or of another user) would have — the tests cannot listen as root.
    # Every probe is logged in fake/perl.log (its last argument, the name).
    cat > "$ROOT/bin/perl" <<'EOF'
#!/usr/bin/env bash
echo "${!#}" >> "$FAKE/perl.log"
out="$(/usr/bin/perl "$@")" || exit
read -r pid uid <<< "$out"
[[ -f "$FAKE/peeruid.$pid" ]] && uid="$(cat "$FAKE/peeruid.$pid")"
printf '%s %s\n' "$pid" "$uid"
EOF
    # stat with owner overrides: fake/owner<path, / as _> holds the uid a file
    # of another user (or root) would have — the tests cannot chown.
    cat > "$ROOT/bin/stat" <<'EOF'
#!/usr/bin/env bash
out="$(/usr/bin/stat "$@")" || exit
f="${!#}"; o="$FAKE/owner${f//\//_}"
if [[ -f "$o" ]]; then
    if [[ "$out" == *" "* ]]; then out="$(cat "$o") ${out#* }"; else out="$(cat "$o")"; fi
fi
printf '%s\n' "$out"
EOF
    # alice is the uid running the tests (files she owns are the files it
    # creates), bob — the next uid (a file the tests create is not his).
    cat > "$ROOT/bin/getent" <<EOF
#!/usr/bin/env bash
[[ "\$1" == passwd ]] || exit 2
case "\$2" in
    alice) echo "alice:x:$ME:$ME:Alice:/home/alice:/bin/bash" ;;
    bob) echo "bob:x:$BOB:$BOB:Bob:/home/bob:/bin/bash" ;;
    *) exit 2 ;;
esac
EOF
    chmod +x "$ROOT/bin/"*
}

# session <sid> <seat> <class> <type> <display> <state> <remote> [name]
session(){
    {
        echo "Id=$1"
        echo "Name=${8:-alice}"
        echo "Seat=$2"
        echo "VTNr=2"
        echo "Class=$3"
        echo "Type=$4"
        echo "Display=$5"
        echo "State=$6"
        echo "Remote=$7"
        echo "Service=gdm-password"
    } > "$FAKE/session.$1"
}
user_sessions(){ local u="$1"; shift; printf 'UID=%s\nName=%s\nSessions=%s\nState=active\n' "$ME" "$u" "$*" > "$FAKE/user.$u"; }
# xorg <pid> <arg>…: /proc/<pid>/cmdline of an Xorg.
xorg(){ local pid="$1"; shift; mkdir -p "$ROOT/proc/$pid"; printf '%s\0' /usr/lib/xorg/Xorg "$@" > "$ROOT/proc/$pid/cmdline"; }

# xs <function> <args>…: the function in a fresh `bash -euo pipefail` that sourced
# the library; stdout to $OUT, stderr to $ERR, code to $RC. XS_QUIET of the
# caller (XS_QUIET=1 xs …) goes through.
xs(){
    local errf="$TMP/err"
    OUT="$(env -i PATH="$ROOT/bin:/usr/bin:/bin" FAKE="$FAKE" CREAM_ROOT="$ROOT" ${XS_QUIET:+"XS_QUIET=$XS_QUIET"} \
        bash -euo pipefail -c '. "$1"; shift; "$@"' xs "$LIB" "$@" 2>"$errf")"
    RC=$?
    ERR="$(cat "$errf")"
}

echo "== библиотека: подключается без опций shell и без вывода =="
new_root
out="$(env -i PATH="$ROOT/bin:/usr/bin:/bin" bash -c 'before="$-$(set -o | tr -d "[:space:]")"; . "$1"; after="$-$(set -o | tr -d "[:space:]")"; [[ "$before" == "$after" ]] && echo same' xs "$LIB" 2>&1)"
eq "source не меняет опции shell и молчит" "same" "$out"

echo "== x11 на :0 — Display из logind =="
new_root
user_sessions alice c2
session c2 seat0 user x11 :0 active no
xs xs_seat0_session alice
eq "seat0-сеанс — код 0" 0 "$RC"
eq "seat0-сеанс — sid type display state" "c2 x11 :0 active" "$OUT"
xs xs_find_display alice
eq "дисплей :0 — код 0" 0 "$RC"
eq "дисплей :0" ":0" "$OUT"
has "путь назван в stderr — logind" "logind" "$ERR"
hasnt "list-sessions не разбирается" "list-sessions" "$(cat "$FAKE/loginctl.log")"
has "show-user по имени отдельным аргументом" "show-user -p Sessions -- alice" "$(cat "$FAKE/loginctl.log")"

echo "== x11 на :1 =="
new_root
user_sessions alice 3
session 3 seat0 user x11 :1 active no
xs xs_find_display alice
eq "дисплей :1" ":1" "$OUT"
eq "дисплей :1 — код 0" 0 "$RC"

# gdm_auth <display>: alice's GDM authority, and it opens <display>.
gdm_auth(){ mkdir -p "$ROOT/run/user/$ME/gdm"; : > "$ROOT/run/user/$ME/gdm/Xauthority"; echo "$ROOT/run/user/$ME/gdm/Xauthority" > "$FAKE/x.$1"; }
# xlock <N> <content>: /tmp/.X<N>-lock as Xorg writes it (printf "%10d\n").
xlock(){ mkdir -p "$ROOT/tmp"; printf '%s' "$2" > "$ROOT/tmp/.X$1-lock"; chmod 444 "$ROOT/tmp/.X$1-lock"; }
# owner <path under ROOT> <uid>: stat reports <uid> as the owner of the file.
owner(){ echo "$2" > "$FAKE/owner${ROOT//\//_}${1//\//_}"; }
# x0srv [pid]: an X server really on :0 — /tmp/.X0-lock with its pid, a live
# Xorg (/proc/<pid>/comm), the socket /tmp/.X11-unix/X0, and both listeners
# (the file one, inode 61000, and the abstract @…/X0, 61001) among the fds of
# the pid in /proc/net/unix; all alice's (rootless).
x0srv(){
    local pid="${1:-4300}"
    xlock 0 "$(printf '%10d' "$pid")"$'\n'
    mkdir -p "$ROOT/proc/$pid" "$ROOT/tmp/.X11-unix"
    echo Xorg > "$ROOT/proc/$pid/comm"
    python3 -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$ROOT/tmp/.X11-unix/X0"
    xsock "$pid" 61000 /tmp/.X11-unix/X0
    xsock "$pid" 61001 @/tmp/.X11-unix/X0
}
# xsrv <N> <pid>: the Xorg <pid> really serves :N — its trusted lock
# /tmp/.X<N>-lock and both listeners of X<N> (file, abstract) among its fds.
xsrv(){
    xlock "$1" "$(printf '%10d' "$2")"$'\n'
    xsock "$2" "$(( $2 * 100 + $1 * 2 ))" "/tmp/.X11-unix/X$1"
    xsock "$2" "$(( $2 * 100 + $1 * 2 + 1 ))" "@/tmp/.X11-unix/X$1"
}
# xshown <display>: count attempts even if a broken client used the wrong form.
xshown(){ grep -E -- "-display (unix/?)?$1\$" "$FAKE/xdpyinfo.log" 2>/dev/null; }
# xsock <pid> <inode> <path>: a listening unix socket of <pid> at <path>.
xsock(){
    mkdir -p "$ROOT/proc/$1/fd" "$ROOT/proc/net"
    ln -s "socket:[$2]" "$ROOT/proc/$1/fd/$(( $(find "$ROOT/proc/$1/fd" -mindepth 1 | wc -l) + 3 ))"
    [[ -s "$ROOT/proc/net/unix" ]] || echo "Num       RefCount Protocol Flags    Type St Inode Path" > "$ROOT/proc/net/unix"
    printf '0000000000000000: 00000002 00000000 00010000 0001 01 %s %s\n' "$2" "$3" >> "$ROOT/proc/net/unix"
}

# xlisten <N…> <file|abstract|both>: a real process listening on X<N> under
# $ROOT — the socket file $ROOT/tmp/.X11-unix/X<N>, the abstract
# @$ROOT/tmp/.X11-unix/X<N> (the library puts abstract names under CREAM_ROOT
# as well), or both; every N of the list. Its pid → LPID. Whatever a client
# writes to it goes to $FAKE/written — the probe must write nothing.
xlisten(){
    local fifo="$TMP/fifo.$RANDOM$RANDOM"
    mkdir -p "$ROOT/tmp/.X11-unix"
    mkfifo "$fifo"
    python3 -c '
import select, socket, sys, time
root, ns, kinds, fifo, log = sys.argv[1:6]
ls = []
for n in ns.split():
    names = []
    if kinds in ("both", "file"):
        names.append(root + "/tmp/.X11-unix/X" + n)
    if kinds in ("both", "abstract"):
        names.append("\0" + root + "/tmp/.X11-unix/X" + n)
    for name in names:
        s = socket.socket(socket.AF_UNIX)
        s.bind(name)
        s.listen(8)
        ls.append(s)
with open(fifo, "w") as f:
    f.write("ok\n")
conns = []
end = time.time() + 300
while time.time() < end:
    r, _, _ = select.select(ls + conns, [], [], 1)
    for s in r:
        if s in ls:
            conns.append(s.accept()[0])
            continue
        d = s.recv(4096)
        if d:
            with open(log, "ab") as f:
                f.write(d)
        else:
            conns.remove(s)
            s.close()
' "$ROOT" "$1" "$2" "$fifo" "$FAKE/written" &
    LPID=$!
    LPIDS+=("$LPID")
    read -r _ < "$fifo"
    rm -f "$fifo"
}
# pstat <pid> <ppid> [comm]: /proc/<pid>/stat — the parent of <pid>.
pstat(){ mkdir -p "$ROOT/proc/$1"; printf '%s (%s) S %s %s 0 0 -1\n' "$1" "${3:-proc}" "$2" "$1" > "$ROOT/proc/$1/stat"; }
# rootxorg <pid> <ppid> <arg>…: an Xorg of root (GDM through Xorg.wrap, startx
# with a root Xorg) — cmdline, comm Xorg, its parent <ppid>, /proc/<pid> owned
# by root and no /proc/<pid>/fd: USER cannot read the fds of a root process;
# `pgrep -u 0 -x Xorg` lists it; its listeners answer SO_PEERCRED with uid 0
# (fake/peeruid, the fake perl).
rootxorg(){
    local pid="$1" ppid="$2"; shift 2
    xorg "$pid" "$@"
    echo Xorg > "$ROOT/proc/$pid/comm"
    pstat "$pid" "$ppid" Xorg
    owner "/proc/$pid" 0
    echo 0 > "$FAKE/peeruid.$pid"
    echo "$pid" >> "$FAKE/pgrep.u0"
}

echo "== Display пуст — Xorg пользователя с :N первым аргументом (startx) =="
new_root
user_sessions alice c2
session c2 seat0 user x11 "" active no
echo 4242 > "$FAKE/pgrep.u$ME"
xorg 4242 :1 vt2 -keeptty -auth /tmp/serverauth.x
xsrv 1 4242
gdm_auth :1
xs xs_seat0_session alice
eq "пустой Display — прочерк" "c2 x11 - active" "$OUT"
xs xs_find_display alice
eq "дисплей из Xorg пользователя" ":1" "$OUT"
has "путь назван — Xorg" "Xorg" "$ERR"
has "путь назван — argv" "argv" "$ERR"
has "Xorg ищется по uid пользователя" "-u $ME -x Xorg" "$(cat "$FAKE/pgrep.log")"
# unix/:N — libxcb does not fall back to TCP 127.0.0.1:6000+N, where anyone
# may listen, when the unix socket is gone.
has "подтверждение authority — по unix/:1" "-display unix/:1" "$(cat "$FAKE/xdpyinfo.log")"
eq "xdpyinfo без :N (TCP-откат)" "" "$(grep -E -- '-display :' "$FAKE/xdpyinfo.log")"
has "xhost — DISPLAY=unix/:1" " unix/:1" "$(cat "$FAKE/xhost.log")"
eq "xhost без :N" "" "$(grep -E ' :[0-9]' "$FAKE/xhost.log")"

echo "== :N не первым аргументом =="
new_root
echo 4242 > "$FAKE/pgrep.u$ME"
xorg 4242 -nolisten tcp :2 vt7
xsrv 2 4242
gdm_auth :2
xs xs_find_display alice
eq ":N где угодно в argv" ":2" "$OUT"

echo "== :N в argv, но authority его не открывает — не берётся =="
new_root
echo 4242 > "$FAKE/pgrep.u$ME"
xorg 4242 :1 vt2
xsrv 1 4242
xs xs_find_display alice
eq "без authority — код 1" 1 "$RC"
eq "без authority — пусто" "" "$OUT"

echo "== rootless GDM: экран входа на :0, alice на :1, logind Display пуст — lock-файл =="
new_root
user_sessions alice c2
session c2 seat0 user x11 "" active no
printf '1111\n4242\n' > "$FAKE/pgrep.all"
echo 4242 > "$FAKE/pgrep.u$ME"
xorg 1111 vt1 -displayfd 3 -auth /run/user/120/gdm/Xauthority -nolisten tcp
xorg 4242 vt2 -displayfd 3 -auth "/run/user/$ME/gdm/Xauthority" -nolisten tcp -background none -noreset -keeptty -novtswitch -verbose 3
xsrv 0 1111
xsrv 1 4242
gdm_auth :1
# alice's authority would open :0 too (the fallback 2 must not be reached).
echo "$ROOT/run/user/$ME/gdm/Xauthority" > "$FAKE/x.:0"
xs xs_find_display alice
eq "rootless GDM — код 0" 0 "$RC"
eq "rootless GDM — :1 по lock-файлу" ":1" "$OUT"
has "путь назван — lock" "/tmp/.X1-lock" "$ERR"
has "путь назван — pid" "4242" "$ERR"

echo "== lock-файл с чужим pid или мусором — не берётся =="
new_root
echo 4242 > "$FAKE/pgrep.u$ME"
xorg 4242 vt2 -displayfd 3 -auth "/run/user/$ME/gdm/Xauthority"
xlock 0 "      1111"$'\n'
xlock 5 "4242abc"$'\n'
xlock 6 "  -4242"$'\n'
xlock x "4242"$'\n'
mkdir -p "$ROOT/tmp/.X7-lock"
gdm_auth :0; gdm_auth :5; gdm_auth :6
rm -f "$FAKE/x.:0"
xs xs_find_display alice
eq "чужой pid и мусор — код 1" 1 "$RC"
eq "чужой pid и мусор — пусто" "" "$OUT"

echo "== без lock-файла: N — из собственных слушающих сокетов Xorg пользователя (П27б) =="
# GDM starts Xorg with -displayfd and writes no /tmp/.X<N>-lock (measured on
# Ubuntu 24.04, both the greeter and the user's Xorg). N comes from the
# listening sockets among the fds of the user's own Xorg: an inode of
# /proc/<pid>/fd against /proc/net/unix. Exactly one N; a second N or an inode
# on two lines (a forged line) — refused; then _xs_x_held and _xs_confirm.
new_root
user_sessions alice c2
session c2 seat0 user x11 "" active no
echo 4242 > "$FAKE/pgrep.u$ME"
xorg 4242 vt2 -displayfd 3 -auth "/run/user/$ME/gdm/Xauthority"
xsock 4242 50002 /tmp/.X11-unix/X1
xsock 4242 50003 @/tmp/.X11-unix/X1
gdm_auth :1
xs xs_find_display alice
eq "GDM без lock — код 0" 0 "$RC"
eq "GDM без lock — :1 по сокетам Xorg" ":1" "$OUT"
has "путь назван — сокеты" "сокеты" "$ERR"
has "путь назван — pid" "4242" "$ERR"
# argv names :1, no lock — the sockets decide, and they agree.
new_root
echo 4242 > "$FAKE/pgrep.u$ME"
xorg 4242 :1 vt2
xsock 4242 50002 /tmp/.X11-unix/X1
xsock 4242 50003 @/tmp/.X11-unix/X1
gdm_auth :1
xs xs_find_display alice
eq "argv :1 без lock, сокеты X1 — :1" ":1" "$OUT"
# argv names :2, the sockets of the Xorg are X1 — argv is not proof.
new_root
echo 4242 > "$FAKE/pgrep.u$ME"
xorg 4242 :2 vt2
xsock 4242 50002 /tmp/.X11-unix/X1
xsock 4242 50003 @/tmp/.X11-unix/X1
gdm_auth :1; gdm_auth :2
xs xs_find_display alice
eq "argv :2, сокеты X1 — :1" ":1" "$OUT"
eq "argv :2, сокеты X1 — :2 не проверялся" "" "$(xshown :2)"
# Two N among the Xorg's own sockets — which one is the session is unknown.
new_root
echo 4242 > "$FAKE/pgrep.u$ME"
xorg 4242 vt2 -displayfd 3
xsock 4242 50002 /tmp/.X11-unix/X1
xsock 4242 50003 @/tmp/.X11-unix/X1
xsock 4242 50004 /tmp/.X11-unix/X2
xsock 4242 50005 @/tmp/.X11-unix/X2
gdm_auth :1; gdm_auth :2
xs xs_find_display alice
eq "второй N у Xorg — код 1" 1 "$RC"
eq "второй N у Xorg — :1 не проверялся" "" "$(xshown :1)"
eq "второй N у Xorg — :2 не проверялся" "" "$(xshown :2)"
xs _xs_xorg_display 4242 "$ME"
eq "второй N — дисплея нет" 1 "$RC"
# A forged line: an abstract name with a newline repeats the inode of the
# Xorg's listener under X7 — the inode is on two lines.
new_root
echo 4242 > "$FAKE/pgrep.u$ME"
xorg 4242 vt2 -displayfd 3
xsock 4242 50002 /tmp/.X11-unix/X1
xsock 4242 50003 @/tmp/.X11-unix/X1
printf '0000000000000000: 00000002 00000000 00010000 0001 01 777001 @zz\n' >> "$ROOT/proc/net/unix"
printf '0: 0 0 00010000 0 01 50002 /tmp/.X11-unix/X7\n' >> "$ROOT/proc/net/unix"
gdm_auth :1; gdm_auth :7
xs xs_find_display alice
eq "дубль inode — код 1" 1 "$RC"
eq "дубль inode — :7 не проверялся" "" "$(xshown :7)"
eq "дубль inode — :1 не проверялся" "" "$(xshown :1)"
# A forged line with the inode of a socket the Xorg holds that is not in
# /proc/net/unix (netlink, udev): once on the list, but a second N — refused.
new_root
echo 4242 > "$FAKE/pgrep.u$ME"
xorg 4242 vt2 -displayfd 3
xsock 4242 50002 /tmp/.X11-unix/X1
xsock 4242 50003 @/tmp/.X11-unix/X1
ln -s "socket:[60009]" "$ROOT/proc/4242/fd/40"
printf '0: 0 0 00010000 0 01 60009 @/tmp/.X11-unix/X7\n' >> "$ROOT/proc/net/unix"
gdm_auth :1; gdm_auth :7
xs xs_find_display alice
eq "подделка с inode не-unix сокета Xorg — код 1" 1 "$RC"
eq "подделка с inode не-unix сокета Xorg — :7 не проверялся" "" "$(xshown :7)"
# The Xorg holds the file socket of X1, another process the abstract name.
new_root
echo 4242 > "$FAKE/pgrep.u$ME"
xorg 4242 vt2 -displayfd 3
xsock 4242 50002 /tmp/.X11-unix/X1
xsock 4444 50003 @/tmp/.X11-unix/X1
gdm_auth :1
xs xs_find_display alice
eq "без lock: абстрактное имя X1 чужое — код 1" 1 "$RC"
eq "без lock: абстрактное имя X1 чужое — cookie не отдана" "" "$(xshown :1)"
# Only bob's Xorg serves X1: alice's search does not look at it.
new_root
echo 5151 > "$FAKE/pgrep.u$BOB"
xorg 5151 vt3 -displayfd 3
xsock 5151 50002 /tmp/.X11-unix/X1
xsock 5151 50003 @/tmp/.X11-unix/X1
gdm_auth :1
xs xs_find_display alice
eq "Xorg чужого uid — код 1" 1 "$RC"
eq "Xorg чужого uid — cookie не отдана" "" "$(xshown :1)"
# The fds of the Xorg are not readable — nothing to take N from.
new_root
echo 4242 > "$FAKE/pgrep.u$ME"
xorg 4242 vt2 -displayfd 3
xsock 4242 50002 /tmp/.X11-unix/X1
xsock 4242 50003 @/tmp/.X11-unix/X1
gdm_auth :1
rm -r -f "$ROOT/proc/4242/fd"
xs xs_find_display alice
eq "fd Xorg не читаются, lock нет — код 1" 1 "$RC"
# A lock that holds the pid still decides: lock :2, sockets X1 — :2 is taken
# and refused by _xs_x_held (its listeners are not the Xorg's).
new_root
echo 4242 > "$FAKE/pgrep.u$ME"
xorg 4242 vt2 -displayfd 3
xlock 2 "      4242"$'\n'
xsock 4242 50002 /tmp/.X11-unix/X1
xsock 4242 50003 @/tmp/.X11-unix/X1
gdm_auth :1; gdm_auth :2
xs xs_find_display alice
eq "lock :2 есть — сокеты X1 не решают" 1 "$RC"
eq "lock :2 есть — :1 не проверялся" "" "$(xshown :1)"
# argv names :1, the lock of the process is .X2: the lock decides.
new_root
echo 4242 > "$FAKE/pgrep.u$ME"
xorg 4242 :1 vt2
xsrv 2 4242
gdm_auth :1; gdm_auth :2
xs xs_find_display alice
eq "argv :1, lock :2 — :2" ":2" "$OUT"
eq "argv :1, lock :2 — :1 не проверялся" "" "$(xshown :1)"


echo "== подложенный lock-файл (/tmp пишут все): чужой владелец, запись группе/остальным, ссылка — не берётся =="
if (( ME != 0 )); then
    # bob's Xorg; the lock with its pid was written by another uid (the tests').
    new_root
    echo 5151 > "$FAKE/pgrep.u$BOB"
    xorg 5151 vt3 -displayfd 3
    xlock 4 "      5151"$'\n'
    xs _xs_xorg_display 5151 "$BOB"
    eq "lock чужого владельца — дисплея нет" 1 "$RC"
    eq "lock чужого владельца — пусто" "" "$OUT"
    # The same lock of a uid that owns it — taken (the helper itself works).
    echo 5151 > "$FAKE/pgrep.u$ME"
    xs _xs_xorg_display 5151 "$ME"
    eq "lock своего владельца — :4" ":4 lock /tmp/.X4-lock" "$OUT"
fi
for mode in 666 664 646; do
    new_root
    echo 4242 > "$FAKE/pgrep.u$ME"
    xorg 4242 vt2 -displayfd 3
    xlock 4 "      4242"$'\n'
    chmod "$mode" "$ROOT/tmp/.X4-lock"
    gdm_auth :4
    xs xs_find_display alice
    eq "lock с правами $mode — код 1" 1 "$RC"
    eq "lock с правами $mode — дисплей :4 не проверялся" "" "$(xshown :4)"
done
new_root
echo 4242 > "$FAKE/pgrep.u$ME"
xorg 4242 vt2 -displayfd 3
mkdir -p "$ROOT/tmp" "$ROOT/elsewhere"; printf '      4242\n' > "$ROOT/elsewhere/l"; chmod 444 "$ROOT/elsewhere/l"
ln -s "$ROOT/elsewhere/l" "$ROOT/tmp/.X4-lock"
gdm_auth :4
xs xs_find_display alice
eq "lock — ссылка — код 1" 1 "$RC"

echo "== подделанная строка /proc/net/unix (\\n в абстрактном имени) — не слушатель =="
# The kernel prints a socket name as it is: an abstract name with a newline
# adds a line of the attacker's choice — here «X7 is the inode of the Xorg».
new_root
echo 4242 > "$FAKE/pgrep.u$ME"
xorg 4242 vt2 -displayfd 3
xsrv 1 4242
gdm_auth :1; gdm_auth :7
printf '0000000000000000: 00000002 00000000 00010000 0001 01 777001 @zz\n' >> "$ROOT/proc/net/unix"
printf '0: 0 0 00010000 0 01 424202 /tmp/.X11-unix/X7\n' >> "$ROOT/proc/net/unix"
xs xs_find_display alice
eq "подделка X7 — :7 не проверялся" "" "$(xshown :7)"
eq "подделка X7: inode Xorg дважды — код 1" 1 "$RC"
eq "подделка X7 — :1 тоже не взят" "" "$OUT"
xs _xs_x_held 1 4242
eq "inode слушателя в двух строках — отказ" 1 "$RC"
# Placed above the real line (the order of /proc/net/unix follows a hash).
new_root
echo 4242 > "$FAKE/pgrep.u$ME"
xorg 4242 vt2 -displayfd 3
mkdir -p "$ROOT/proc/4242/fd"
printf '0000000000000000: 00000002 00000000 00010000 0001 01 424203 /tmp/.X11-unix/X7\n' >> "$ROOT/proc/net/unix"
xsrv 1 4242
gdm_auth :1; gdm_auth :7
xs xs_find_display alice
eq "подделка выше настоящей — :7 не проверялся" "" "$(xshown :7)"

echo "== запасной путь 1: слушатели X<N> — оба и только этого Xorg =="
# xcb tries the abstract @/tmp/.X11-unix/X<N> first: whoever took the name gets
# the cookie. Every listener of X<N> must be among the fds of the Xorg found.
for c in abstract file; do
    new_root
    echo 4242 > "$FAKE/pgrep.u$ME"
    xorg 4242 :1 vt2
    xlock 1 "      4242"$'\n'
    gdm_auth :1
    if [[ "$c" == abstract ]]; then
        xsock 4242 50002 /tmp/.X11-unix/X1
        xsock 4444 50003 @/tmp/.X11-unix/X1
    else
        xsock 4444 50004 /tmp/.X11-unix/X1
        xsock 4242 50003 @/tmp/.X11-unix/X1
    fi
    xs xs_find_display alice
    eq "чужой слушатель X1 ($c) — код 1" 1 "$RC"
    eq "чужой слушатель X1 ($c) — cookie не отдана" "" "$(xshown :1)"
done
# No listener at all (startx before its sockets, the start window of the
# lock): xcb would go to TCP 6000+N — refused, not vacuously true.
for c in none fileonly abstractonly; do
    new_root
    echo 4242 > "$FAKE/pgrep.u$ME"
    xorg 4242 :1 vt2
    xlock 1 "      4242"$'\n'
    gdm_auth :1
    case "$c" in
        fileonly) xsock 4242 50002 /tmp/.X11-unix/X1 ;;
        abstractonly) xsock 4242 50003 @/tmp/.X11-unix/X1 ;;
    esac
    xs xs_find_display alice
    eq "слушателей X1: $c — код 1" 1 "$RC"
    eq "слушателей X1: $c — cookie не отдана" "" "$(xshown :1)"
done
# Both listeners are the Xorg's — taken.
new_root
echo 4242 > "$FAKE/pgrep.u$ME"
xorg 4242 :1 vt2
xsrv 1 4242
gdm_auth :1
xsock 4444 50005 @/tmp/.X11-unix/X5
xs xs_find_display alice
eq "слушатели X1 — у этого Xorg — :1" ":1" "$OUT"
# Listeners, but the fds of the Xorg are not readable — nothing to bind them to.
new_root
echo 4242 > "$FAKE/pgrep.u$ME"
xorg 4242 :1 vt2
xsrv 1 4242
gdm_auth :1
rm -r -f "$ROOT/proc/4242/fd"
xs xs_find_display alice
eq "fd Xorg не читаются, а слушатель X1 есть — код 1" 1 "$RC"

echo "== Xorg от root под сеансом пользователя (GDM через Xorg.wrap, L4T): без lock, fd не читаются =="
# Jetson AGX Orin, Ubuntu 22.04 L4T, GDM autologin (2026-11-16): Xwrapper.config
# needs_root_rights=yes, the Xorg of the session is root's — `Xorg vt2
# -displayfd 3 -auth /run/user/1000/gdm/Xauthority -nolisten tcp …`, a child of
# gdm-x-session of the user, the Leader of the user's x11 session on seat0
# (logind Display empty); no /tmp/.X0-lock; its fds are not readable by the
# user. The display is proven by the kernel: SO_PEERCRED of both listeners of
# X<N> (file and abstract) is the pid of this Xorg.
# jetson [kinds]: alice's x11 session c2, Leader 2269 (gdm-x-session); the root
# Xorg (a real listener on X0, <kinds> — both by default) is its child.
jetson(){
    new_root
    user_sessions alice c2
    session c2 seat0 user x11 "" active no
    echo "Leader=2269" >> "$FAKE/session.c2"
    pstat 2269 1 gdm-x-session
    xlisten 0 "${1:-both}"
    XPID="$LPID"
    rootxorg "$XPID" 2269 vt2 -displayfd 3 -auth "/run/user/$ME/gdm/Xauthority" -nolisten tcp \
        -background none -noreset -keeptty -novtswitch -verbose 3
    gdm_auth :0
}
jetson
xs xs_find_display alice
eq "Xorg root сеанса — код 0" 0 "$RC"
eq "Xorg root сеанса — :0" ":0" "$OUT"
has "путь назван — Xorg root" "Xorg $XPID (root)" "$ERR"
has "путь назван — сеанс" "c2" "$ERR"
has "Leader спрошен у logind" "show-session -p Leader -- c2" "$(cat "$FAKE/loginctl.log")"
has "Xorg root ищется по uid 0" "-u 0 -x Xorg" "$(cat "$FAKE/pgrep.log")"
has "подтверждение authority — по unix/:0" "-display unix/:0" "$(cat "$FAKE/xdpyinfo.log")"
eq "зонд SO_PEERCRED ничего не пишет в сокет X" "" "$(cat "$FAKE/written" 2>/dev/null)"
xs _xs_peer_held 0 "$XPID" "$ME"
eq "_xs_peer_held: оба слушателя X0 — у Xorg" 0 "$RC"
xs _xs_peer_held 0 "$XPID"
eq "_xs_peer_held без uid пользователя — отказ" 1 "$RC"
xs _xs_peer "$ROOT/tmp/.X11-unix/X0"
eq "_xs_peer: pid и uid слушателя файла (uid 0 — подмена теста)" "$XPID 0" "$OUT"
xs _xs_peer "@$ROOT/tmp/.X11-unix/X0"
eq "_xs_peer: pid и uid абстрактного слушателя" "$XPID 0" "$OUT"
# Without the override — what the kernel says: the real uid of the listener.
OUT="$(env -i PATH=/usr/bin:/bin CREAM_ROOT="$ROOT" /bin/bash -euo pipefail -c '. "$1"; _xs_peer "$2"' xs "$LIB" "$ROOT/tmp/.X11-unix/X0" 2>/dev/null)"
eq "_xs_peer, настоящий perl: pid и настоящий uid" "$XPID $ME" "$OUT"
# The Xorg is a grandchild of the Leader (startx under login: xinit between).
new_root
user_sessions alice c2
session c2 seat0 user x11 "" active no
echo "Leader=700" >> "$FAKE/session.c2"
pstat 700 1 login; pstat 701 700 bash; pstat 702 701 xinit
xlisten 0 both
rootxorg "$LPID" 702 :0 vt1 -keeptty -auth "/home/alice/.serverauth.1234"
: > "$ROOT/home/alice/.serverauth.1234"
echo "$ROOT/home/alice/.Xauthority" > "$FAKE/x.:0"; : > "$ROOT/home/alice/.Xauthority"
xs xs_find_display alice
eq "Xorg root — потомок Leader через xinit — :0" ":0" "$OUT"

# Each case breaks one proof — the cookie of alice is not offered to anyone.
for c in abstractforeign fileforeign bothforeign twodisplays notunderleader noleader \
        authforeign authwritable authlink noauth notroot nosockfile socklink peeruidforeign \
        peeruiduser sockforeign; do
    [[ "$c" =~ ^(abstractforeign|fileforeign|bothforeign|twodisplays)$ ]] || jetson
    case "$c" in
        # SO_PEERCRED keeps the pid of listen() after the listener is gone: a
        # stranger's listeners carry a recycled pid of the Xorg (pid_max wrap)
        # — the uid of the listener is not the owner of /proc/<pid>.
        peeruidforeign) echo "$BOB" > "$FAKE/peeruid.$XPID" ;;
        # The listener is alice's while /proc/<pid> is root's — not the same process.
        peeruiduser) echo "$ME" > "$FAKE/peeruid.$XPID" ;;
        # The socket file of X0 is bob's: not probed at all.
        sockforeign) owner /tmp/.X11-unix/X0 "$BOB" ;;
        # xcb tries the abstract name first: another process holds it.
        abstractforeign)
            jetson file; xlisten 0 abstract ;;
        fileforeign)
            jetson abstract; xlisten 0 file ;;
        # Both listeners of X0 are another process's; the root Xorg holds none.
        bothforeign)
            new_root
            user_sessions alice c2
            session c2 seat0 user x11 "" active no
            echo "Leader=2269" >> "$FAKE/session.c2"
            pstat 2269 1 gdm-x-session
            xlisten 0 both
            rootxorg 2280 2269 vt2 -displayfd 3 -auth "/run/user/$ME/gdm/Xauthority" -nolisten tcp
            gdm_auth :0 ;;
        # Two displays of one Xorg — which one is the session is not known.
        twodisplays)
            new_root
            user_sessions alice c2
            session c2 seat0 user x11 "" active no
            echo "Leader=2269" >> "$FAKE/session.c2"
            pstat 2269 1 gdm-x-session
            xlisten "0 1" both
            rootxorg "$LPID" 2269 vt2 -displayfd 3 -auth "/run/user/$ME/gdm/Xauthority" -nolisten tcp
            gdm_auth :0; gdm_auth :1 ;;
        # A root Xorg of another session (the greeter, another seat).
        notunderleader) pstat 2269 1 gdm-x-session; pstat "$XPID" 999 Xorg; pstat 999 1 gdm-session-worker ;;
        noleader) session c2 seat0 user x11 "" active no ;;
        # -auth is not alice's own file: the server was not started for her.
        authforeign) owner "/run/user/$ME/gdm/Xauthority" "$BOB" ;;
        authwritable) chmod 666 "$ROOT/run/user/$ME/gdm/Xauthority" ;;
        authlink)
            mkdir -p "$ROOT/elsewhere"; mv "$ROOT/run/user/$ME/gdm/Xauthority" "$ROOT/elsewhere/a"
            ln -s "$ROOT/elsewhere/a" "$ROOT/run/user/$ME/gdm/Xauthority" ;;
        noauth) xorg "$XPID" vt2 -displayfd 3 -nolisten tcp ;;
        # pgrep -u 0 lists it, /proc says bob: not root's.
        notroot) owner "/proc/$XPID" "$BOB" ;;
        # The socket file is gone (or is a link): what xcb would reach is unknown.
        nosockfile) rm -f "$ROOT/tmp/.X11-unix/X0" ;;
        socklink)
            mv "$ROOT/tmp/.X11-unix/X0" "$ROOT/tmp/.X11-unix/real0"
            ln -s real0 "$ROOT/tmp/.X11-unix/X0" ;;
    esac
    xs xs_find_display alice
    eq "Xorg root ($c) — код 1" 1 "$RC"
    eq "Xorg root ($c) — cookie не отдана (xdpyinfo не звался на :0)" "" "$(xshown :0)"
done
# A socket file of another owner is not probed (nor are hundreds of them —
# two perl runs a socket every 5 s otherwise).
jetson
owner /tmp/.X11-unix/X0 "$BOB"
xs xs_find_display alice
eq "сокет X0 чужого владельца — perl не звался" "" "$(cat "$FAKE/perl.log" 2>/dev/null)"
jetson
python3 -c 'import socket, sys; [socket.socket(socket.AF_UNIX).bind(sys.argv[1] + "/X%d" % i) for i in range(1, 41)]' \
    "$ROOT/tmp/.X11-unix"
for i in $(seq 1 40); do owner "/tmp/.X11-unix/X$i" "$BOB"; done
xs xs_find_display alice
eq "40 чужих сокетов X<N> — :0 находится" ":0" "$OUT"
eq "40 чужих сокетов X<N> — зонд только у X0" "" "$(grep -v '/X0$' "$FAKE/perl.log")"

# No perl (perl-base is Essential on Debian and Ubuntu, but): nothing to ask
# the kernel with — refused, not vacuously true. The PATH holds every tool the
# library uses but perl; the same PATH with perl passes — perl is the only
# difference, and the refusal says so.
jetson
mkdir -p "$ROOT/noperl"
for t in bash env cat head tr sed cut awk; do ln -s "$(command -v "$t")" "$ROOT/noperl/$t"; done
ln -s "$ROOT/bin/stat" "$ROOT/noperl/stat"
noperl(){
    OUT="$(env -i PATH="$ROOT/noperl" FAKE="$FAKE" CREAM_ROOT="$ROOT" /bin/bash -euo pipefail \
        -c '. "$1"; _xs_peer_held 0 "$2" "$3" && echo yes || echo "rc=$?"' xs "$LIB" "$XPID" "$ME" 2>"$TMP/err")"
    ERR="$(cat "$TMP/err")"
}
noperl
eq "нет perl — отказ" "rc=1" "$OUT"
has "нет perl — сказано" "нет perl" "$ERR"
ln -s "$ROOT/bin/perl" "$ROOT/noperl/perl"
noperl
eq "тот же PATH с perl — принят" "yes" "$OUT"

echo "== запасной путь 2: Xorg root на :0 — только по fd, не по SO_PEERCRED =="
# Jetson has needs_root_rights=yes: another console user B runs `startx -- :0`
# — a root Xorg, a root lock with its pid, both listeners its pid — and
# `xhost +si:localuser:alice`; alice's cookie opens it. The wrapper must not
# show B's screen (and pass B the operator's input): a root Xorg is taken only
# under alice's own session (fallback 1, _xs_root_xorgs), never by fallback 2.
for c in nosession foreignsession; do
    new_root
    : > "$ROOT/home/alice/.Xauthority"
    echo "$ROOT/home/alice/.Xauthority" > "$FAKE/x.:0"
    xlisten 0 both
    XPID="$LPID"
    xlock 0 "$(printf '%10d' "$XPID")"$'\n'
    owner /tmp/.X0-lock 0
    if [[ "$c" == foreignsession ]]; then
        user_sessions alice c2
        session c2 seat0 user x11 "" online no
        echo "Leader=2269" >> "$FAKE/session.c2"
        pstat 2269 1 gdm-x-session
        pstat 800 1 login; pstat 801 800 xinit
        rootxorg "$XPID" 801 :0 vt3 -auth /home/bob/.serverauth.1
        : > "$ROOT/home/bob/.serverauth.1"; owner /home/bob/.serverauth.1 "$BOB"
    else
        mkdir -p "$ROOT/proc/$XPID"; echo Xorg > "$ROOT/proc/$XPID/comm"
        owner "/proc/$XPID" 0; echo 0 > "$FAKE/peeruid.$XPID"
    fi
    xs xs_find_display alice
    eq "Xorg root чужого консольного сеанса на :0 ($c) — код 1" 1 "$RC"
    eq "Xorg root чужого консольного сеанса на :0 ($c) — xdpyinfo не звался" "" "$(xshown :0)"
done
new_root
: > "$ROOT/home/alice/.Xauthority"
echo "$ROOT/home/alice/.Xauthority" > "$FAKE/x.:0"
xlisten 0 file
XPID="$LPID"
xlisten 0 abstract
xlock 0 "$(printf '%10d' "$XPID")"$'\n'
mkdir -p "$ROOT/proc/$XPID"; echo Xorg > "$ROOT/proc/$XPID/comm"
owner /tmp/.X0-lock 0; owner "/proc/$XPID" 0
xs xs_find_display alice
eq "Xorg root на :0, абстрактное имя чужое — код 1" 1 "$RC"
eq "Xorg root на :0, абстрактное имя чужое — cookie не отдана" "" "$(xshown :0)"

echo "== подтверждение — только authority самого пользователя и с контролем доступа =="
# Only the -auth of an Xorg opens :1 — xs_find_authority finds it, the
# confirmation of a found display does not take it.
new_root
printf '4242\n' > "$FAKE/pgrep.all"
echo 4242 > "$FAKE/pgrep.u$ME"
xorg 4242 :1 vt2 -auth /tmp/serverauth.x
xsrv 1 4242
mkdir -p "$ROOT/tmp"; : > "$ROOT/tmp/serverauth.x"
echo "$ROOT/tmp/serverauth.x" > "$FAKE/x.:1"
xs xs_find_authority alice :1
eq "-auth Xorg — xs_find_authority по-прежнему находит" "$ROOT/tmp/serverauth.x" "$OUT"
xs xs_find_display alice
eq "-auth Xorg — подтверждением не считается" 1 "$RC"
# The user's own file that others may write — not the user's authority.
new_root
echo 4242 > "$FAKE/pgrep.u$ME"
xorg 4242 :1 vt2
xsrv 1 4242
gdm_auth :1; chmod 666 "$ROOT/run/user/$ME/gdm/Xauthority"
xs xs_find_display alice
eq "authority с записью для всех — не подтверждение" 1 "$RC"
# A display without access control (Xorg -ac) opens with any authority.
new_root
echo 4242 > "$FAKE/pgrep.u$ME"
xorg 4242 :1 vt2 -ac
xsrv 1 4242
gdm_auth :1; : > "$FAKE/noac.:1"
xs xs_find_display alice
eq "без контроля доступа — код 1" 1 "$RC"
has "без контроля доступа — сказано" "контроль доступа" "$ERR"
new_root
gdm_auth :0; : > "$FAKE/noac.:0"
x0srv
xs xs_find_display alice
eq "запасной путь 2 без контроля доступа — код 1" 1 "$RC"
# SDDM: the user's authority in the runtime dir.
new_root
echo 4242 > "$FAKE/pgrep.u$ME"
xorg 4242 :1 vt2
xsrv 1 4242
mkdir -p "$ROOT/run/user/$ME"; : > "$ROOT/run/user/$ME/xauth_AbC123"
echo "$ROOT/run/user/$ME/xauth_AbC123" > "$FAKE/x.:1"
xs xs_find_display alice
eq "xauth_* в runtime-dir — :1" ":1" "$OUT"

echo "== SDDM: authority сеанса — /tmp/xauth_* пользователя (П27б) =="
# SDDM 0.20 (Kubuntu 24.04) starts a root Xorg with -auth /var/run/sddm/…
# (not readable by the user) and gives the session XAUTHORITY=/tmp/xauth_XXXXXX,
# 0600, owned by the user. /tmp is everyone's: the file counts only when it is
# a regular file (not a link) of the session's uid, readable by nobody else,
# and it opens the display over unix/:N.
# sddm_auth <name> <display>: alice's /tmp/xauth_<name>, 0600; it opens <display>.
sddm_auth(){ mkdir -p "$ROOT/tmp"; : > "$ROOT/tmp/xauth_$1"; chmod 600 "$ROOT/tmp/xauth_$1"; echo "$ROOT/tmp/xauth_$1" > "$FAKE/x.$2"; }
new_root
echo 900 > "$FAKE/pgrep.all"
xorg 900 :0 -seat seat0 -auth /var/run/sddm/abc -nolisten tcp -displayfd 16
sddm_auth AbC123 :0
xs xs_find_authority alice :0
eq "SDDM /tmp/xauth_* — код 0" 0 "$RC"
eq "SDDM /tmp/xauth_*" "$ROOT/tmp/xauth_AbC123" "$OUT"
has "SDDM: проверено по unix/:0" "$ROOT/tmp/xauth_AbC123 -display unix/:0" "$(cat "$FAKE/xdpyinfo.log")"
for c in symlink foreign 644 640 604 dir noopen; do
    new_root
    sddm_auth AbC123 :0
    case "$c" in
        symlink)
            mkdir -p "$ROOT/elsewhere"; mv "$ROOT/tmp/xauth_AbC123" "$ROOT/elsewhere/a"
            ln -s "$ROOT/elsewhere/a" "$ROOT/tmp/xauth_AbC123" ;;
        foreign) owner /tmp/xauth_AbC123 "$BOB" ;;
        644|640|604) chmod "$c" "$ROOT/tmp/xauth_AbC123" ;;
        dir) rm -f "$ROOT/tmp/xauth_AbC123"; mkdir "$ROOT/tmp/xauth_AbC123" ;;
        noopen) rm -f "$FAKE/x.:0" ;;
    esac
    xs xs_find_authority alice :0
    eq "/tmp/xauth_* ($c) — код 1" 1 "$RC"
    eq "/tmp/xauth_* ($c) — не отдан" "" "$OUT"
    if [[ "$c" != noopen ]]; then
        eq "/tmp/xauth_* ($c) — xdpyinfo с ним не звался" "" "$(grep -F "xauth_AbC123 " "$FAKE/xdpyinfo.log" 2>/dev/null)"
    fi
done
# Root owns it — not the session's uid either.
new_root
sddm_auth AbC123 :0
owner /tmp/xauth_AbC123 0
xs xs_find_authority alice :0
eq "/tmp/xauth_* root — код 1" 1 "$RC"
# Confirmation of a display found without logind takes it the same way.
new_root
echo 4242 > "$FAKE/pgrep.u$ME"
xorg 4242 vt2 -displayfd 3
xsock 4242 50002 /tmp/.X11-unix/X1
xsock 4242 50003 @/tmp/.X11-unix/X1
sddm_auth Zz9 :1
xs xs_find_display alice
eq "подтверждение по /tmp/xauth_* — :1" ":1" "$OUT"
new_root
echo 4242 > "$FAKE/pgrep.u$ME"
xorg 4242 vt2 -displayfd 3
xsock 4242 50002 /tmp/.X11-unix/X1
xsock 4242 50003 @/tmp/.X11-unix/X1
sddm_auth Zz9 :1; chmod 644 "$ROOT/tmp/xauth_Zz9"
xs xs_find_display alice
eq "подтверждение по /tmp/xauth_* 644 — код 1" 1 "$RC"
new_root
echo 4242 > "$FAKE/pgrep.u$ME"
xorg 4242 vt2 -displayfd 3
xsock 4242 50002 /tmp/.X11-unix/X1
xsock 4242 50003 @/tmp/.X11-unix/X1
sddm_auth Zz9 :1; owner /tmp/xauth_Zz9 "$BOB"
xs xs_find_display alice
eq "подтверждение по /tmp/xauth_* чужого uid — код 1" 1 "$RC"

echo "== журнал: XS_QUIET молчит, неудача authority названа =="
new_root
user_sessions alice 3
session 3 seat0 user x11 :0 active no
XS_QUIET=1 xs xs_find_display alice
eq "XS_QUIET — дисплей тот же" ":0" "$OUT"
eq "XS_QUIET — в журнале пусто" "" "$ERR"
xs xs_find_display alice
has "без XS_QUIET — путь назван" "logind Display" "$ERR"
xs xs_find_authority alice :0
eq "authority нет — код 1" 1 "$RC"
has "authority нет — сказано" "authority" "$ERR"
has "authority нет — дисплей назван" ":0" "$ERR"
XS_QUIET=1 xs xs_find_authority alice :0
eq "XS_QUIET: authority нет — молча" "" "$ERR"

echo "== Xorg без :N, lock-файла и сокета — запасной путь :0 =="
new_root
user_sessions alice c2
session c2 seat0 user x11 "" active no
echo 4242 > "$FAKE/pgrep.u$ME"
xorg 4242 vt2 -displayfd 3 -auth "/run/user/$ME/gdm/Xauthority"
gdm_auth :0
x0srv 4300
xs xs_find_display alice
eq "ничего у Xorg — :0 с authority" ":0" "$OUT"

echo "== нет ни сеанса, ни Xorg — :0, если authority проходит =="
new_root
: > "$ROOT/home/alice/.Xauthority"
echo "$ROOT/home/alice/.Xauthority" > "$FAKE/x.:0"
x0srv
xs xs_find_display alice
eq "запасной путь 2 — код 0" 0 "$RC"
eq "запасной путь 2 — :0" ":0" "$OUT"
has "путь назван — authority" "authority" "$ERR"
rm -f "$FAKE/x.:0"
xs xs_find_display alice
eq "authority не проходит — код 1" 1 "$RC"
eq "authority не проходит — пусто" "" "$OUT"

echo "== запасной путь 2: cookie — только настоящему серверу :0 (lock, Xorg, сокет — root или пользователя) =="
# fake_x0 <case>: alice's authority would open :0 — a fake X server on a free
# :0 answers anything. Each case breaks one proof; the cookie must not be sent.
cases="nolock nosock locklink lockbob lockwritable procbob notxorg deadpid sockbob socklink sockfile"
# Bound to the process: the listeners of X0 are the Xorg's fds, and only its.
cases+=" sockforeign abstractforeign noabstract nofilelistener fdunreadable nonetunix"
for c in $cases; do
    new_root
    : > "$ROOT/home/alice/.Xauthority"
    echo "$ROOT/home/alice/.Xauthority" > "$FAKE/x.:0"
    x0srv 4300
    case "$c" in
        nolock) rm -f "$ROOT/tmp/.X0-lock" ;;
        nosock) rm -f "$ROOT/tmp/.X11-unix/X0" ;;
        locklink) mv "$ROOT/tmp/.X0-lock" "$ROOT/tmp/lock.real"; ln -s lock.real "$ROOT/tmp/.X0-lock" ;;
        lockbob) owner /tmp/.X0-lock "$BOB" ;;
        lockwritable) chmod 0666 "$ROOT/tmp/.X0-lock" ;;
        procbob) owner /proc/4300 "$BOB" ;;
        notxorg) echo evil > "$ROOT/proc/4300/comm" ;;
        deadpid) rm -r -f "$ROOT/proc/4300" ;;
        sockbob) owner /tmp/.X11-unix/X0 "$BOB" ;;
        socklink) rm -f "$ROOT/tmp/.X11-unix/X0"; ln -s /run/evil "$ROOT/tmp/.X11-unix/X0" ;;
        sockfile) rm -f "$ROOT/tmp/.X11-unix/X0"; : > "$ROOT/tmp/.X11-unix/X0" ;;
        # The file socket is held by another process (4400), not the lock's Xorg.
        sockforeign)
            rm -f "$ROOT/proc/4300/fd"/*; : > "$ROOT/proc/net/unix"
            xsock 4400 61000 /tmp/.X11-unix/X0; xsock 4300 61001 @/tmp/.X11-unix/X0 ;;
        # xcb tries the abstract @/tmp/.X11-unix/X0 first: another process has it.
        abstractforeign)
            rm -f "$ROOT/proc/4300/fd"/*; : > "$ROOT/proc/net/unix"
            xsock 4300 61000 /tmp/.X11-unix/X0; xsock 4400 61001 @/tmp/.X11-unix/X0 ;;
        # Nobody holds the abstract name — anyone may take it before xcb comes.
        noabstract)
            rm -f "$ROOT/proc/4300/fd"/*; : > "$ROOT/proc/net/unix"
            xsock 4300 61000 /tmp/.X11-unix/X0 ;;
        nofilelistener)
            rm -f "$ROOT/proc/4300/fd"/*; : > "$ROOT/proc/net/unix"
            xsock 4300 61001 @/tmp/.X11-unix/X0 ;;
        # The fds of the Xorg are not readable (root's Xorg, the wrapper is the user).
        fdunreadable) rm -r -f "$ROOT/proc/4300/fd" ;;
        nonetunix) rm -f "$ROOT/proc/net/unix" ;;
    esac
    xs xs_find_display alice
    eq "подделка :0 ($c) — код 1" 1 "$RC"
    eq "подделка :0 ($c) — cookie не отдана (xdpyinfo не звался на :0)" "" "$(xshown :0)"
done
# LightDM: Xorg of root — lock, process and socket are root's.
new_root
: > "$ROOT/home/alice/.Xauthority"
echo "$ROOT/home/alice/.Xauthority" > "$FAKE/x.:0"
x0srv 4300
owner /tmp/.X0-lock 0; owner /proc/4300 0; owner /tmp/.X11-unix/X0 0
xs xs_find_display alice
eq "Xorg root на :0 (LightDM) — :0" ":0" "$OUT"

echo "== Wayland: тип отдаётся, дисплей не ищется =="
new_root
user_sessions alice c2
session c2 seat0 user wayland "" active no
: > "$ROOT/home/alice/.Xauthority"
echo "$ROOT/home/alice/.Xauthority" > "$FAKE/x.:0"
xs xs_seat0_session alice
eq "wayland — тип отдаётся" "c2 wayland - active" "$OUT"
xs xs_find_display alice
eq "wayland — код 2" 2 "$RC"
eq "wayland — дисплея нет" "" "$OUT"
eq "wayland — Xorg не ищется" "" "$(cat "$FAKE/pgrep.log" 2>/dev/null)"
eq "wayland — authority не проверяется" "" "$(cat "$FAKE/xdpyinfo.log" 2>/dev/null)"

echo "== на seat0 другой пользователь =="
new_root
user_sessions bob c5
session c5 seat0 user x11 :0 active no bob
printf 'Id=seat0\nActiveSession=c5\nCanGraphical=yes\n' > "$FAKE/seat.seat0"
xs xs_seat0_session alice
eq "alice не вошла — код 1" 1 "$RC"
eq "alice не вошла — пусто" "" "$OUT"
xs xs_seat0_active
eq "активный seat0 — код 0" 0 "$RC"
eq "активный seat0 — bob x11 user" "bob x11 user" "$OUT"

echo "== экран входа на seat0: greeter не сеанс пользователя =="
new_root
user_sessions gdm c1
session c1 seat0 greeter wayland "" active no gdm
user_sessions alice c1
printf 'Id=seat0\nActiveSession=c1\n' > "$FAKE/seat.seat0"
xs xs_seat0_session alice
eq "greeter не берётся — код 1" 1 "$RC"
xs xs_seat0_active
eq "активный seat0 — экран входа" "gdm wayland greeter" "$OUT"

echo "== Remote=yes (ssh) не берётся =="
new_root
user_sessions alice 7 c2
session 7 "" user tty "" active yes
session c2 seat0 user x11 :0 online no
xs xs_seat0_session alice
eq "ssh пропущен, берётся seat0" "c2 x11 :0 online" "$OUT"
new_root
user_sessions alice 7 8
session 7 "" user tty "" active yes
session 8 seat0 user x11 :0 active yes
xs xs_seat0_session alice
eq "только удалённые — код 1" 1 "$RC"
eq "только удалённые — пусто" "" "$OUT"

echo "== active раньше online, независимо от порядка =="
new_root
user_sessions alice c1 c3
session c1 seat0 user x11 :0 online no
session c3 seat0 user x11 :1 active no
xs xs_seat0_session alice
eq "active выбран" "c3 x11 :1 active" "$OUT"
xs xs_find_display alice
eq "дисплей active-сеанса" ":1" "$OUT"
new_root
user_sessions alice c3 c1
session c3 seat0 user x11 :1 closing no
session c1 seat0 user x11 :0 online no
xs xs_seat0_session alice
eq "closing пропущен, online выбран" "c1 x11 :0 online" "$OUT"

echo "== logind недоступен — пусто, без падения =="
new_root
touch "$FAKE/no-logind"
xs xs_seat0_session alice
eq "нет logind: seat0-сеанс — код 1" 1 "$RC"
eq "нет logind: seat0-сеанс — пусто" "" "$OUT"
xs xs_seat0_active
eq "нет logind: активный — код 1" 1 "$RC"
eq "нет logind: активный — пусто" "" "$OUT"
: > "$ROOT/home/alice/.Xauthority"
echo "$ROOT/home/alice/.Xauthority" > "$FAKE/x.:0"
x0srv
xs xs_find_display alice
eq "нет logind: запасной путь 2 — :0" ":0" "$OUT"
new_root
rm -f "$ROOT/bin/loginctl"
OUT="$(env -i PATH="$ROOT/bin" FAKE="$FAKE" CREAM_ROOT="$ROOT" /bin/bash -euo pipefail -c '. "$1"; xs_seat0_session alice || echo "rc=$?"' xs "$LIB" 2>/dev/null)"
eq "нет loginctl вовсе — код 1 без падения" "rc=1" "$OUT"

echo "== authority: кандидаты по порядку, -auth из Xorg =="
new_root
mkdir -p "$ROOT/run/user/$ME/gdm" "$ROOT/run/lightdm/alice"
: > "$ROOT/home/alice/.Xauthority"
: > "$ROOT/run/user/$ME/gdm/Xauthority"
echo "$ROOT/run/user/$ME/gdm/Xauthority" > "$FAKE/x.:1"
xs xs_find_authority alice :1
eq "gdm Xauthority — код 0" 0 "$RC"
eq "gdm Xauthority" "$ROOT/run/user/$ME/gdm/Xauthority" "$OUT"
has "сначала ~/.Xauthority" "$ROOT/home/alice/.Xauthority -display unix/:1" "$(head -1 "$FAKE/xdpyinfo.log")"
new_root
mkdir -p "$ROOT/run/lightdm/alice"
: > "$ROOT/run/lightdm/alice/xauthority"
echo "$ROOT/run/lightdm/alice/xauthority" > "$FAKE/x.:0"
xs xs_find_authority alice :0
eq "LightDM xauthority" "$ROOT/run/lightdm/alice/xauthority" "$OUT"
new_root
echo 900 > "$FAKE/pgrep.all"
xorg 900 :0 -seat seat0 -auth /var/run/sddm/abc -nolisten tcp
mkdir -p "$ROOT/var/run/sddm"; : > "$ROOT/var/run/sddm/abc"
echo "$ROOT/var/run/sddm/abc" > "$FAKE/x.:0"
xs xs_find_authority alice :0
eq "-auth из командной строки Xorg" "$ROOT/var/run/sddm/abc" "$OUT"
new_root
xs xs_find_authority alice :0
eq "ни один кандидат — код 1" 1 "$RC"
eq "ни один кандидат — пусто" "" "$OUT"
xs xs_find_authority alice '0; touch /tmp/x'
eq "дисплей не :N — код 1" 1 "$RC"
eq "дисплей не :N — xdpyinfo не звался" "" "$(cat "$FAKE/xdpyinfo.log" 2>/dev/null)"

echo "== имя пользователя: не опция, не путь =="
new_root
for u in "" "-p" "--help" "a/../b" "a b" 'a$(id)'; do
    xs xs_seat0_session "$u"
    eq "seat0-сеанс «$u» — код 1" 1 "$RC"
    xs xs_find_display "$u"
    eq "дисплей «$u» — код 1" 1 "$RC"
    xs xs_find_authority "$u" :0
    eq "authority «$u» — код 1" 1 "$RC"
done
eq "плохое имя — loginctl не звался" "" "$(cat "$FAKE/loginctl.log" 2>/dev/null)"
eq "плохое имя — pgrep не звался" "" "$(cat "$FAKE/pgrep.log" 2>/dev/null)"
xs xs_find_display nosuchuser
eq "нет в passwd — код 1" 1 "$RC"

echo
echo "test-x-session: прошло $pass, упало $fail"
(( fail == 0 ))
