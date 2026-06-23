#!/usr/bin/env bash
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
    echo "Run as root." >&2
    exit 1
fi

cd /opt/dns-stack

BACKUP="/opt/dns-stack-backup-$(date +%F-%H%M%S)"
mkdir -p "$BACKUP"
cp -a compose*.yaml unbound adguard "$BACKUP/" 2>/dev/null || true

# ---------------------------------------------------------------------------
# Valkey config
# ---------------------------------------------------------------------------
mkdir -p /opt/dns-stack/valkey

cat > /opt/dns-stack/valkey/valkey.conf <<'VALKEY_CONF'
bind 127.0.0.1
protected-mode yes
port 6379

tcp-backlog 128
timeout 0
tcp-keepalive 60

daemonize no
supervised no
loglevel notice

databases 1
dir /data

appendonly yes
appendfilename "appendonly.aof"
appenddirname "appendonlydir"
appendfsync everysec
no-appendfsync-on-rewrite yes
auto-aof-rewrite-percentage 100
auto-aof-rewrite-min-size 64mb

save ""

maxmemory 128mb
maxmemory-policy allkeys-lru

lazyfree-lazy-eviction yes
lazyfree-lazy-expire yes
lazyfree-lazy-server-del yes
VALKEY_CONF

# ---------------------------------------------------------------------------
# Unbound Dockerfile — build với cachedb + hiredis
# ---------------------------------------------------------------------------
cat > /opt/dns-stack/unbound/Dockerfile <<'DOCKERFILE'
FROM debian:13-slim

ARG UNBOUND_VERSION=1.25.1

RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y \
       --no-install-recommends \
       ca-certificates \
       curl \
       build-essential \
       pkg-config \
       libssl-dev \
       libexpat1-dev \
       libevent-dev \
       libhiredis-dev \
       dns-root-data \
       ldnsutils \
    && rm -rf /var/lib/apt/lists/*

RUN useradd --system \
      --uid 10001 \
      --home-dir /var/lib/unbound \
      --create-home \
      --shell /usr/sbin/nologin \
      unbound

RUN curl -fsSL \
      "https://nlnetlabs.nl/downloads/unbound/unbound-${UNBOUND_VERSION}.tar.gz" \
      -o /tmp/unbound.tar.gz \
    && tar -xzf /tmp/unbound.tar.gz -C /tmp \
    && cd "/tmp/unbound-${UNBOUND_VERSION}" \
    && ./configure \
         --prefix=/usr \
         --sysconfdir=/etc \
         --localstatedir=/var \
         --with-libevent \
         --enable-cachedb \
         --with-libhiredis \
    && make -j"$(nproc)" \
    && make install \
    && rm -rf /tmp/unbound*

COPY unbound.conf /etc/unbound/unbound.conf

RUN mkdir -p /run/unbound /var/lib/unbound \
    && chown -R unbound:unbound /run/unbound /var/lib/unbound \
    && unbound-checkconf /etc/unbound/unbound.conf

USER unbound

EXPOSE 5335/tcp
EXPOSE 5335/udp

ENTRYPOINT ["unbound", "-d", "-c", "/etc/unbound/unbound.conf"]
DOCKERFILE

# ---------------------------------------------------------------------------
# Unbound config — cả hai service đều dùng network_mode: host nên
# Unbound reach Valkey qua 127.0.0.1:6379 trực tiếp.
# ---------------------------------------------------------------------------
CACHE_SEED="$(openssl rand -hex 32)"

cat > /opt/dns-stack/unbound/unbound.conf <<UNBOUND_CONF
server:
    interface: 127.0.0.1
    port: 5335

    access-control: 0.0.0.0/0 refuse
    access-control: 127.0.0.0/8 allow

    username: ""
    chroot: ""
    directory: "/etc/unbound"
    pidfile: ""
    logfile: ""
    use-syslog: no
    verbosity: 1

    do-ip4: yes
    do-ip6: no
    do-udp: yes
    do-tcp: yes

    module-config: "validator cachedb iterator"

    root-hints: "/usr/share/dns/root.hints"
    trust-anchor-file: "/usr/share/dns/root.key"

    val-permissive-mode: no
    val-log-level: 0

    num-threads: 2
    so-reuseport: yes

    msg-cache-size: 96m
    rrset-cache-size: 192m
    key-cache-size: 32m
    neg-cache-size: 16m

    prefetch: yes
    prefetch-key: yes

    serve-expired: yes
    serve-expired-ttl: 86400
    serve-expired-reply-ttl: 30
    serve-expired-client-timeout: 200

    cache-min-ttl: 60
    cache-max-ttl: 86400
    cache-max-negative-ttl: 900

    edns-buffer-size: 1232
    max-udp-size: 1232

    qname-minimisation: yes
    qname-minimisation-strict: no
    aggressive-nsec: yes
    minimal-responses: yes
    rrset-roundrobin: yes

    hide-identity: yes
    hide-version: yes
    harden-glue: yes
    harden-dnssec-stripped: yes
    harden-below-nxdomain: yes
    harden-referral-path: no
    harden-algo-downgrade: no

    use-caps-for-id: no
    deny-any: yes
    unwanted-reply-threshold: 10000000

    private-address: 10.0.0.0/8
    private-address: 172.16.0.0/12
    private-address: 192.168.0.0/16
    private-address: 169.254.0.0/16

cachedb:
    backend: "redis"
    secret-seed: "$CACHE_SEED"

    cachedb-no-store: no
    cachedb-check-when-serve-expired: yes

    redis-server-host: 127.0.0.1
    redis-server-port: 6379

    redis-timeout: 20
    redis-command-timeout: 20
    redis-connect-timeout: 50

    redis-expire-records: no
    redis-logical-db: 0

remote-control:
    control-enable: no
UNBOUND_CONF

# ---------------------------------------------------------------------------
# Compose overlay
# Cả Valkey và Unbound đều dùng network_mode: host để chúng reach nhau
# qua 127.0.0.1 và AdGuard reach Unbound qua 127.0.0.1:5335.
# depends_on dùng condition: service_healthy — Valkey phải healthy trước
# khi Unbound start để cachedb connect thành công.
# ---------------------------------------------------------------------------
cat > /opt/dns-stack/compose.valkey.yaml <<'COMPOSE'
services:
  valkey:
    image: valkey/valkey:8-alpine
    container_name: valkey
    hostname: valkey
    network_mode: host
    restart: unless-stopped

    command:
      - valkey-server
      - /etc/valkey/valkey.conf

    volumes:
      - ./valkey/valkey.conf:/etc/valkey/valkey.conf:ro
      - valkey_data:/data

    security_opt:
      - no-new-privileges:true

    healthcheck:
      test:
        - CMD-SHELL
        - "valkey-cli -h 127.0.0.1 ping | grep -q PONG"
      interval: 15s
      timeout: 5s
      retries: 5
      start_period: 10s

    stop_grace_period: 30s

  unbound:
    image: local/unbound:1.25.1-cachedb
    container_name: unbound
    network_mode: host
    restart: unless-stopped

    build:
      context: ./unbound

    depends_on:
      valkey:
        condition: service_healthy

    healthcheck:
      test:
        - CMD-SHELL
        - "drill @127.0.0.1 -p 5335 cloudflare.com A 2>/dev/null | grep -q 'rcode: NOERROR'"
      interval: 30s
      timeout: 15s
      retries: 5
      start_period: 30s

    stop_grace_period: 15s

volumes:
  valkey_data:
COMPOSE

# ---------------------------------------------------------------------------
# Build và deploy
# ---------------------------------------------------------------------------
FILES=(-f compose.yaml)
[ -f compose.override.yaml ] && FILES+=(-f compose.override.yaml)
FILES+=(-f compose.valkey.yaml)

docker compose "${FILES[@]}" config > /tmp/dns-stack-merged.yaml

docker compose "${FILES[@]}" build --no-cache unbound

docker compose "${FILES[@]}" up -d valkey

echo "Waiting for Valkey..."
until docker exec valkey valkey-cli -h 127.0.0.1 ping 2>/dev/null | grep -q PONG; do
    sleep 1
done

docker compose "${FILES[@]}" up -d --force-recreate unbound

docker compose "${FILES[@]}" restart adguardhome

# ---------------------------------------------------------------------------
# Verification
# ---------------------------------------------------------------------------
echo ""
docker compose "${FILES[@]}" ps

echo ""
docker exec valkey valkey-cli -h 127.0.0.1 ping

echo ""
docker exec unbound unbound -V 2>&1 | grep -E 'Version|cachedb|hiredis' || true

echo ""
dig @127.0.0.1 -p 5335 cloudflare.com A +dnssec +short

echo ""
echo "Done. Monitor with:"
echo "  cd /opt/dns-stack"
echo "  docker compose ${FILES[*]} logs -f --tail=100 unbound valkey"
