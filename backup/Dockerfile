# Periodic Postgres backups to S3. Keep the same PostgreSQL release as the server image in
# docker-compose.yml: a newer pg_dump writes SQL (e.g. \restrict) that an older psql rejects.
FROM postgres:16.15-alpine

RUN apk add --no-cache aws-cli tzdata

COPY backup.sh /usr/local/bin/backup.sh
RUN chmod +x /usr/local/bin/backup.sh

ENTRYPOINT ["/usr/local/bin/backup.sh"]
