#!/usr/bin/env sh
# Dumps the Keycloak database every BACKUP_INTERVAL_SECONDS and uploads it to S3:
#
#   s3://$S3_BUCKET/$S3_PREFIX/YYYY-MM/DD-HHMMSS/keycloak-db-<ts>.dump   (point in time)
#   s3://$S3_BUCKET/$S3_PREFIX/latest/keycloak-db-latest.dump            (what deploys restore)
#
# Dumps are pg_dump custom format (compressed); restore with pg_restore.
# Old timestamped dumps are not deleted here: use an S3 lifecycle rule on the prefix.
set -eu

: "${S3_BUCKET:?S3_BUCKET is required}"
: "${PGHOST:?PGHOST is required}"
: "${PGUSER:?PGUSER is required}"
: "${PGPASSWORD:?PGPASSWORD is required}"
: "${PGDATABASE:?PGDATABASE is required}"

S3_PREFIX="${S3_PREFIX:-keycloak}"
BACKUP_INTERVAL_SECONDS="${BACKUP_INTERVAL_SECONDS:-21600}"
BACKUP_NAME="${BACKUP_NAME:-keycloak}"
# A dump right after a deploy also proves that backups work.
BACKUP_ON_START="${BACKUP_ON_START:-true}"

log() { echo "[backup $(date -u +%Y-%m-%dT%H:%M:%SZ)] $*"; }

backup_once() {
    ym=$(date +%Y-%m)
    ts=$(date +%d-%H%M%S)
    workdir=$(mktemp -d)
    dump="$workdir/${BACKUP_NAME}-db-${ym}-${ts}.dump"

    log "dumping database '$PGDATABASE' from $PGHOST"
    # jgroups_ping holds live cluster membership; restoring it elsewhere creates ghost nodes.
    pg_dump --format=custom --no-owner --no-acl --exclude-table-data=jgroups_ping --file="$dump"
    size=$(wc -c < "$dump")
    # A Keycloak database is never this small; refuse to overwrite latest/ with a broken dump.
    if [ "$size" -lt 10000 ]; then
        log "ERROR: dump is only $size bytes, not uploading"
        rm -rf "$workdir"
        return 1
    fi

    target="s3://$S3_BUCKET/$S3_PREFIX/$ym/$ts/"
    log "uploading $size bytes to $target"
    aws s3 cp --only-show-errors "$dump" "$target"
    aws s3 cp --only-show-errors "$dump" "s3://$S3_BUCKET/$S3_PREFIX/latest/${BACKUP_NAME}-db-latest.dump"
    log "backup complete"
    rm -rf "$workdir"
}

log "started; interval ${BACKUP_INTERVAL_SECONDS}s, target s3://$S3_BUCKET/$S3_PREFIX/"

until pg_isready -q; do
    log "waiting for postgres"
    sleep 5
done

if [ "$BACKUP_ON_START" = "true" ]; then
    backup_once || log "backup failed; retrying at the next interval"
fi

while true; do
    sleep "$BACKUP_INTERVAL_SECONDS"
    backup_once || log "backup failed; retrying at the next interval"
done
