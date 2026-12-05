#!/usr/bin/env bash
# Runs on the server (uploaded by .github/workflows/deploy.yml). Works on a blank machine:
# installs Docker + Compose if missing, restores the database if a dump was uploaded to
# restore/keycloak-db-latest.sql, then pulls and starts the stack.
#
# Usage: deploy.sh [--bootstrap | --down] [DEPLOY_PATH]     (default DEPLOY_PATH: /opt/keycloak)
#        deploy.sh --login REGISTRY      (password on stdin)
#        deploy.sh --logout REGISTRY
#   --bootstrap   only install Docker (run before --login on a blank machine)
#   --login       docker login for the private ECR registry, as the user that pulls
set -Eeuo pipefail

log() { echo "[deploy] $*"; }
fail() { echo "[deploy] ERROR: $*" >&2; exit 1; }

DEPLOY_PATH="/opt/keycloak"
MODE=deploy
REGISTRY=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --down) MODE=down ;;
        --bootstrap) MODE=bootstrap ;;
        --login|--logout) MODE="${1#--}"; REGISTRY="${2:-}"; [ -n "$REGISTRY" ] || fail "$1 needs a registry"; shift ;;
        -h|--help) sed -n '2,11p' "$0"; exit 0 ;;
        --*) fail "unknown option: $1" ;;
        *) DEPLOY_PATH="$1" ;;
    esac
    shift
done
ENV_FILE="$DEPLOY_PATH/.env"
RESTORE_FILE="$DEPLOY_PATH/restore/keycloak-db-latest.sql"

# DEPLOY_SUDO overrides sudo detection (e.g. DEPLOY_SUDO= to run without sudo).
if [ -n "${DEPLOY_SUDO+x}" ]; then SUDO="$DEPLOY_SUDO"
elif [ "$(id -u)" -eq 0 ]; then SUDO=""
else
    command -v sudo >/dev/null 2>&1 || fail "run as root or install sudo"
    SUDO="sudo"
fi

read_env() { sed -n "s/^$1=//p" "$ENV_FILE" | tail -n 1; }
set_env() {
    # Replace KEY=... in .env, or append it.
    if grep -q "^$1=" "$ENV_FILE"; then sed -i "s|^$1=.*|$1=$2|" "$ENV_FILE"; else echo "$1=$2" >> "$ENV_FILE"; fi
}

install_docker() {
    if ! command -v docker >/dev/null 2>&1; then
        command -v curl >/dev/null 2>&1 || { $SUDO apt-get update -q && $SUDO apt-get install -y -q curl; }
        log "installing docker (get.docker.com)"
        curl -fsSL https://get.docker.com | $SUDO sh
    fi
    if command -v systemctl >/dev/null 2>&1; then
        $SUDO systemctl enable --now docker >/dev/null 2>&1 || true
    fi
    $SUDO docker compose version >/dev/null 2>&1 || fail "docker compose plugin missing"
}

compose() { $SUDO docker compose --project-directory "$DEPLOY_PATH" --env-file "$ENV_FILE" "$@"; }

wait_for_postgres() {
    local user db
    user="$(read_env POSTGRES_USER)"; db="$(read_env POSTGRES_DB)"
    for _ in $(seq 60); do
        # TCP, not the socket: on a blank volume the image's init runs a temporary socket-only
        # server that is "ready" for a moment and then shuts down.
        compose exec -T postgres pg_isready -q -h 127.0.0.1 -U "$user" -d postgres && return 0
        sleep 2
    done
    fail "postgres did not become ready"
}

restore_database() {
    [ -f "$RESTORE_FILE" ] || return 0
    local user db
    user="$(read_env POSTGRES_USER)"; db="$(read_env POSTGRES_DB)"
    log "restoring database '$db' from restore/keycloak-db-latest.sql ($(du -h "$RESTORE_FILE" | cut -f1))"
    # Never drop the database for a truncated or failed download.
    local size
    size=$(wc -c < "$RESTORE_FILE")
    [ "$size" -ge 10000 ] || fail "restore/keycloak-db-latest.sql is only $size bytes; refusing to replace the database (file left in place)"

    compose stop keycloak backup >/dev/null 2>&1 || true
    compose up -d postgres
    wait_for_postgres
    compose exec -T postgres psql -v ON_ERROR_STOP=1 -q -U "$user" -d postgres \
        -c "DROP DATABASE IF EXISTS \"$db\"" -c "CREATE DATABASE \"$db\" OWNER \"$user\""

    # Accepted: plain SQL (what backup.sh writes) or a pg_dump custom archive, each either as
    # is or gzipped (e.g. the older *.sql.gz exports). The content decides, not the file name.
    local cat_cmd=cat
    if [ "$(head -c 2 "$RESTORE_FILE" | od -An -tx1 | tr -d ' ')" = "1f8b" ]; then cat_cmd="gzip -dc"; fi
    if [ "$($cat_cmd "$RESTORE_FILE" | head -c 5)" = "PGDMP" ]; then
        log "format: pg_dump custom archive"
        $cat_cmd "$RESTORE_FILE" | compose exec -T postgres \
            pg_restore -U "$user" -d "$db" --no-owner --no-acl --exit-on-error
    else
        log "format: plain SQL"
        $cat_cmd "$RESTORE_FILE" | compose exec -T postgres \
            psql -v ON_ERROR_STOP=1 -q -U "$user" -d "$db" >/dev/null
    fi

    # Cluster membership rows from the source server would make Keycloak see a ghost node
    # ("split-brain detected"). Keycloak repopulates the table on start.
    compose exec -T postgres psql -q -U "$user" -d "$db" \
        -c "DO \$\$ BEGIN IF to_regclass('public.jgroups_ping') IS NOT NULL THEN DELETE FROM jgroups_ping; END IF; END \$\$"

    log "restore complete"
    rm -f "$RESTORE_FILE"
}

main() {
    case "$MODE" in
        login) $SUDO docker login --username AWS --password-stdin "$REGISTRY"; return ;;
        logout) command -v docker >/dev/null 2>&1 && $SUDO docker logout "$REGISTRY" || true; return ;;
    esac

    [ -f "$DEPLOY_PATH/docker-compose.yml" ] || fail "docker-compose.yml not found in $DEPLOY_PATH"
    install_docker

    if [ "$MODE" = bootstrap ]; then
        log "docker ready"
        return
    fi

    if [ "$MODE" = down ]; then
        [ -f "$ENV_FILE" ] && compose down --remove-orphans || true
        log "stack stopped"
        return
    fi

    [ -f "$ENV_FILE" ] || fail ".env not found in $DEPLOY_PATH"
    [ -f "$DEPLOY_PATH/traefik/keycloak.yml" ] || fail "traefik/keycloak.yml not found"

    local domain
    domain="$(read_env KEYCLOAK_DOMAIN)"
    [ -n "$domain" ] || fail "KEYCLOAK_DOMAIN is required in .env"
    sed -i "s|__KEYCLOAK_DOMAIN__|$domain|g" "$DEPLOY_PATH/traefik/keycloak.yml"

    # Dozzle (log viewer) listens on the Tailscale address only.
    local ts_ip=""
    if command -v tailscale >/dev/null 2>&1; then ts_ip="$(tailscale ip -4 2>/dev/null | head -n1 || true)"; fi
    if [ -n "$ts_ip" ]; then set_env DOZZLE_BIND_IP "$ts_ip"; else
        log "tailscale not found; Dozzle will listen on 127.0.0.1 only"
        set_env DOZZLE_BIND_IP 127.0.0.1
    fi

    if [ "${SKIP_PULL:-false}" = "true" ]; then
        log "SKIP_PULL=true: using local images"
    else
        log "pulling images"
        compose pull --quiet postgres keycloak backup traefik dozzle
    fi

    restore_database

    log "starting stack"
    compose up -d --no-build --remove-orphans
    compose ps

    $SUDO docker image prune -f >/dev/null 2>&1 || true
    log "deployment complete: https://$domain  (logs: http://${ts_ip:-127.0.0.1}:8888)"
}

main
