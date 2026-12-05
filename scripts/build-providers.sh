#!/usr/bin/env bash
#
# Builds our own Keycloak providers from their submodules and puts the jars in providers/,
# using the same Dockerfile stages as the deployed image:
#
#   plugins/keycloak-email-2fa  -> providers/keycloak-email-2fa.jar   (email OTP step)
#   themes/keycloak-theme       -> providers/socialrivals-theme.jar   (login + email theme)
#
# Deploys do NOT need this: `docker compose up --build` builds the jars into the image.
# It is for running a stock Keycloak locally with providers/ mounted, or inspecting the jars.
#
# Usage:
#   scripts/build-providers.sh [--no-submodule-update]
#
# Environment:
#   KEYCLOAK_VERSION  Keycloak version to compile against (default: the Dockerfile's)
#
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

UPDATE_SUBMODULES=true
while [ $# -gt 0 ]; do
    case "$1" in
        --no-submodule-update) UPDATE_SUBMODULES=false; shift ;;
        -h|--help) sed -n '2,16p' "$0"; exit 0 ;;
        *) echo "Unknown option: $1" >&2; exit 2 ;;
    esac
done

log() { printf '\033[1;32m==>\033[0m %s\n' "$*"; }

command -v docker >/dev/null 2>&1 || { echo "docker is required" >&2; exit 1; }

if $UPDATE_SUBMODULES; then
    log "Updating submodules"
    git submodule update --init --recursive
fi

BUILD_ARGS=()
[ -n "${KEYCLOAK_VERSION:-}" ] && BUILD_ARGS+=(--build-arg "KEYCLOAK_VERSION=$KEYCLOAK_VERSION")

log "Building provider jars"
# Git Bash on Windows: keep MSYS from rewriting the paths given to docker.
MSYS_NO_PATHCONV=1 DOCKER_BUILDKIT=1 docker build --target jars --output "type=local,dest=providers" ${BUILD_ARGS[@]+"${BUILD_ARGS[@]}"} .

log "providers/:"
ls -1 providers
