# Build environment for the Keycloakify login theme (themes/keycloak-theme):
# Node + pnpm for the frontend, Java + Maven because keycloakify packages the jar with Maven.
FROM maven:3.9-eclipse-temurin-21

ARG NODE_VERSION=22.20.0
ARG PNPM_VERSION=11

RUN set -eux; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in amd64) node_arch=x64 ;; arm64) node_arch=arm64 ;; *) echo "unsupported arch $arch"; exit 1 ;; esac; \
    apt-get update; \
    apt-get install -y --no-install-recommends ca-certificates curl xz-utils; \
    curl -fsSL "https://nodejs.org/dist/v${NODE_VERSION}/node-v${NODE_VERSION}-linux-${node_arch}.tar.xz" \
        | tar -xJ -C /usr/local --strip-components=1; \
    npm install -g "pnpm@${PNPM_VERSION}"; \
    rm -rf /var/lib/apt/lists/*; \
    node --version; pnpm --version; mvn --version
