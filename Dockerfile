# syntax=docker/dockerfile:1
#
# Keycloak with our providers built in. `docker compose up --build` (what Dokploy runs on
# every push) builds everything from the submodules, so no jars need to be committed:
#
#   plugins/keycloak-email-2fa  -> keycloak-email-2fa.jar   (patched email OTP step)
#   themes/keycloak-theme       -> socialrivals-theme.jar   (login + email theme)
#   providers/keycloak-restrict-client-auth.jar             (third-party, committed)
#
# The submodules must be checked out (Dokploy: enable submodules for this service).
# To bump Keycloak, change KEYCLOAK_VERSION here; the plugin is compiled against it.

ARG KEYCLOAK_VERSION=26.8.2
ARG NODE_VERSION=22.20.0
ARG PNPM_VERSION=11

# ---- Email OTP plugin: upstream + patches, built with Maven -------------------------------
FROM maven:3.9-eclipse-temurin-21 AS email-2fa
ARG KEYCLOAK_VERSION
RUN apt-get update && apt-get install -y --no-install-recommends git && rm -rf /var/lib/apt/lists/*
WORKDIR /plugin
COPY plugins/keycloak-email-2fa/ ./
# build.sh uses upstream/ if checked out, else downloads the commit pinned in upstream.ref.
RUN test -f build.sh || { echo "plugins/keycloak-email-2fa is empty: check out the git submodules" >&2; exit 1; }
RUN --mount=type=cache,target=/root/.m2 \
    KEYCLOAK_VERSION="$KEYCLOAK_VERSION" bash ./build.sh --out /out

# ---- Login/email theme: Keycloakify (Node + pnpm, and Maven to package the jar) ----------
FROM maven:3.9-eclipse-temurin-21 AS theme
ARG NODE_VERSION
ARG PNPM_VERSION
RUN set -eux; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in amd64) node_arch=x64 ;; arm64) node_arch=arm64 ;; *) echo "unsupported arch $arch"; exit 1 ;; esac; \
    apt-get update; \
    apt-get install -y --no-install-recommends ca-certificates curl xz-utils; \
    curl -fsSL "https://nodejs.org/dist/v${NODE_VERSION}/node-v${NODE_VERSION}-linux-${node_arch}.tar.xz" \
        | tar -xJ -C /usr/local --strip-components=1; \
    npm install -g "pnpm@${PNPM_VERSION}"; \
    rm -rf /var/lib/apt/lists/*
WORKDIR /theme
# Copy the whole directory (an empty submodule copies fine) so the check below can explain
# a missing checkout. The pnpm store cache keeps reinstalls fast.
COPY themes/keycloak-theme/ ./
RUN test -f package.json || { echo "themes/keycloak-theme is empty: check out the git submodules" >&2; exit 1; }
RUN --mount=type=cache,target=/pnpm-store \
    pnpm config set store-dir /pnpm-store && CI=true pnpm install --frozen-lockfile
RUN pnpm run build
# keycloakify packages the jar with Maven and keeps its Maven repo under node_modules/.cache.
RUN --mount=type=cache,target=/root/.m2 \
    mkdir -p node_modules/.cache/keycloakify /root/.m2/keycloakify \
    && ln -sfn /root/.m2/keycloakify node_modules/.cache/keycloakify/.m2 \
    && pnpm exec keycloakify build \
    && mkdir -p /out && cp dist_keycloak/keycloak-theme-for-kc-all-other-versions.jar /out/socialrivals-theme.jar

# ---- Just the jars, for scripts/build-providers.sh (docker build --target jars --output ...) --
FROM scratch AS jars
COPY --from=email-2fa /out/keycloak-email-2fa.jar /
COPY --from=theme /out/socialrivals-theme.jar /

# ---- Keycloak, pre-built with the providers ------------------------------------------------
FROM quay.io/keycloak/keycloak:${KEYCLOAK_VERSION} AS keycloak-build
COPY providers/keycloak-restrict-client-auth.jar /opt/keycloak/providers/
COPY --from=jars /keycloak-email-2fa.jar /socialrivals-theme.jar /opt/keycloak/providers/
# Build-time options. Runtime options (DB URL, hostname, proxy, ...) stay in docker-compose.yml.
ENV KC_DB=postgres \
    KC_HEALTH_ENABLED=true
RUN /opt/keycloak/bin/kc.sh build

FROM quay.io/keycloak/keycloak:${KEYCLOAK_VERSION}
COPY --from=keycloak-build /opt/keycloak/ /opt/keycloak/
ENV KC_DB=postgres \
    KC_HEALTH_ENABLED=true
ENTRYPOINT ["/opt/keycloak/bin/kc.sh"]
