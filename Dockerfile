# ---- Stage 1: Build ----
FROM node:22-slim AS builder

# Install build toolchain for native module compilation (cc, make, python for
# node-gyp).
RUN apt-get update && apt-get install -y --no-install-recommends \
      build-essential python3 make \
    && rm -rf /var/lib/apt/lists/* \
    && corepack enable && corepack prepare pnpm@11.28.5 --activate

# The desktop tsdown step embeds client build metadata and runs `git rev-parse`
# when DSH_CLIENT_VERSION is unset (scripts/client-build-environment.ts). The
# build context excludes .git, so pin the version env instead; CI passes the
# real commit hash through the DSH_CLIENT_COMMIT_HASH build arg.
ARG DSH_CLIENT_COMMIT_HASH=
ARG DSH_CLIENT_VERSION=0.2.3-alpha.2
ENV DSH_CLIENT_COMMIT_HASH=${DSH_CLIENT_COMMIT_HASH} \
    DSH_CLIENT_VERSION=${DSH_CLIENT_VERSION}

WORKDIR /app

# Copy everything for build
COPY . .

# Install dependencies and build. The fetch timeout/retry envs keep large
# platform tarballs (@openai/codex is the usual one) from aborting the whole
# install on a slow link.
RUN npm_config_fetch_timeout=600000 npm_config_fetch_retries=5 \
    pnpm install --frozen-lockfile \
    && pnpm run build:native-system \
    && pnpm run build:lib:host \
    && pnpm run build:lib:client \
    && pnpm run build:web

# ---- Stage 2: Production on a standard Debian with a common dev toolchain ----
# Plain debian:bookworm-slim plus the toolchain an agent needs at runtime —
# git, python, the latest Go, the latest LTS JDK, Node.js LTS. No browser/VNC
# stack: dsh is the single service on 8080.
FROM debian:bookworm-slim

USER root
ARG TARGETARCH

# Base packages: the CLI surface an agent needs to work in the container, not
# just to run dsh. debian:bookworm-slim ships almost no userland, so this is
# the baseline: process/file/network inspection (ps, lsof, ss, ping, dig),
# editors and pagers for file work, and archive helpers.
# supervisor runs on this distro python3 (not a dsh dependency) and supervises
# the dsh web program as the container's PID 1 — see docker/supervisord.conf.
RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates curl wget xz-utils git \
      python3 python3-pip python3-venv supervisor \
      build-essential openssh-client ripgrep jq unzip zip \
      procps less vim nano tree file \
      iproute2 iputils-ping dnsutils net-tools telnet netcat-openbsd \
      lsof strace rsync bc gettext-base \
      htop tmux sqlite3 \
    && rm -rf /var/lib/apt/lists/*

# Node.js LTS (24.x) from NodeSource; corepack provides pnpm for the dsh
# profile's package operations. COREPACK_HOME puts the prepared pnpm where
# the app user can read it (the default cache lands under /root).
ENV COREPACK_HOME=/usr/local/share/corepack
RUN curl -fsSL https://deb.nodesource.com/setup_24.x | bash - \
    && apt-get install -y --no-install-recommends nodejs \
    && rm -rf /var/lib/apt/lists/* \
    && corepack enable && corepack prepare pnpm@11.28.5 --activate

# Latest stable Go from the official distribution (resolved at build time).
RUN GO_VERSION="$(curl -fsSL 'https://go.dev/dl/?mode=json' \
      | grep -o '"version": "go[0-9]*\.[0-9]*\(\.[0-9]*\)\?"' | head -1 | cut -d'"' -f4 | sed 's/^go//')" \
    && curl -fsSL "https://go.dev/dl/go${GO_VERSION}.linux-${TARGETARCH}.tar.gz" \
      | tar -C /usr/local -xz

# Latest LTS JDK (Temurin 25) from the Adoptium API; the symlink absorbs the
# full version in the extracted directory name.
RUN case "${TARGETARCH}" in \
      amd64) JDK_ARCH=x64 ;; \
      arm64) JDK_ARCH=aarch64 ;; \
      *) echo "unsupported arch ${TARGETARCH}" >&2; exit 1 ;; \
    esac \
    && curl -fsSL "https://api.adoptium.net/v3/binary/latest/25/ga/linux/${JDK_ARCH}/jdk/hotspot/normal/eclipse" \
      | tar -C /opt -xz \
    && ln -s /opt/jdk-* /opt/jdk

ENV PATH=/opt/jdk/bin:/usr/local/go/bin:${PATH} \
    JAVA_HOME=/opt/jdk

# The deployment's app user (uid 6001 / gid 6000), the image's only runtime
# identity — no elevation anywhere: dsh needs no root-time setup.
RUN groupadd --gid 6000 apps \
    && useradd --uid 6001 --gid apps --shell /bin/bash --create-home --no-log-init app

WORKDIR /app

# Copy the entire built tree (source + lib + node_modules)
# We keep the full tree because the source-launch CLI needs tsx,
# and pnpm workspace resolution requires the full structure.
COPY --from=builder /app /app

# Offline-first entrypoint: pre-creates the web profile (offline optional
# bundles) and exec's supervisord, which supervises dsh web. See
# scripts/entrypoint-web.sh and docker/supervisord.conf.
COPY scripts/entrypoint-web.sh /usr/local/bin/dsh-entrypoint
COPY scripts/cli-shim.sh /usr/local/bin/dsh
COPY docker/supervisord.conf /opt/dsh/supervisord.conf
COPY docker/supervisord-client.conf /etc/supervisord.conf
RUN chmod +x /usr/local/bin/dsh-entrypoint /usr/local/bin/dsh

ENV DSH_ALLOW_ALL_INTERFACES=1 \
    DSH_TELEMETRY_DISABLED=1 \
    DSH_HOME=/dsh-home \
    NODE_ENV=production

# The container serves browsers that arrive by whatever address the host
# network exposes (host LAN IP, proxied domain) — unknowable at build time —
# so the /api Host fence starts open (cookie authentication stays the gate).
# Set DSH_TRUSTED_HOSTS to a space-separated authority list to re-tighten it,
# or to an empty value to trust only loopback and the derived container IPs.
ENV DSH_TRUSTED_HOSTS=*

# dsh's persistent state (profiles, sessions) and the supervisor's pid/socket
# live here, owned by the app user; numeric ids need no passwd entry at build.
RUN mkdir -p /dsh-home && chown 6001:6000 /dsh-home

# Supervised commands. supervisord does not run a login shell, so the cd and
# env each command needs are folded in here; the entrypoint sets the same
# values at runtime (and appends one-shot argv), these defaults keep the
# config valid when supervisord is invoked directly.
ENV DSH_SUPERVISOR_DIR=/dsh-home/.dsh-supervisor \
    DSH_SUPERVISOR_CONF=/opt/dsh/supervisord.conf \
    DSH_SUPERVISOR_BIN=/usr/bin/supervisord \
    DSH_WEB_COMMAND="/bin/sh -c \"cd /home/app && HOME=/home/app TSX_TSCONFIG_PATH=/app/tsconfig.json node --import /app/node_modules/tsx/dist/esm/index.mjs /app/apps/cli/src/bin.ts web --host 0.0.0.0 --port 8080 --no-open\"" \
    DSH_ONESHOT_COMMAND=/bin/true \
    DSH_ONESHOT_AUTOSTART=false

USER 6001:6000

EXPOSE 8080

HEALTHCHECK --interval=30s --timeout=5s --start-period=60s --retries=3 \
  CMD node -e "fetch('http://localhost:8080/').catch(()=>process.exit(1))"

# No CMD: supervisord is PID 1 and starts dsh web itself. Any args passed to
# `docker run` are taken by the entrypoint as a one-shot dsh command.
ENTRYPOINT ["/usr/local/bin/dsh-entrypoint"]
