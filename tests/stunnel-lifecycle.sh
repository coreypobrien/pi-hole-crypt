#!/usr/bin/env bash
set -euo pipefail

if [[ $(uname -s) != Linux || $EUID != 0 ]]; then
    printf 'Run this test as root on a Linux Docker host.\n' >&2
    exit 1
fi

# nsenter requires a PID on this host. Ignore remote Docker contexts.
docker() {
    command docker --host unix:///var/run/docker.sock "$@"
}

image=${STUNNEL_TEST_IMAGE:-pi-hole-crypt-stunnel:local}
fixture=$(mktemp -d)
sandbox=pi-hole-stunnel-test-$$
primary=$sandbox-primary
other=$sandbox-other
certdir=$fixture/certs/cfg/live/dot-test.example.test
state=$fixture/state

cleanup() {
    rc=$?
    if [[ $rc != 0 ]]; then
        docker logs "$primary" 2>&1 || true
        docker logs "$other" 2>&1 || true
    fi
    docker rm -f "$other" "$primary" "$sandbox" >/dev/null 2>&1 || true
    rm -rf -- "$fixture"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

mkdir -p "$certdir" "$state"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -noenc -days 1 \
    -subj '/CN=dot-test.example.test' -keyout "$certdir/privkey.pem" \
    -out "$certdir/fullchain.pem" >/dev/null 2>&1
docker run -d --pull never --network none --name "$sandbox" \
    --entrypoint /bin/sh "$image" -c 'exec sleep 300' >/dev/null
sandbox_pid=$(docker inspect --format '{{.State.Pid}}' "$sandbox")
[[ $(docker inspect --format '{{.HostConfig.NetworkMode}}' "$sandbox") = none ]]
# Pin the namespace so a reused container PID cannot redirect a test command.
exec 8<"/proc/$sandbox_pid/ns/net"
namespace=/proc/$$/fd/8
[[ $(readlink "$namespace") != "$(readlink /proc/self/ns/net)" ]]

net() {
    nsenter --net="$namespace" -- "$@"
}

launch() {
    local name=$1
    shift
    docker run -d --pull never --network "container:$sandbox" --name "$name" \
        --read-only --tmpfs /run --cap-drop ALL --cap-add NET_ADMIN \
        --cap-add NET_BIND_SERVICE --cap-add DAC_READ_SEARCH \
        --security-opt no-new-privileges \
        --mount "type=bind,src=$state,dst=/state" \
        --mount "type=bind,src=$fixture/certs,dst=/certs,readonly" \
        -e STUNNEL_TRANSPARENCY=enabled -e STUNNEL_LAN_INTERFACE=lan0 \
        -e DOMAIN=dot-test.example.test "$image" "$@" >/dev/null
}

await_listener() {
    for _ in $(seq 1 15); do
        if net ss -lnHt 'sport = :853' | grep -Fq "$1:853"; then return 0; fi
        sleep 1
    done
    printf 'Stunnel did not listen on %s:853\n' "$1" >&2
    return 1
}

expect_exit() {
    local result
    result=$(timeout 20 docker wait "$1")
    if [[ $2 = success ]]; then
        [[ $result = 0 ]]
    else
        [[ $result != 0 ]]
    fi
}

expect_clean() {
    [[ -z $(net ip -4 rule show pref 5000) ]]
    [[ -z $(net ip -4 route show table 100 2>/dev/null || true) ]]
    [[ ! -e $state/route-state ]]
}

net ip link add lan0 type veth peer name peer0
net ip link set lan0 up
net ip link set peer0 up
net ip addr add 192.0.2.1/24 dev lan0

printf 'Reject an existing reference to an empty routing table\n'
net ip -4 rule add pref 4900 from 192.0.2.1/32 lookup 100
launch "$other"
expect_exit "$other" failure
docker logs "$other" 2>&1 | grep -F 'routing table 100 is referenced by another rule'
net ip -4 route get 192.0.2.2 from 192.0.2.1 ipproto tcp sport 41000 dport 443 |
    grep -F 'dev lan0'
expect_clean
net ip -4 rule del pref 4900 from 192.0.2.1/32 lookup 100
docker rm "$other" >/dev/null

printf 'Keep the running listener and routes on a duplicate start\n'
launch "$primary"
await_listener 192.0.2.1
launch "$other"
expect_exit "$other" failure
docker logs "$other" 2>&1 | grep -F 'another stunnel process holds the host routing lock'
net ip -4 rule show pref 5000 | grep -F 'to 192.0.2.0/24'
net ip -4 route show table 100 | grep -F 'local 192.0.2.0/24 dev lo'
docker rm "$other" >/dev/null

printf 'Recover after a forced stop with only one routing object left\n'
docker kill "$primary" >/dev/null
[[ -s $state/route-state ]]
net ip -4 rule del pref 5000 from 127.0.0.2/32 to 192.0.2.0/24 iif lo ipproto tcp sport 53 lookup 100 protocol 242
docker start "$primary" >/dev/null
await_listener 192.0.2.1
net ip -4 rule show pref 5000 | grep -F 'to 192.0.2.0/24'

printf 'Clean up after a crash and preserve foreign entries\n'
docker kill "$primary" >/dev/null
net ip -4 rule add pref 5000 from 198.51.100.5/32 lookup main protocol static
net ip -4 route add blackhole 203.0.113.0/24 table 100 proto static
launch "$other" cleanup
expect_exit "$other" success
remaining_rule=$(net ip -4 rule show pref 5000 | awk '{$1=$1; print}')
remaining_route=$(net ip -4 route show table 100 | awk '{$1=$1; print}')
printf '%s\n' "$remaining_rule" "$remaining_route"
[[ $remaining_rule = '5000: from 198.51.100.5 lookup main proto static' ]]
[[ $remaining_route = 'blackhole 203.0.113.0/24 proto static' ]]
[[ ! -e $state/route-state ]]
net ip -4 rule del pref 5000 from 198.51.100.5/32 lookup main protocol static
net ip -4 route del blackhole 203.0.113.0/24 table 100 proto static
docker rm "$other" >/dev/null

printf 'Rebind after the LAN address and subnet change\n'
docker start "$primary" >/dev/null
await_listener 192.0.2.1
net ip addr del 192.0.2.1/24 dev lan0
net ip addr add 198.51.100.1/24 dev lan0
expect_exit "$primary" failure
expect_clean
docker start "$primary" >/dev/null
await_listener 198.51.100.1
net ip -4 rule show pref 5000 | grep -F 'to 198.51.100.0/24'
docker kill "$primary" >/dev/null
net ip addr del 198.51.100.1/24 dev lan0
launch "$other" cleanup
expect_exit "$other" success
expect_clean
docker rm "$other" >/dev/null

printf 'Discard previous-boot records and preserve unrecorded routes\n'
printf '1 00000000-0000-0000-0000-000000000000 192.0.2.1 192.0.2.0/24\n' > "$state/route-state"
net ip -4 route add local 192.0.2.0/24 dev lo table 100 proto 242
launch "$other" cleanup
expect_exit "$other" success
net ip -4 route show table 100 | grep -F 'local 192.0.2.0/24 dev lo'
[[ ! -e $state/route-state ]]
printf 'All isolated stunnel lifecycle checks passed.\n'
