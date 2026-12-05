# Periodic Postgres backups to S3. The client major version must match the server (postgres:16).
FROM postgres:16-alpine

RUN apk add --no-cache aws-cli tzdata

COPY backup.sh /usr/local/bin/backup.sh
RUN chmod +x /usr/local/bin/backup.sh

ENTRYPOINT ["/usr/local/bin/backup.sh"]
