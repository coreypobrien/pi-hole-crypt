# Pi-Hole Crypt

The Pi-Hole Crypt project is designed to secure your Pi-Hole by providing DNS over TLS (DoT) for encrypted DNS queries from your clients and DNS over HTTPS (DoH) for upstream queries.

## Requirements
- Linux host with `ip` (iproute2)
- [Docker](https://docs.docker.com/get-docker/)
- [Docker Compose plugin (`docker compose`)](https://docs.docker.com/compose/install/)
- Cloudflare account with a registered domain (for DoT and https support for the pihole web interface)

## Pre-Run Configuration
Before running <code>./start.sh</code> for the first time, ensure that the following settings are configured:
- Create a `secrets/webpassword` file with the password for the Pi-Hole web interface.
- Create a `secrets/certbot-cloudflare.ini` file with your Cloudflare API credentials. This file should contain:
  ```
  dns_cloudflare_api_token = YOUR_CLOUDFLARE_API_TOKEN
  ```
- You can set `DOMAIN` and `CLOUDFLARE_EMAIL` in `.settings`. The startup script prompts for either missing value.
- Set `STUNNEL_LAN_INTERFACE` in `.settings` if the LAN interface is something other than `wlan0`. The script uses this interface to find the Pi-hole and stunnel LAN addresses.
- Add the [TP-Link router settings](#tp-link-client-names) to `.settings` and save the router password in `secrets/tplink-router-password`.

## Setup Instructions

1. **Clone the Repository**
   ```bash
   git clone https://github.com/coreypobrien/pi-hole-crypt.git
   cd pi-hole-crypt
   ```

2. **Start the Service**
   Run the startup script. It builds the shared stunnel image from the local
   checkout using Docker's build cache, then launches the stack. If the build
   fails, startup exits before changing routing state or replacing containers.
   `docker-compose.yml` defines the entire stack. The script selects which
   DoT listeners to run from your settings.

   ```bash
   ./start.sh
   ```

## Services Included
- **pihole:** DNS filtering and ad blocking service powered by the official Pi-Hole image.
- **tplink-ptr-bridge:** Reverse DNS for TP-Link clients, used to label clients in Pi-hole.
- **cloudflared:** Provide a secure DNS upstream for pihole over HTTPS (DoH) using Cloudflare's DNS service.
- **certbot:** Manages SSL/TLS certificate renewals using Let's Encrypt and Cloudflare DNS.
- **stunnel:** Provides DoT (DNS over TLS) for secure DNS queries
- **cert-combiner:** Combines certificates and keys for use in pihole
- **autoheal:** Automatically restarts unhealthy Docker containers.

## TP-Link client names

Set the router's local management URL and the IPv4 subnet in `.settings`. Replace
both example values with those for your LAN.

```bash
TPLINK_PTR_ROUTER_URL=http://192.0.2.1
TPLINK_PTR_SUBNET=192.0.2.0/24
```

Save the router's local administrator password in `secrets/tplink-router-password`
and set its mode to `600`. Run `./start.sh` as the user who owns that file. The
bridge runs as that user and stores its client-name database in the ignored
`config-tplink-ptr-bridge/` directory.

Pi-hole forwards reverse lookups for the configured IPv4 subnet to the bridge
at `127.0.0.1:5055`. Pi-hole refreshes names for both address families so it can
reuse the IPv4 name for a SLAAC IPv6 address associated with the same MAC. The
TP-Link continues to manage DHCP. [TP-Link PTR bridge](https://github.com/coreypobrien/tplink-ptr-bridge)

## Transparent DNS over TLS on the LAN

Set `STUNNEL_TRANSPARENCY=enabled` and `STUNNEL_LAN_INTERFACE=wlan0` in
`.settings` to preserve each IPv4 client's current LAN address in Pi-hole.
The chosen interface must have one primary IPv4 address and a connected subnet.
Stunnel binds TCP 853 on that address. Ordinary mode is the default and uses
the normal loopback backend without network administration privileges.

After the initial setup, run `./start.sh stunnel` to build the image and deploy
only the IPv4 frontend. To return to ordinary DoT, run
`STUNNEL_TRANSPARENCY=disabled ./start.sh stunnel` and update `.settings` if the
change should persist across future deployments.

### IPv6 DNS over TLS

Set `STUNNEL_IPV6=enabled` in `.settings` to enable transparent IPv6 DoT.
Run `./start.sh stunnel-ipv6` to build the image and start just the IPv6
listener. It binds TCP 853 on the selected LAN interface's single preferred,
non-temporary global IPv6 address with a matching connected prefix. Keep the
router's advertised IPv6 DNS address pointed at that address. During
renumbering, IPv6 DoT waits if the address
or prefix is ambiguous and resumes when the interface has a usable binding.

IPv6 uses a dedicated loopback backend at `fdd7:2a9b:693d::53` and an IPv6
policy route scoped to replies from that address. Its lifecycle is managed
independently of IPv4. Run `STUNNEL_IPV6=disabled ./start.sh stunnel-ipv6`
for an immediate rollback and set `STUNNEL_IPV6=disabled` in `.settings` to
keep IPv6 DoT disabled on future deployments. This reuses the local image
for route cleanup when available. Use this rollback before switching to a
version that predates the IPv6 listener.

### Crash recovery and routing safety

Treat host reboots, Docker restarts, and a killed entrypoint as normal
operations. A forced stop can leave the host routes installed until the next
run. All Compose copies on the same Docker Engine share the lock and ownership
record for each address family. IPv4 uses the external
`pi-hole-crypt-stunnel-routing` volume and IPv6 uses
`pi-hole-crypt-stunnel-routing6`. `start.sh` creates the volumes as needed.
Keep them through restarts, upgrades, and rollbacks so recovery can identify
the exact objects it owns.

Transparent mode reserves policy priority 5000 and table 100 separately in
each address family. The IPv4 rule matches TCP replies from `127.0.0.2:53`
to the selected LAN subnet. The IPv6 rule matches the dedicated IPv6
backend and the selected IPv6 prefix. Before
writing routes, the entrypoint checks the priority, the table contents, and
all rules that reference the table. It atomically records the boot ID, LAN
address, and subnet before the first kernel write. If startup was interrupted
even partway through applying the rule and route, the next run removes any
matching recorded objects and verifies removal before applying fresh state.
A host reboot invalidates records from the previous boot. Unrecorded or
conflicting host entries cause transparent startup to stop with a diagnostic.

While running, the entrypoint restores missing owned entries and rechecks the
interface. An address or subnet change stops the listener and cleans up using
the recorded old subnet. Docker restarts stunnel, which discovers the new LAN
binding and applies the new routes before listening. Certbot renewal reloads
stunnel when the replacement certificate and key match.

For an interrupted deployment, rerun `./start.sh stunnel`. An ordinary-mode
rollback through `start.sh` runs a one-shot cleanup before starting the
ordinary listener. Cleanup works even with the LAN interface down. It
matches owned entries individually, preserves foreign entries, and keeps the
record when it cannot verify removal.

When upgrading from the version that did not keep an ownership record, stop
that version gracefully first so it removes its routes. If it was killed and
left entries behind, verify their provenance before removing them. The new
entrypoint treats unrecorded routes as foreign.

After running a startup command, run `sudo bash tests/stunnel-lifecycle.sh`
on the Linux Docker host. Run `sudo env STUNNEL_TEST_FAMILY=6 bash tests/stunnel-lifecycle.sh`
for the IPv6 cases. The tests use a separate network namespace and exercise
duplicate starts, conflicting routes, forced exits, partial state, and LAN
renumbering.
