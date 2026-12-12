#!/usr/bin/env bash

set -eo pipefail

# Error if there isn't a secrets/webpassword file
[ ! -f secrets/webpassword ] && echo "Error: secrets/webpassword file not found!" && exit 1

# Read non-secrets from .settings. A one-off mode override takes precedence.
requested_transparency=${STUNNEL_TRANSPARENCY-}
requested_ipv6=${STUNNEL_IPV6-}
[ -f .settings ] && source .settings
mode=${requested_transparency:-${STUNNEL_TRANSPARENCY:-disabled}}
ipv6_mode=${requested_ipv6:-${STUNNEL_IPV6:-disabled}}
compose=(docker compose -f docker-compose.yml)
ipv6=( "${compose[@]}" --profile stunnel-ipv6 )
stack=( "${compose[@]}" )
route_volume=pi-hole-crypt-stunnel-routing
ipv6_volume=pi-hole-crypt-stunnel-routing6
# Select profiles from the requested mode even if Compose loads an .env file.
export COMPOSE_PROFILES=
case "$mode" in
  disabled) export STUNNEL_IPV4_ROUTE_CAP= STUNNEL_IPV4_STATE_TYPE= ;;
  enabled) export STUNNEL_IPV4_ROUTE_CAP=NET_ADMIN STUNNEL_IPV4_STATE_TYPE=volume ;;
  *) echo "Invalid STUNNEL_TRANSPARENCY value: $mode" >&2; exit 1 ;;
esac
case "$ipv6_mode" in
  disabled) ;;
  enabled) stack=( "${ipv6[@]}" ) ;;
  *) echo "Invalid STUNNEL_IPV6 value: $ipv6_mode" >&2; exit 1 ;;
esac
export STUNNEL_LAN_INTERFACE="${STUNNEL_LAN_INTERFACE:-wlan0}"

build_stunnel() {
  "${compose[@]}" build stunnel
}

prepare_stunnel() {
  if [ "$mode" = enabled ]; then
    docker volume create "$route_volume" >/dev/null
  elif docker volume inspect "$route_volume" >/dev/null 2>&1; then
    local running
    running=$("${compose[@]}" ps -q stunnel)
    if [ -n "$running" ] &&
       docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$running" |
         grep -qx 'STUNNEL_TRANSPARENCY=enabled'; then
      "${compose[@]}" stop stunnel
    fi
    STUNNEL_IPV4_ROUTE_CAP=NET_ADMIN STUNNEL_IPV4_STATE_TYPE=volume \
      "${compose[@]}" run -T --interactive=false --rm --no-deps --pull never stunnel cleanup
  fi
}

prepare_ipv6_stunnel() {
  if [ "$ipv6_mode" = enabled ]; then
    docker volume create "$ipv6_volume" >/dev/null
  elif docker volume inspect "$ipv6_volume" >/dev/null 2>&1; then
    if ! docker image inspect pi-hole-crypt-stunnel:local >/dev/null 2>&1; then
      build_stunnel
    fi
    "${ipv6[@]}" stop stunnel-ipv6
    "${ipv6[@]}" run -T --interactive=false --rm --no-deps --pull never stunnel-ipv6 cleanup
  fi
}

# Get the domain
[ -z "$DOMAIN" ] && read -p "Domain:" DOMAIN
if [ "${1:-}" = stunnel ]; then
  export DOMAIN CLOUDFLARE_EMAIL ServerIP ServerIPv6
  build_stunnel
  prepare_stunnel
  exec "${compose[@]}" up -d --no-deps --no-build --pull never stunnel
fi
if [ "${1:-}" = stunnel-ipv6 ]; then
  export DOMAIN CLOUDFLARE_EMAIL ServerIP ServerIPv6
  if [ "$ipv6_mode" = enabled ]; then
    build_stunnel
  fi
  prepare_ipv6_stunnel
  if [ "$ipv6_mode" = enabled ]; then
    exec "${ipv6[@]}" up -d --no-deps --no-build --pull never stunnel-ipv6
  fi
  exit 0
fi

if [ -z "${TPLINK_PTR_ROUTER_URL:-}" ] || [ -z "${TPLINK_PTR_SUBNET:-}" ]; then
  echo 'Set TPLINK_PTR_ROUTER_URL and TPLINK_PTR_SUBNET in .settings.' >&2
  exit 1
fi
if [ ! -f secrets/tplink-router-password ] || [ ! -r secrets/tplink-router-password ] ||
   [ ! -s secrets/tplink-router-password ]; then
  echo 'Save the local TP-Link router password in secrets/tplink-router-password.' >&2
  exit 1
fi

# Get the cloudflare email
[ -z "$CLOUDFLARE_EMAIL" ] && read -p "Cloudflare Email:" CLOUDFLARE_EMAIL

# If there isn't a cert in config-certbot/cfg/live/cert.pem, generate one with certbot/dns-cloudflare
if [ ! -f config-certbot/cfg/live/${DOMAIN}/cert.pem ]; then
  echo "No cert.pem found, generating one..."
  mkdir -p config-certbot

  # Make sure to use the test endpoint if we're testing
  [ -n "$TEST" ] && TEST="--dry-run"
  docker run -it --rm \
    -v ./config-certbot:/certbot \
    -v ./secrets:/run/secrets \
    --user "1000:1000" \
    certbot/dns-cloudflare \
      certonly \
        --logs-dir /certbot/logs \
        --work-dir /certbot/tmp \
        --config-dir /certbot/cfg \
        --non-interactive \
        --agree-tos \
        --dns-cloudflare \
        --dns-cloudflare-credentials /run/secrets/certbot-cloudflare.ini \
        --dns-cloudflare-propagation-seconds 30 \
        --email ${CLOUDFLARE_EMAIL} \
        --domains ${DOMAIN} \
        ${TEST}
fi

# Use the same interface for Pi-hole and the transparent listeners.
ServerIP=$(ip -o -4 address show dev "$STUNNEL_LAN_INTERFACE" scope global primary |
  awk '{split($4, address, "/"); if (NR == 1) print address[1]}')
if [ -z "$ServerIP" ]; then
  echo "No IPv4 LAN address on $STUNNEL_LAN_INTERFACE. Set STUNNEL_LAN_INTERFACE in .settings." >&2
  exit 1
fi
ServerIPv6=$(ip -o -6 address show dev "$STUNNEL_LAN_INTERFACE" scope global |
  awk '$4 ~ /^[23]/ && $0 !~ / (temporary|deprecated|tentative|dadfailed|optimistic)( |$)/ &&
      $0 !~ / preferred_lft 0sec( |$)/ {
        split($4, address, "/")
        if (++matches == 1) print address[1]
      }')

echo ""
echo "ServerIPv6: ${ServerIPv6}"
echo "ServerIP  : ${ServerIP}"
read -p "Press any key to continue..."

export ServerIPv6 ServerIP DOMAIN CLOUDFLARE_EMAIL
TPLINK_PTR_UID=$(id -u)
TPLINK_PTR_GID=$(id -g)
export TPLINK_PTR_ROUTER_URL TPLINK_PTR_SUBNET TPLINK_PTR_UID TPLINK_PTR_GID
(umask 077; mkdir -p config-tplink-ptr-bridge)
build_stunnel
prepare_stunnel
prepare_ipv6_stunnel
"${stack[@]}" up -d --no-build --remove-orphans
