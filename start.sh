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
transparent=( "${compose[@]}" -f compose.stunnel-transparent.yml )
ipv6=( "${compose[@]}" -f compose.stunnel-ipv6.yml )
route_volume=pi-hole-crypt-stunnel-routing
ipv6_volume=pi-hole-crypt-stunnel-routing6
case "$mode" in
  disabled) ;;
  enabled) compose=( "${transparent[@]}" ) ;;
  *) echo "Invalid STUNNEL_TRANSPARENCY value: $mode" >&2; exit 1 ;;
esac
case "$ipv6_mode" in
  disabled) ;;
  enabled) compose+=(-f compose.stunnel-ipv6.yml) ;;
  *) echo "Invalid STUNNEL_IPV6 value: $ipv6_mode" >&2; exit 1 ;;
esac
export STUNNEL_LAN_INTERFACE

prepare_stunnel() {
  if [ "$mode" = enabled ]; then
    docker volume create "$route_volume" >/dev/null
  elif docker volume inspect "$route_volume" >/dev/null 2>&1; then
    if ! docker image inspect pi-hole-crypt-stunnel:local >/dev/null 2>&1; then
      "${compose[@]}" build stunnel
    fi
    local running
    running=$("${compose[@]}" ps -q stunnel)
    if [ -n "$running" ] &&
       docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$running" |
         grep -qx 'STUNNEL_TRANSPARENCY=enabled'; then
      "${compose[@]}" stop stunnel
    fi
    "${transparent[@]}" run -T --interactive=false --rm --no-deps --pull never stunnel cleanup
  fi
}

prepare_ipv6_stunnel() {
  if [ "$ipv6_mode" = enabled ]; then
    docker volume create "$ipv6_volume" >/dev/null
  elif docker volume inspect "$ipv6_volume" >/dev/null 2>&1; then
    if ! docker image inspect pi-hole-crypt-stunnel:local >/dev/null 2>&1; then
      "${ipv6[@]}" build stunnel-ipv6
    fi
    "${ipv6[@]}" stop stunnel-ipv6
    "${ipv6[@]}" run -T --interactive=false --rm --no-deps --pull never stunnel-ipv6 cleanup
  fi
}

# Get the domain
[ -z "$DOMAIN" ] && read -p "Domain:" DOMAIN
if [ "${1:-}" = stunnel ]; then
  export DOMAIN CLOUDFLARE_EMAIL ServerIP ServerIPv6
  prepare_stunnel
  exec "${compose[@]}" up -d --no-deps --no-build --pull never stunnel
fi
if [ "${1:-}" = stunnel-ipv6 ]; then
  export DOMAIN CLOUDFLARE_EMAIL ServerIP ServerIPv6
  prepare_ipv6_stunnel
  if [ "$ipv6_mode" = enabled ]; then
    exec "${ipv6[@]}" up -d --no-deps --no-build --pull never stunnel-ipv6
  fi
  exit 0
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

# Get the server IP
ServerIP="$(ifconfig wlan0 | awk '/inet /{print $2}')"
ServerIPv6="$(ifconfig wlan0 | awk '/inet6 /{print $2}' | grep -viE '^(::1$|::$|fe80:|fc|fd|ff)')"

echo ""
echo "ServerIPv6: ${ServerIPv6}"
echo "ServerIP  : ${ServerIP}"
read -p "Press any key to continue..."

export ServerIPv6 ServerIP DOMAIN CLOUDFLARE_EMAIL
prepare_stunnel
prepare_ipv6_stunnel
"${compose[@]}" up -d --remove-orphans
