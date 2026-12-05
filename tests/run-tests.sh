#!/usr/bin/env bash
#
# Offline tests for podman-network-audit.
#
# Builds a fake procfs tree and a fake `podman` executable, then runs the
# script against them once per available awk implementation (mawk, gawk,
# busybox awk), so IPv6, UDP, pods and access-denied cases are covered
# without needing real containers or an IPv6-enabled kernel.
#
# Usage: tests/run-tests.sh

set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SCRIPT="$ROOT/podman-network-audit"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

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

# mkproc PID NETNS — create /proc/PID with empty socket tables and a netns link.
mkproc() {
    local dir="$PROC/$1/net"
    mkdir -p "$dir" "$PROC/$1/ns"
    for f in tcp tcp6 udp udp6; do echo "$TCP_HEADER" >"$dir/$f"; done
    ln -s "net:[$2]" "$PROC/$1/ns/net"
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
# 113 host network
mkproc 113 1013
# 114 mapped: IPv4 address bound through an AF_INET6 socket
mkproc 114 1014
sock "$PROC/114/net/tcp6" "$MAPPED:1B58" "$NOPEER6" 0A
# 115 joiner: --network container:<dual>, sorts before "dual"
mkdir -p "$PROC/115"
ln -s "$PROC/101/net" "$PROC/115/net" && ln -s "$PROC/101/ns" "$PROC/115/ns"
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

cat >"$WORK/podman" <<EOF
#!/usr/bin/env bash
case "\$1" in
    ps) cut -d'|' -f1 "$WORK/inspect.txt" ;;
    inspect)
        shift 3   # drop: inspect --format TEMPLATE
        for id in "\$@"; do grep "^\$id|" "$WORK/inspect.txt"; done ;;
    pod) echo "$POD_ID|mypod" ;;
    *) exit 125 ;;
esac
EOF
chmod +x "$WORK/podman"

# ── Assertions ────────────────────────────────────────────────

OUT=""
RC=0
run() {
    OUT=$(PODMAN="$WORK/podman" PODMAN_AUDIT_PROC="$PROC" COLUMNS="${TEST_COLUMNS:-200}" \
        PATH="$AWK_DIR:$PATH" "$SCRIPT" "$@" 2>&1)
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
    expect_rc 0 "full run"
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
