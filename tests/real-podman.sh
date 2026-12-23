#!/usr/bin/env bash
#
# podman-network-audit against a real Podman. The other tests use a fake podman,
# so they cannot notice that a new Podman release changed its output.
#
#   tests/real-podman.sh          (IMAGE=... to use another busybox image)
#
# Creates its own containers and pod, named rp<pid>-*, and removes them again.
# shellcheck disable=SC2046  # word splitting of container IDs is wanted

set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IMAGE="${IMAGE:-quay.io/libpod/busybox:latest}"
PODMAN_MAJOR="$(podman version --format '{{.Client.Version}}' | cut -d. -f1)"
P="rp$$"        # prefix of everything created here
FAIL=0

cleanup() {
    podman rm -f -t 0 $(podman ps -aq --filter "name=^$P-") >/dev/null 2>&1
    podman pod rm -f -t 0 "$P-pod" >/dev/null 2>&1
}
trap cleanup EXIT

# check DESCRIPTION COMMAND... - run COMMAND and report whether it succeeded.
check() {
    local desc="$1"; shift
    if "$@"; then echo "  ok   $desc"; else echo "  FAIL $desc"; FAIL=1; fi
}
has() { grep -qE -- "$1" <<< "$OUT"; }          # regex in the tool's output
setup() { "$@" >/dev/null || { echo "setup failed: $*"; exit 1; }; }

run() { OUT="$("$HERE/../podman-network-audit" --no-color "$@" 2>&1)"; RC=$?; }

setup podman run -d --name "$P-web" --network bridge -p 127.0.0.1:18080:8080 "$IMAGE" httpd -f -p 0.0.0.0:8080
setup podman run -d --name "$P-local" --network bridge "$IMAGE" httpd -f -p 127.0.0.1:9000
setup podman run -d --name "$P-idle" --network bridge "$IMAGE" sleep 600
setup podman run -d --name "$P-host" --network host "$IMAGE" sleep 600
setup podman pod create --name "$P-pod" --network bridge
setup podman run -d --pod "$P-pod" --name "$P-app" "$IMAGE" httpd -f -p 0.0.0.0:7000
setup podman run -d --pod "$P-pod" --name "$P-side" "$IMAGE" sleep 600
sleep 2
echo "Podman $PODMAN_MAJOR, uid $(id -u)"

run "$P-web" "$P-local" "$P-idle" "$P-host" "$P-app" "$P-side"
check "exit 0" [ "$RC" -eq 0 ]
check "IPv4 listener with its published port" has "^\\[4\\] $P-web +bridge +0\\.0\\.0\\.0:8080->18080$"
check "loopback-only listener" has "^\\[L\\] $P-local +bridge +127\\.0\\.0\\.1:9000$"
check "no listeners" has "^\\[✗\\] $P-idle "
check "host network" has "^\\[H\\] $P-host +host "
check "pod member" has "^\\[4\\] $P-app +pod:$P-pod +0\\.0\\.0\\.0:7000$"
check "second pod member shares the network" has "^\\[=\\] $P-side +pod:$P-pod "
setup podman stop -t 0 "$P-idle"
run "$P-idle"
check "stopped container: exit 1" [ "$RC" -eq 1 ]

if [[ "$FAIL" -ne 0 ]]; then echo "--- last output"; echo "$OUT"; fi
exit "$FAIL"
