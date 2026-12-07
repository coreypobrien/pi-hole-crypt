#!/bin/sh
# Sourced by the stunnel entrypoint. All route changes require the host lock.
route_address=127.0.0.2
route_priority=5000
route_table=100
route_protocol=242
route_record=/state/route-state

lock_routes() {
    exec 9>>/state/network.lock
    flock -n 9 || { fail 'another stunnel process holds the host routing lock'; return 1; }
    boot_id=$(cat /proc/sys/kernel/random/boot_id) || return 1
    [ -n "$boot_id" ]
}

valid_binding() {
    awk -v address="$1" -v subnet="$2" '
        function ipv4(value, octets, i) {
            if (split(value, octets, /[.]/) != 4) return 0
            for (i = 1; i <= 4; i++)
                if (octets[i] !~ /^[0-9]+$/ || octets[i] > 255) return 0
            return 1
        }
        BEGIN {
            exit !(split(subnet, prefix, "/") == 2 && ipv4(address) &&
                ipv4(prefix[1]) && prefix[2] ~ /^[0-9]+$/ &&
                prefix[2] >= 1 && prefix[2] <= 32)
        }'
}

lan_binding() {
    address=$(ip -o -4 addr show dev "$STUNNEL_LAN_INTERFACE" scope global primary |
        awk '{ split($4, address, "/"); print address[1] }')
    subnet=$(ip -4 route show dev "$STUNNEL_LAN_INTERFACE" scope link |
        awk -v source="$address" '{ for (i=2; i<NF; i++) if ($i == "src" && $(i+1) == source) print $1 }')
    valid_binding "$address" "$subnet" || return 1
    printf '%s %s\n' "$address" "$subnet"
}

set_route_prefix() {
    route_subnet=$1
    expected_route="local $route_subnet dev lo proto $route_protocol scope host"
    expected_rule="$route_priority: from $route_address to $route_subnet iif lo ipproto tcp sport 53 lookup $route_table proto $route_protocol"
}

read_routes() {
    if routes=$(ip -details -4 route show table "$route_table" 2>&1); then
        routes=$(printf '%s\n' "$routes" | awk '{$1=$1; print}')
    else
        case "$routes" in
            *'FIB table does not exist'*) routes= ;;
            *) fail "$routes"; return 1 ;;
        esac
    fi
    rules=$(ip -details -4 rule show pref "$route_priority") || return 1
    rules=$(printf '%s\n' "$rules" | awk '{$1=$1; print}')
}

check_slots() {
    read_routes || return 1
    references=$(ip -details -4 rule show table "$route_table") || return 1
    references=$(printf '%s\n' "$references" | awk '{$1=$1; print}')
    vrfs=$(ip -details -o link show type vrf) || return 1
    if printf '%s\n' "$vrfs" | grep -Eq "vrf table $route_table([[:space:]]|$)"; then
        fail "routing table $route_table belongs to a VRF"
        return 1
    fi
    [ -z "$references" ] || [ "$references" = "$2" ] ||
        { fail "routing table $route_table is referenced by another rule: $references"; return 1; }
    [ -z "$rules" ] || [ "$rules" = "$2" ] ||
        { fail "routing priority $route_priority is occupied: $rules"; return 1; }
    [ -z "$routes" ] || [ "$routes" = "$1" ] ||
        { fail "routing table $route_table is occupied: $routes"; return 1; }
}

change_route() {
    ip -4 route "$1" local "$route_subnet" dev lo table "$route_table" proto "$route_protocol"
}

change_rule() {
    ip -4 rule "$1" priority "$route_priority" from "$route_address/32" to "$route_subnet" \
        iif lo ipproto tcp sport 53 lookup "$route_table" protocol "$route_protocol"
}

reconcile_routes() {
    [ "$(cat /proc/sys/net/ipv4/conf/all/rp_filter)" = 0 ] &&
        [ "$(cat /proc/sys/net/ipv4/conf/lo/rp_filter)" = 0 ] ||
        { fail 'transparent mode requires rp_filter=0 on all and lo'; return 1; }
    check_slots "$expected_route" "$expected_rule" || return 1
    if [ -z "$routes" ]; then
        change_route add || return 1
    fi
    if [ -z "$rules" ]; then
        change_rule add || return 1
    fi
    check_slots "$expected_route" "$expected_rule" || return 1
    [ "$routes" = "$expected_route" ] && [ "$rules" = "$expected_rule" ] ||
        fail 'transparent route verification failed'
}

apply_routes() {
    set_route_prefix "$2"
    # With no record, even an identical pre-existing object is unowned.
    check_slots '' '' || return 1
    # The record must be in place before either kernel write. A previous boot's
    # record is ignored because the kernel does not retain these objects.
    printf '1 %s %s %s\n' "$boot_id" "$1" "$2" > "$route_record.tmp" || return 1
    mv -f "$route_record.tmp" "$route_record" || return 1
    reconcile_routes
}

cleanup_routes() {
    if [ ! -e "$route_record" ]; then return 0; fi
    if [ "$(wc -l < "$route_record")" -ne 1 ] ||
        ! IFS=' ' read -r version recorded_boot recorded_address recorded_subnet extra < "$route_record" ||
        [ "$version" != 1 ] || [ -z "$recorded_boot" ] || [ -n "$extra" ] ||
        ! valid_binding "$recorded_address" "$recorded_subnet"; then
        fail "invalid routing record at $route_record"
        return 1
    fi
    if [ "$recorded_boot" != "$boot_id" ]; then
        rm -f "$route_record"
        return
    fi

    set_route_prefix "$recorded_subnet"
    read_routes || return 1
    # Other owners can add entries to this priority or table. Match ours
    # individually, and keep the record until both objects are verified absent.
    matches=$(printf '%s\n' "$rules" |
        awk -v expected="$expected_rule" '$0 == expected { count++ } END { print count+0 }')
    while [ "$matches" -gt 0 ]; do
        change_rule del || return 1
        matches=$((matches - 1))
    done
    if printf '%s\n' "$routes" | grep -Fxq "$expected_route"; then
        change_route del || return 1
    fi
    read_routes || return 1
    if printf '%s\n' "$rules" | grep -Fxq "$expected_rule" ||
        printf '%s\n' "$routes" | grep -Fxq "$expected_route"; then
        fail 'owned routing entries are still present after cleanup'
        return 1
    fi
    rm -f "$route_record"
}
