#!/usr/bin/env bash
#
# Builds our own Keycloak providers from their submodules and puts the jars in providers/:
#
#   plugins/keycloak-email-2fa  -> providers/keycloak-email-2fa.jar   (email OTP step)
#   themes/keycloak-theme       -> providers/socialrivals-theme.jar   (login + email theme)
#
# Third-party jars that are committed in providers/ (e.g. keycloak-restrict-client-auth.jar)
# are left alone. Everything builds in Docker, so the host only needs git and docker.
#
# Usage:
#   scripts/build-providers.sh [--only email-2fa|theme] [--no-submodule-update]
#
# Environment:
#   KEYCLOAK_VERSION  Keycloak version to compile against (default: the image tag in docker-compose.yml)
#   THEME_DIR         theme source to build (default: themes/keycloak-theme)
#
# Typical deploy:
#   git pull && scripts/build-providers.sh && docker compose up -d
#
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

ONLY=""
UPDATE_SUBMODULES=true
while [ $# -gt 0 ]; do
    case "$1" in
        --only) ONLY="$2"; shift 2 ;;
        --no-submodule-update) UPDATE_SUBMODULES=false; shift ;;
        -h|--help) sed -n '2,21p' "$0"; exit 0 ;;
        *) echo "Unknown option: $1" >&2; exit 2 ;;
    esac
done

log() { printf '\033[1;32m==>\033[0m %s\n' "$*"; }

PROVIDERS="$ROOT/providers"
THEME_DIR="${THEME_DIR:-$ROOT/themes/keycloak-theme}"
THEME_DIR="$(cd "$THEME_DIR" && pwd)"

if [ -z "${KEYCLOAK_VERSION:-}" ]; then
    KEYCLOAK_VERSION="$(sed -n 's#.*image: *quay.io/keycloak/keycloak:\([^[:space:]]*\).*#\1#p' docker-compose.yml | head -n1)"
fi
[ -n "$KEYCLOAK_VERSION" ] || { echo "Could not read the Keycloak version from docker-compose.yml; set KEYCLOAK_VERSION." >&2; exit 1; }
export KEYCLOAK_VERSION
log "Keycloak version: $KEYCLOAK_VERSION"

command -v docker >/dev/null 2>&1 || { echo "docker is required" >&2; exit 1; }

# Git Bash on Windows: docker needs Windows paths, and MSYS must not rewrite container paths.
# Only docker gets MSYS_NO_PATHCONV; git and the plugin's build script need normal path handling.
host_path() { if pwd -W >/dev/null 2>&1; then (cd "$1" && pwd -W); else echo "$1"; fi; }
docker() { MSYS_NO_PATHCONV=1 command docker "$@"; }

if $UPDATE_SUBMODULES; then
    log "Updating submodules"
    git submodule update --init --recursive
fi

mkdir -p "$PROVIDERS"

build_email_2fa() {
    log "Building email OTP provider (plugins/keycloak-email-2fa)"
    "$ROOT/plugins/keycloak-email-2fa/build.sh" --docker --out "$PROVIDERS"
}

build_theme() {
    log "Building login theme ($THEME_DIR)"
    local scripts_dir
    scripts_dir="$(host_path "$ROOT/scripts")"
    docker build -q -t socialrivals/keycloak-theme-builder -f "$scripts_dir/theme-builder.Dockerfile" "$scripts_dir" >/dev/null

    local out
    out="$(mktemp -d)"
    # Build from a copy so the checkout is not touched (no node_modules / dist written into it).
    docker run --rm \
        -v "$(host_path "$THEME_DIR"):/src:ro" \
        -v "$(host_path "$out"):/out" \
        -v keycloak-theme-pnpm-store:/pnpm-store \
        -v keycloak-theme-m2:/root/.m2 \
        socialrivals/keycloak-theme-builder \
        bash -euo pipefail -c '
            mkdir /work
            tar -C /src --exclude=./node_modules --exclude=./dist --exclude=./dist_keycloak --exclude=./.git -cf - . | tar -C /work -xf -
            cd /work
            pnpm config set store-dir /pnpm-store >/dev/null
            CI=true pnpm install --frozen-lockfile
            pnpm run build
            # keycloakify packages the jar with Maven; reuse the shared Maven cache.
            mkdir -p node_modules/.cache/keycloakify && mkdir -p /root/.m2/keycloakify && ln -s /root/.m2/keycloakify node_modules/.cache/keycloakify/.m2
            pnpm exec keycloakify build
            cp dist_keycloak/keycloak-theme-for-kc-all-other-versions.jar /out/socialrivals-theme.jar
        '
    cp "$out/socialrivals-theme.jar" "$PROVIDERS/socialrivals-theme.jar"
    rm -rf "$out"
    log "Copied to providers/socialrivals-theme.jar"
}

case "$ONLY" in
    "") build_email_2fa; build_theme ;;
    email-2fa) build_email_2fa ;;
    theme) build_theme ;;
    *) echo "--only must be email-2fa or theme" >&2; exit 2 ;;
esac

# Jars these builds replaced. Two copies of the email OTP plugin would register the same provider ids.
for old in Keycloak2faEmailAuthenticator-*.jar keycloak-2fa-email-authenticator*.jar keycloak-theme-for-kc-*.jar; do
    for f in "$PROVIDERS"/$old; do
        [ -e "$f" ] || continue
        log "Removing replaced jar providers/$(basename "$f")"
        rm -f "$f"
    done
done

log "providers/:"
ls -1 "$PROVIDERS"
