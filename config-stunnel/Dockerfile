FROM gsmlg/stunnel@sha256:a755d69c5ada31d07c3feca29369c844164ef512c29c6bf77b25c43eaced0fc5

RUN apk add --no-cache iproute2-minimal openssl flock
COPY entrypoint.sh /usr/local/bin/stunnel-entrypoint
COPY routes.sh /usr/local/lib/pi-hole-stunnel/routes.sh
COPY stunnel.template.conf /etc/stunnel/pihole-dot.template.conf
ENTRYPOINT ["/usr/local/bin/stunnel-entrypoint"]
