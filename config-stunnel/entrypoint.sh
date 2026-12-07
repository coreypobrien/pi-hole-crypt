#!/bin/sh
set -eu
export LC_ALL=C
umask 077

mode=${STUNNEL_TRANSPARENCY:-disabled}
family=${STUNNEL_ADDRESS_FAMILY:-4}
action=${1:-serve}
listen=0.0.0.0
backend=127.0.0.1
child=

fail() {
    printf 'stunnel: %s\n' "$*" >&2
    return 1
}

shutdown() {
    status=$?
    trap - EXIT
    trap '' TERM INT
    if [ -n "$child" ]; then
        kill -TERM "$child" 2>/dev/null || true
    fi
    if [ "$mode" = enabled ] && ! cleanup_routes; then
        printf 'stunnel: routing cleanup failed; record retained for recovery\n' >&2
        status=1
    fi
    if [ -n "$child" ]; then
        wait "$child" || true
    fi
    exit "$status"
}

case "$family:$mode:$action" in
    4:disabled:serve) directive=none ;;
    [46]:enabled:serve|[46]:enabled:cleanup)
        directive=source
        # shellcheck source=config-stunnel/routes.sh
        . /usr/local/lib/pi-hole-stunnel/routes.sh
        backend=$route_address
        lock_routes
        cleanup_routes
        if [ "$action" = cleanup ]; then exit 0; fi
        ;;
    *) fail "invalid stunnel family, mode or action: IPv$family $mode $action"; exit 1 ;;
esac
trap shutdown EXIT
trap 'exit 0' TERM INT

: "${DOMAIN:?Set the certificate hostname in DOMAIN}"
case "$DOMAIN" in
    *[!a-zA-Z0-9.-]*) fail 'DOMAIN must be a DNS hostname'; exit 1 ;;
esac
cert="/certs/cfg/live/$DOMAIN/fullchain.pem"
key="/certs/cfg/live/$DOMAIN/privkey.pem"
config=/run/pihole-dot.conf

certificate_digest() {
    sha256sum "$cert" "$key"
}
digest=$(certificate_digest)

if [ "$mode" = enabled ]; then
    : "${STUNNEL_LAN_INTERFACE:?Set STUNNEL_LAN_INTERFACE for transparent mode}"
    binding=
    for _ in $(seq 1 30); do
        if binding=$(lan_binding); then break; fi
        sleep 2
    done
    [ -n "$binding" ] || { fail "no unambiguous IPv$family LAN address and route found on $STUNNEL_LAN_INTERFACE"; exit 1; }
    listen=${binding%% *}
    apply_routes "$listen" "${binding#* }"
fi

{
    cat /etc/stunnel/pihole-dot.template.conf
    printf 'accept = %s:853\nconnect = %s:53\ntransparent = %s\ncert = %s\nkey = %s\n' \
        "$listen" "$backend" "$directive" "$cert" "$key"
} > "$config"

/usr/bin/stunnel "$config" 9>&- &
child=$!
while kill -0 "$child" 2>/dev/null; do
    sleep 10 &
    wait $!
    if ! kill -0 "$child" 2>/dev/null; then break; fi
    if [ "$mode" = enabled ]; then
        if ! current_binding=$(lan_binding) || [ "$current_binding" != "$binding" ]; then
            fail "LAN address or subnet changed on $STUNNEL_LAN_INTERFACE; restarting stunnel"
            exit 1
        fi
        reconcile_routes
    fi
    if latest=$(certificate_digest) && [ "$latest" != "$digest" ]; then
        # Certbot replaces two symlinks. Wait for a matching pair before reloading.
        if cert_key=$(openssl x509 -in "$cert" -noout -pubkey) &&
            private_key=$(openssl pkey -in "$key" -pubout) &&
            [ "$cert_key" = "$private_key" ]; then
            kill -HUP "$child"
            digest=$latest
        fi
    fi
done
wait "$child"
