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

family=${STUNNEL_TEST_FAMILY:-4}
addr_flags=()
case "$family" in
    4)
        address=192.0.2.1
        peer=192.0.2.2
        lan=192.0.2.0/24
        renumbered_address=198.51.100.1
        renumbered_lan=198.51.100.0/24
        backend=127.0.0.2
        width=32
        mask=24
        foreign_address=198.51.100.5
        foreign_lan=203.0.113.0/24
        foreign_route_fields='proto static'
        record_name=route-state
        ;;
    6)
        address=2001:db8:1::1
        peer=2001:db8:1::2
        lan=2001:db8:1::/64
        renumbered_address=2001:db8:2::1
        renumbered_lan=2001:db8:2::/64
        backend=fdd7:2a9b:693d::53
        width=128
        mask=64
        foreign_address=2001:db8:2::5
        foreign_lan=2001:db8:3::/64
        foreign_route_fields='dev lo proto static metric 1024 pref medium'
        record_name=route-state6
        addr_flags=(nodad)
        ;;
    *) printf 'Unsupported test address family: %s\n' "$family" >&2; exit 1 ;;
esac

image=${STUNNEL_TEST_IMAGE:-pi-hole-crypt-stunnel:local}
fixture=$(mktemp -d)
sandbox=pi-hole-stunnel-test-$$
primary=$sandbox-primary
other=$sandbox-other
certdir=$fixture/certs/cfg/live/dot-test.example.test
state=$fixture/state
record=$state/$record_name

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
        -e STUNNEL_TRANSPARENCY=enabled -e STUNNEL_ADDRESS_FAMILY="$family" -e STUNNEL_LAN_INTERFACE=lan0 \
        -e DOMAIN=dot-test.example.test "$image" "$@" >/dev/null
}

await_listener() {
    local endpoint="$1:853"
    if [[ $family = 6 ]]; then endpoint="[$1]:853"; fi
    for _ in $(seq 1 15); do
        if net ss -lnHt 'sport = :853' | grep -Fq "$endpoint"; then return 0; fi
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
    [[ -z $(net ip "-$family" rule show pref 5000) ]]
    [[ -z $(net ip "-$family" route show table 100 2>/dev/null || true) ]]
    [[ ! -e $record ]]
    if [[ $family = 6 ]]; then
        [[ -z $(net ip -o -6 addr show to "$backend/$width") ]]
    fi
}

net ip link add lan0 type veth peer name peer0
net ip link set lan0 up
net ip link set peer0 up
net ip "-$family" addr add "$address/$mask" dev lan0 "${addr_flags[@]}"

printf 'IPv%s: reject an existing reference to an empty routing table\n' "$family"
net ip "-$family" rule add pref 4900 from "$address/$width" lookup 100
launch "$other"
expect_exit "$other" failure
docker logs "$other" 2>&1 | grep -F 'routing table 100 is referenced by another rule'
net ip "-$family" route get "$peer" from "$address" ipproto tcp sport 41000 dport 443 |
    grep -F 'dev lan0'
expect_clean
net ip "-$family" rule del pref 4900 from "$address/$width" lookup 100
docker rm "$other" >/dev/null

if [[ $family = 6 ]]; then
    printf 'Reject a foreign IPv6 backend address and leave it in place\n'
    net ip -6 addr add "$backend/$width" dev peer0 nodad
    launch "$other"
    expect_exit "$other" failure
    docker logs "$other" 2>&1 | grep -F "IPv6 backend address $backend is occupied"
    net ip -o -6 addr show dev peer0 to "$backend/$width" | grep -F "$backend/$width"
    net ip -6 addr del "$backend/$width" dev peer0
    expect_clean
    docker rm "$other" >/dev/null
fi

printf 'Keep the running listener and routes on a duplicate start\n'
launch "$primary"
await_listener "$address"
launch "$other"
expect_exit "$other" failure
docker logs "$other" 2>&1 | grep -F 'another stunnel process holds the host routing lock'
net ip "-$family" rule show pref 5000 | grep -F "to $lan"
net ip "-$family" route show table 100 | grep -F "local $lan dev lo"
docker rm "$other" >/dev/null

printf 'Recover after a forced stop with only one owned object left\n'
docker kill "$primary" >/dev/null
[[ -s $record ]]
net ip "-$family" rule del pref 5000 from "$backend/$width" to "$lan" iif lo ipproto tcp sport 53 lookup 100 protocol 242
if [[ $family = 6 ]]; then
    net ip -6 route del local "$lan" dev lo table 100 proto 242
    net ip -o -6 addr show dev lo to "$backend/$width" | grep -F "$backend/$width"
fi
docker start "$primary" >/dev/null
await_listener "$address"
net ip "-$family" rule show pref 5000 | grep -F "to $lan"

printf 'Clean up after a crash and preserve foreign entries\n'
docker kill "$primary" >/dev/null
net ip "-$family" rule add pref 5000 from "$foreign_address/$width" lookup main protocol static
net ip "-$family" route add blackhole "$foreign_lan" table 100 proto static
launch "$other" cleanup
expect_exit "$other" success
remaining_rule=$(net ip "-$family" rule show pref 5000 | awk '{$1=$1; print}')
remaining_route=$(net ip "-$family" route show table 100 | awk '{$1=$1; print}')
printf '%s\n' "$remaining_rule" "$remaining_route"
[[ $remaining_rule = "5000: from $foreign_address lookup main proto static" ]]
[[ $remaining_route = "blackhole $foreign_lan $foreign_route_fields" ]]
[[ ! -e $record ]]
if [[ $family = 6 ]]; then
    [[ -z $(net ip -o -6 addr show to "$backend/$width") ]]
fi
net ip "-$family" rule del pref 5000 from "$foreign_address/$width" lookup main protocol static
net ip "-$family" route del blackhole "$foreign_lan" table 100 proto static
docker rm "$other" >/dev/null

printf 'Rebind after the LAN address and subnet change\n'
docker start "$primary" >/dev/null
await_listener "$address"
if [[ $family = 4 ]]; then
    net ip -4 addr del "$address/$mask" dev lan0
fi
net ip "-$family" addr add "$renumbered_address/$mask" dev lan0 "${addr_flags[@]}"
expect_exit "$primary" failure
expect_clean
if [[ $family = 6 ]]; then
    net ip -6 addr del "$address/$mask" dev lan0
fi
docker start "$primary" >/dev/null
await_listener "$renumbered_address"
net ip "-$family" rule show pref 5000 | grep -F "to $renumbered_lan"
docker kill "$primary" >/dev/null
net ip "-$family" addr del "$renumbered_address/$mask" dev lan0
launch "$other" cleanup
expect_exit "$other" success
expect_clean
docker rm "$other" >/dev/null

printf 'Discard previous-boot records and preserve unrecorded objects\n'
printf '1 00000000-0000-0000-0000-000000000000 %s %s\n' "$address" "$lan" > "$record"
net ip "-$family" route add local "$lan" dev lo table 100 proto 242
if [[ $family = 6 ]]; then
    net ip -6 addr add "$backend/$width" dev lo nodad noprefixroute
fi
launch "$other" cleanup
expect_exit "$other" success
net ip "-$family" route show table 100 | grep -F "local $lan dev lo"
if [[ $family = 6 ]]; then
    net ip -o -6 addr show dev lo to "$backend/$width" | grep -F "$backend/$width"
fi
[[ ! -e $record ]]
printf 'All isolated IPv%s stunnel lifecycle checks passed.\n' "$family"
