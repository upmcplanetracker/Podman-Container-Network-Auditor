#!/usr/bin/env bash
#
# Offline tests for podman-network-audit.
#
# Builds a fake procfs tree and a fake `podman` executable, then runs the
# script against them once per available awk implementation (mawk, gawk,
# busybox awk), so IPv6, UDP, pods and access-denied cases are covered
# without needing real containers or an IPv6-enabled kernel.
#
# Usage: tests/run-tests.sh [SCRIPT]

set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd) || exit 1
SCRIPT="${1:-$ROOT/podman-network-audit}"
# Without a work dir every fixture path below would point at / instead.
WORK=$(mktemp -d) || exit 1
if [[ ! -d $WORK ]]; then echo "mktemp -d failed" >&2; exit 1; fi
trap 'rm -rf "$WORK"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

failures=0
passes=0

pass() { passes=$((passes + 1)); }
fail() { failures=$((failures + 1)); printf '  FAIL: %s\n' "$*"; }

# ── Fixture helpers ───────────────────────────────────────────

PROC="$WORK/proc"
TCP_HEADER="  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode"

# sock FILE LOCAL REMOTE STATE — append one socket line to a /proc net table.
sock() {
    local file=$1
    [[ -f $file ]] || echo "$TCP_HEADER" >"$file"
    printf '   0: %s %s %s 00000000:00000000 00:00000000 00000000  1000        0 12345\n' "$2" "$3" "$4" >>"$file"
}

# stat_line PID STARTTIME — a /proc/PID/stat line. The comm field contains
# ") " on purpose, to check that parsing skips to the last ") ".
stat_line() {
    printf '%s (odd) name) S %s%s\n' "$1" "$(printf '0 %.0s' {1..18})" "$2"
}

# mkproc PID NETNS [ROOT] — create ROOT/PID (default ROOT: $PROC) with empty
# socket tables, a stat file and a netns link.
mkproc() {
    local root=${3:-$PROC}
    local dir="$root/$1/net"
    mkdir -p "$dir" "$root/$1/ns"
    for f in tcp tcp6 udp udp6; do echo "$TCP_HEADER" >"$dir/$f"; done
    stat_line "$1" 1000 >"$root/$1/stat"
    ln -s "net:[$2]" "$root/$1/ns/net"
}

ANY4=00000000
ANY6=00000000000000000000000000000000
LO6=00000000000000000000000001000000
FD00_5=000000FD000000000000000005000000      # fd00::5
MAPPED=0000000000000000FFFF00000500000A      # ::ffff:10.0.0.5
NOPEER4=00000000:0000
NOPEER6=00000000000000000000000000000000:0000

# 101 dual: explicit 0.0.0.0:80 + [::]:80, published 80 -> 8080 (twice, v4+v6 host binds)
mkproc 101 1001
sock "$PROC/101/net/tcp" "$ANY4:0050" "$NOPEER4" 0A
sock "$PROC/101/net/tcp6" "$ANY6:0050" "$NOPEER6" 0A
# 102 v6wild: only [::]:4533 — dual-stack through v4-mapped addresses
mkproc 102 1002
sock "$PROC/102/net/tcp6" "$ANY6:11B5" "$NOPEER6" 0A
# 103 v6only: specific IPv6 address fd00::5:8080
mkproc 103 1003
sock "$PROC/103/net/tcp6" "$FD00_5:1F90" "$NOPEER6" 0A
# 104 v4only: 0.0.0.0:22
mkproc 104 1004
sock "$PROC/104/net/tcp" "$ANY4:0016" "$NOPEER4" 0A
# 105 loopback: 127.0.0.1:9000 and [::1]:9001
mkproc 105 1005
sock "$PROC/105/net/tcp" "0100007F:2328" "$NOPEER4" 0A
sock "$PROC/105/net/tcp6" "$LO6:2329" "$NOPEER6" 0A
# 106 specificv4: bound to its own container IP 10.88.0.7:83 (old script said "No listeners")
mkproc 106 1006
sock "$PROC/106/net/tcp" "0700580A:0053" "$NOPEER4" 0A
# 107 dns: UDP 0.0.0.0:53 + [::]:53, plus a connected UDP client socket to ignore
mkproc 107 1007
sock "$PROC/107/net/udp" "$ANY4:0035" "$NOPEER4" 07
sock "$PROC/107/net/udp6" "$ANY6:0035" "$NOPEER6" 07
sock "$PROC/107/net/udp" "0700580A:C350" "08080808:0035" 01
# 108 denied: socket tables not readable
mkdir -p "$PROC/108/ns" && ln -s "net:[1008]" "$PROC/108/ns/net"
# 109 idle: only an established outbound TCP connection
mkproc 109 1009
sock "$PROC/109/net/tcp" "0700580A:C350" "0101A8C0:01BB" 01
# 110 infra, 111 pod-app, 112 pod-sidecar: one shared namespace
mkproc 110 1010
sock "$PROC/110/net/tcp" "$ANY4:005A" "$NOPEER4" 0A
mkdir -p "$PROC/111" "$PROC/112"
ln -s "$PROC/110/net" "$PROC/111/net" && ln -s "$PROC/110/ns" "$PROC/111/ns"
ln -s "$PROC/110/net" "$PROC/112/net" && ln -s "$PROC/110/ns" "$PROC/112/ns"
stat_line 111 1000 >"$PROC/111/stat"
stat_line 112 1000 >"$PROC/112/stat"
# 113 host network
mkproc 113 1013
# 114 mapped: IPv4 address bound through an AF_INET6 socket
mkproc 114 1014
sock "$PROC/114/net/tcp6" "$MAPPED:1B58" "$NOPEER6" 0A
# 115 joiner: --network container:<dual>, sorts before "dual"
mkdir -p "$PROC/115"
ln -s "$PROC/101/net" "$PROC/115/net" && ln -s "$PROC/101/ns" "$PROC/115/ns"
stat_line 115 1000 >"$PROC/115/stat"
# 116 many: six IPv4 listeners on ports 3000-3005, to exercise line wrapping
mkproc 116 1016
for hport in 0BB8 0BB9 0BBA 0BBB 0BBC 0BBD; do sock "$PROC/116/net/tcp" "$ANY4:$hport" "$NOPEER4" 0A; done

POD_ID=aaaaaaaaaaaa0000000000000000000000000000000000000000000000000000
DUAL_ID=d101000000000000000000000000000000000000000000000000000000000000
cat >"$WORK/inspect.txt" <<EOF
$DUAL_ID|dual|101|bridge|false||80/tcp=8080,80/tcp=8080,
c102|v6wild|102|pasta|false||4533/tcp=4533,
c103|v6only|103|bridge|false||
c104|v4only|104|bridge|false||
c105|loopback|105|bridge|false||
c106|specificv4|106|bridge|false||
c107|dns|107|bridge|false||53/udp=53,53/tcp=53,
c108|denied|108|bridge|false||
c109|idle|109|bridge|false||
c110|aaaaaaaaaaaa-infra|110|bridge|true|$POD_ID|90/tcp=9090,
c111|pod-app|111|container:c110|false|$POD_ID|90/tcp=9090,
c112|pod-sidecar|112|container:c110|false|$POD_ID|90/tcp=9090,
c113|hostnet|113|host|false||
c114|mapped|114|bridge|false||
c115|a-joiner|115|container:$DUAL_ID|false||80/tcp=8080,
c116|many|116|bridge|false||
EOF

# ── Edge-case fixtures: races, unreadable and malformed tables ──

# 201 stopped between `ps` and `inspect`: inspect reports PID 0.
# 202 restarted after inspect: /proc/202 is gone, podman now reports PID 9202.
# 203 hidden by hidepid: /proc/203 is invisible, podman still reports 203.
# (/proc/201, /proc/202 and /proc/203 are deliberately not created.)
# 204 malformed: a LISTEN line whose address is not hex.
mkproc 204 1204
sock "$PROC/204/net/tcp" "ZZZZZZZZ:0050" "$NOPEER4" 0A
# 205 tcp6 exists but cannot be read (a directory stands in for EACCES/EIO,
# since root ignores file modes).
mkproc 205 1205
rm "$PROC/205/net/tcp6" && mkdir "$PROC/205/net/tcp6"
# 206 empty tcp table (read returned nothing).
mkproc 206 1206
: >"$PROC/206/net/tcp"
# 207 healthy IPv4 listener, to check the rest of the run still works.
mkproc 207 1207
sock "$PROC/207/net/tcp" "$ANY4:0016" "$NOPEER4" 0A
# 208 missing udp table (always present on a real kernel).
mkproc 208 1208
rm "$PROC/208/net/udp"

# 209 restarted after inspect, and its old PID already belongs to another
# process with a listener: podman now reports 9209.
mkproc 209 1209
sock "$PROC/209/net/tcp" "$ANY4:270F" "$NOPEER4" 0A

cat >"$WORK/inspect-edge.txt" <<EOF
e201|stopped|0|bridge|false||
e202|restarted|202|bridge|false||
e203|hidden|203|bridge|false||
e204|malformed|204|bridge|false||
e205|unreadable6|205|bridge|false||
e206|emptytcp|206|bridge|false||
e207|healthy|207|bridge|false||
e208|noudp|208|bridge|false||
e209|recycled|209|bridge|false||
EOF
printf '%s\n' "e202|9202" "e209|9209" >"$WORK/pids-now.txt"

# Big-endian /proc encoding: 10.88.0.7:83, fd00::5:8080 and 127.0.0.1:9000.
PROC_BE="$WORK/proc-be"
mkproc 301 1301 "$PROC_BE"
sock "$PROC_BE/301/net/tcp" "0A580007:0053" "$NOPEER4" 0A
sock "$PROC_BE/301/net/tcp" "7F000001:2328" "$NOPEER4" 0A
sock "$PROC_BE/301/net/tcp6" "FD000000000000000000000000000005:1F90" "$NOPEER6" 0A
echo "b301|bigend|301|bridge|false||" >"$WORK/inspect-be.txt"

# PID reuse / restart while the tables are read: an `awk` shim placed first
# on PATH replaces /proc/401/stat (start time 1000 -> 2000) when the script
# reads the socket tables, i.e. between the two start-time reads.
PROC_FLIP="$WORK/proc-flip"
mkproc 401 1401 "$PROC_FLIP"
sock "$PROC_FLIP/401/net/tcp" "$ANY4:0050" "$NOPEER4" 0A
stat_line 401 2000 >"$WORK/stat-2000"
echo "f401|reused|401|bridge|false||" >"$WORK/inspect-flip.txt"
FLIP_DIR="$WORK/flip"
mkdir -p "$FLIP_DIR"
cat >"$FLIP_DIR/awk" <<EOF
#!/bin/sh
cp "$WORK/stat-2000" "$PROC_FLIP/401/stat"
exec "\$REAL_AWK" "\$@"
EOF
chmod +x "$FLIP_DIR/awk"

# Fake podman. FAKE_INSPECT selects the fixture, FAKE_PS_EXTRA adds `ps`
# rows that `inspect` does not know (containers that stopped in between),
# FAKE_REMOTE fakes a remote service, FAKE_FAIL names a subcommand that fails,
# FAKE_HANG one that never answers, FAKE_CUT truncates the last inspect row, $WORK/pids-now.txt overrides PIDs for
# the PID re-check.
cat >"$WORK/podman" <<'EOF'
#!/usr/bin/env bash
[[ $1 == "${FAKE_HANG:-}" ]] && exec sleep 60
[[ $1 == "${FAKE_FAIL:-}" ]] && { echo "Error: stub failure" >&2; exit 125; }
case "$1" in
    info) echo "${FAKE_REMOTE:-false}" ;;
    ps)
        cut -d'|' -f1,2 "$FAKE_INSPECT"
        [[ -z ${FAKE_PS_EXTRA:-} ]] || printf '%s\n' "$FAKE_PS_EXTRA" ;;
    container)
        [[ $2 == inspect ]] || exit 125
        fmt=$4
        shift 4   # drop: container inspect --format TEMPLATE
        rc=0
        for id in "$@"; do
            line=$(grep "^$id|" "$FAKE_INSPECT") || { echo "Error: no such container $id" >&2; rc=125; continue; }
            if [[ $fmt == '{{.State.Pid}}' ]]; then
                now=$(grep "^$id|" "$FAKE_PIDS_NOW" 2>/dev/null | cut -d'|' -f2)
                echo "${now:-$(cut -d'|' -f3 <<<"$line")}"
            elif [[ $fmt == '{{.ID}}|{{.State.Pid}}|eol' ]]; then
                now=$(grep "^$id|" "$FAKE_PIDS_NOW" 2>/dev/null | cut -d'|' -f2)
                echo "$id|${now:-$(cut -d'|' -f3 <<<"$line")}|eol"
            elif [[ -n ${FAKE_CUT:-} && $id == "${!#}" ]]; then
                printf '%s' "${line%%|bridge*}"   # ID, name and a (cut off) PID
            else
                echo "$line|eol"
            fi
        done
        exit "$rc" ;;
    pod) echo "$FAKE_POD_ID|mypod" ;;
    *) exit 125 ;;
esac
EOF
chmod +x "$WORK/podman"

# `sort` shims: one always fails, one fails only for `sort -u`.
mkdir -p "$WORK/badsort" "$WORK/badsort-u"
printf '#!/bin/sh\nexit 2\n' >"$WORK/badsort/sort"
# shellcheck disable=SC2016  # the shim expands these, not this script
printf '#!/bin/sh\n[ "$1" = -u ] && exit 2\nexec %s "$@"\n' "$(command -v sort)" >"$WORK/badsort-u/sort"
chmod +x "$WORK/badsort/sort" "$WORK/badsort-u/sort"

# ── Assertions ────────────────────────────────────────────────

OUT=""
RC=0
run() {
    OUT=$(PODMAN="$WORK/podman" PODMAN_AUDIT_PROC="${TEST_PROC:-$PROC}" COLUMNS="${TEST_COLUMNS:-200}" \
        FAKE_INSPECT="${TEST_INSPECT:-$WORK/inspect.txt}" FAKE_PIDS_NOW="$WORK/pids-now.txt" \
        FAKE_POD_ID="$POD_ID" FAKE_REMOTE="${FAKE_REMOTE:-}" FAKE_PS_EXTRA="${FAKE_PS_EXTRA:-}" \
        FAKE_FAIL="${FAKE_FAIL:-}" FAKE_HANG="${FAKE_HANG:-}" FAKE_CUT="${FAKE_CUT:-}" \
        REAL_AWK="$AWK_DIR/awk" PATH="${TEST_PATH_PREFIX:-}$AWK_DIR:$PATH" timeout 30 "$SCRIPT" "$@" 2>&1)
    RC=$?
}

# expect_line REGEX DESCRIPTION — some output line must match the ERE.
expect_line() {
    if grep -Eq -- "$1" <<<"$OUT"; then pass; else fail "$2 (no line matching: $1)"; fi
}
expect_no_line() {
    if grep -Eq -- "$1" <<<"$OUT"; then fail "$2 (unexpected line matching: $1)"; else pass; fi
}
expect_rc() {
    if [[ $RC == "$1" ]]; then pass; else fail "$2 (exit code $RC, expected $1)"; fi
}

run_suite() {
    run --no-color
    expect_rc 4 "full run: a container that could not be audited is not a clean run"
    expect_line '^\[D\] dual +bridge +0\.0\.0\.0:80->8080 \[::\]:80->8080$' "explicit dual-stack"
    expect_line '^\[D\] v6wild +pasta +\[::\]:4533->4533$' "[::] alone counts as dual-stack"
    expect_line '^\[6\] v6only +bridge +\[fd00::5\]:8080$' "specific IPv6 address decoded"
    expect_line '^\[4\] v4only +bridge +0\.0\.0\.0:22$' "IPv4 wildcard"
    expect_line '^\[L\] loopback +bridge +127\.0\.0\.1:9000 \[::1\]:9001$' "loopback-only is not IPv6 capable"
    expect_line '^\[4\] specificv4 +bridge +10\.88\.0\.7:83$' "specific IPv4 bind is a listener"
    expect_line '^\[D\] dns +bridge +0\.0\.0\.0:53/udp->53 \[::\]:53/udp->53$' "UDP listeners, connected UDP ignored"
    expect_line '^\[!\] denied ' "unreadable /proc reported as denied"
    expect_line '^\[✗\] idle +bridge +No listeners$' "established connection is not a listener"
    expect_line '^\[4\] pod-app +pod:mypod +0\.0\.0\.0:90->9090$' "pod member audited once"
    expect_line '^\[=\] pod-sidecar +pod:mypod +\(shares network with pod-app\)$' "pod member deduplicated"
    expect_no_line 'infra' "pod infra container hidden"
    expect_line '^\[H\] hostnet +host ' "host network"
    expect_line '^\[4\] mapped +bridge +\[::ffff:10\.0\.0\.5\]:7000$' "IPv4-mapped address"
    expect_line '^\[=\] a-joiner +container:dual +\(shares network with dual\)$' "network owner preferred over joiner"
    expect_line '^Dual-Stack: +3$' "dual count"
    expect_line '^IPv6-Only: +1$' "v6 count"
    expect_line '^IPv4-Only: +5$' "v4 count"
    expect_line '^Loopback-Only: +1$' "loopback count"
    expect_line '^No Listeners: +1$' "none count"
    expect_line '^Access Denied: +1$' "denied count"
    expect_line '^Host Network: +1 ' "host count"
    expect_line '^Shared Netns: +2 ' "shared count"
    expect_line '^IPv6 Capable: +44% \(4 of 9 ' "IPv6 percentage over reachable containers"
    expect_no_line $'\033' "--no-color output has no escape codes"

    run --summary --no-color v6only
    expect_rc 0 "summary with a name"
    expect_no_line '^\[' "summary mode prints no table"
    expect_line '^IPv6-Only: +1$' "summary respects the name filter"
    expect_line '^Dual-Stack: +0$' "summary only counts the filtered container"

    run v6only --summary --no-color
    expect_line '^IPv6-Only: +1$' "options may follow names"

    run --no-color pod-sidecar
    expect_line '^\[4\] pod-sidecar +pod:mypod +0\.0\.0\.0:90->9090$' "a filtered pod member is audited itself"

    run --no-color 'v6.*'
    expect_rc 1 "regex characters are not wildcards"
    expect_line 'no running container named v6\.\*' "missing container reported"

    run --no-color nope dual
    expect_rc 1 "missing name gives exit 1"
    expect_line '^\[D\] dual ' "found names still audited"

    # Indent is 4 + 11 (pod-sidecar) + 1 + 14 (container:dual) + 1 = 31, so
    # COLUMNS=61 leaves the 30-column minimum: two 12-char labels per line.
    TEST_COLUMNS=61 run --no-color
    expect_line '^\[4\] many +bridge +0\.0\.0\.0:3000 0\.0\.0\.0:3001$' "first wrapped line"
    expect_line '^ {31}0\.0\.0\.0:3002 0\.0\.0\.0:3003$' "continuation line aligned under listeners"

    run --color v4only
    expect_line $'\033\\[1;94m\\[4\\]' "--color forces colors"

    # ── Races, unreadable and malformed tables ──
    TEST_INSPECT="$WORK/inspect-edge.txt" FAKE_PS_EXTRA="e299|vanished" run --no-color
    expect_rc 3 "incomplete audit exits 3"
    expect_line 'container vanished stopped before it could be inspected' "ps/inspect race reported on stderr"
    expect_line '^\[\?\] stopped +bridge +\(stopped before it could be audited\)$' "PID 0 row is reported, not dropped"
    expect_line '^\[\?\] restarted +bridge +\(stopped or restarted during the audit - re-run\)$' "vanished /proc/PID with new PID is a restart, not denied"
    expect_line '^\[!\] hidden +bridge +Access denied' "invisible /proc/PID with unchanged PID is denied (hidepid)"
    expect_line '^\[\?\] malformed +bridge +\(could not read every socket table' "non-hex address is not silently skipped"
    expect_line '^\[\?\] unreadable6 +bridge +\(could not read every socket table' "unreadable tcp6 is not treated as IPv6 disabled"
    expect_line '^\[\?\] emptytcp +bridge +\(could not read every socket table' "empty table is a failed read"
    expect_line '^\[\?\] noudp +bridge +\(could not read every socket table' "missing IPv4 table is a failed read"
    expect_line '^\[4\] healthy +bridge +0\.0\.0\.0:22$' "healthy container still audited"
    expect_line '^Incomplete: +8 ' "incomplete count includes the vanished container"
    expect_line '^Access Denied: +1$' "hidepid counted as denied"

    TEST_INSPECT="$WORK/inspect-edge.txt" run --no-color healthy
    expect_rc 0 "only incomplete containers change the exit code"

    TEST_INSPECT="$WORK/inspect-edge.txt" run --no-color nope stopped
    expect_rc 1 "missing name (1) takes precedence over incomplete (3)"

    TEST_INSPECT="$WORK/inspect-edge.txt" run --no-color recycled
    expect_rc 3 "PID reused before the audit started"
    expect_line '^\[\?\] recycled +bridge +\(stopped or restarted' "recycled PID flagged"
    expect_no_line ':9999' "another process's sockets are never shown"

    # The last row of the inspect output is cut off after the PID.
    FAKE_CUT=1 TEST_INSPECT="$WORK/inspect-edge.txt" run --no-color
    expect_rc 3 "truncated inspect row"
    expect_line 'container recycled stopped before' "truncated row reported, not parsed"

    # Control: unchanged start time is a normal audit.
    stat_line 401 1000 >"$PROC_FLIP/401/stat"
    TEST_PROC="$PROC_FLIP" TEST_INSPECT="$WORK/inspect-flip.txt" run --no-color
    expect_line '^\[4\] reused +bridge +0\.0\.0\.0:80$' "stable start time audits normally"
    # stat says 1000 at gather time; the awk shim changes it to 2000.
    TEST_PATH_PREFIX="$FLIP_DIR:" TEST_PROC="$PROC_FLIP" TEST_INSPECT="$WORK/inspect-flip.txt" run --no-color
    expect_rc 3 "restart detected by start time"
    expect_line '^\[\?\] reused +bridge +\(stopped or restarted during the audit - re-run\)$' "PID reuse not audited as the container"

    # ── Byte order ──
    PODMAN_AUDIT_BYTE_ORDER=big TEST_PROC="$PROC_BE" TEST_INSPECT="$WORK/inspect-be.txt" run --no-color
    expect_rc 0 "big-endian run"
    expect_line '^\[D\] bigend +bridge +10\.88\.0\.7:83 \[fd00::5\]:8080 127\.0\.0\.1:9000$' "big-endian addresses decoded"
    PODMAN_AUDIT_BYTE_ORDER=middle run --no-color
    expect_rc 1 "invalid PODMAN_AUDIT_BYTE_ORDER rejected"

    # ── Environment ──
    FAKE_REMOTE=true run --no-color
    expect_rc 1 "remote podman refused"
    expect_line 'remote service' "remote podman explained"

    FAKE_FAIL=info run --no-color
    expect_rc 1 "podman info failure stops the audit (local or remote is unknown)"
    FAKE_FAIL="ps" run --no-color
    expect_rc 1 "podman ps failure"
    for cmd in info ps container; do
        FAKE_HANG=$cmd PODMAN_AUDIT_TIMEOUT=1 run --no-color
        expect_rc 1 "hung podman $cmd times out"
        expect_line 'did not answer within 1s' "hung podman $cmd explained"
    done
    PODMAN_AUDIT_TIMEOUT=0 run --no-color
    expect_rc 1 "timeout 0 rejected"

    # sort failing (full /tmp, OOM kill) must not look like an empty result.
    TEST_PATH_PREFIX="$WORK/badsort:" run --no-color
    expect_rc 1 "failed sort of the container list"
    expect_no_line '=== Summary' "no empty report"
    TEST_PATH_PREFIX="$WORK/badsort-u:" run --no-color v4only
    expect_rc 3 "failed sort of the sockets"
    expect_no_line 'No listeners' "failed sort is not 'no listeners'"

    TEST_PROC="$WORK/no-such-proc" run --no-color
    expect_rc 1 "missing PODMAN_AUDIT_PROC is an error, not all-denied"

    TEST_COLUMNS="x[\$(touch $WORK/pwned)]" run --no-color v4only
    expect_rc 0 "non-numeric COLUMNS ignored"
    if [[ -e $WORK/pwned ]]; then fail "COLUMNS was evaluated as arithmetic"; rm -f "$WORK/pwned"; else pass; fi
    TEST_COLUMNS=08 run --no-color v4only
    expect_rc 0 "zero-padded COLUMNS does not crash (octal)"

    # ── Output ──
    if [[ -w /dev/full ]]; then
        PODMAN="$WORK/podman" PODMAN_AUDIT_PROC="$PROC" FAKE_INSPECT="$WORK/inspect.txt" FAKE_POD_ID="$POD_ID" \
            PATH="$AWK_DIR:$PATH" "$SCRIPT" --no-color >/dev/full 2>/dev/null
        RC=$?
        expect_rc 1 "failed stdout write is an error"
    fi

    run --bogus
    expect_rc 2 "unknown option"
    run --help
    expect_rc 0 "--help"
    expect_line '^Usage: podman-network-audit' "--help prints usage"
}

# ── Run once per awk implementation ───────────────────────────

ran_any=false
for impl in mawk gawk "busybox awk"; do
    bin=${impl%% *}
    command -v "$bin" >/dev/null 2>&1 || continue
    AWK_DIR="$WORK/awk-$bin"
    mkdir -p "$AWK_DIR"
    if [[ $impl == "busybox awk" ]]; then
        printf '#!/bin/sh\nexec busybox awk "$@"\n' >"$AWK_DIR/awk"
        chmod +x "$AWK_DIR/awk"
    else
        ln -s "$(command -v "$bin")" "$AWK_DIR/awk"
    fi
    echo "== awk: $impl"
    before=$failures
    run_suite
    ((failures == before)) && echo "  ok"
    ran_any=true
done
$ran_any || { echo "no awk implementation found" >&2; exit 1; }

echo
echo "$passes passed, $failures failed"
((failures == 0))
