# Social Rivals Keycloak

Keycloak 26.8.2 with our email OTP plugin (`plugins/keycloak-email-2fa`) and login/email
theme (`themes/keycloak-theme`) built in, deployed by GitHub Actions to a server over
Tailscale SSH, the same way as `socialrivals/rustdesk`.

| Path | What |
|---|---|
| `Dockerfile` | Builds the plugin and theme from the submodules, then a pre-built Keycloak image. |
| `backup/` | Backup image: dumps Postgres to S3 every 6 hours. |
| `docker-compose.yml` | Production stack: postgres, keycloak, backup, traefik (HTTPS), dozzle (logs). |
| `deploy.sh` | Runs on the server: installs Docker on a blank machine, restores a dump if given, starts the stack. |
| `traefik/keycloak.yml` | HTTPS routing for `KEYCLOAK_DOMAIN` (Let's Encrypt). |
| `.github/workflows/build.yml` | Builds the `keycloak` image and pushes it to the private ECR repository. |
| `.github/workflows/build-backup.yml` | Builds the `keycloak-backup` image (amd64 + arm64) and pushes it to ECR Public. |
| `.github/workflows/deploy.yml` | Deploys to the server over Tailscale SSH. |

## How a deploy works

1. Images, both built by hand, like srdm:
   - **Build & Push Keycloak Image** (`build.yml`) pushes Keycloak with the plugin and theme to
     the private `<AWS_ACCOUNT_ID>.dkr.ecr.<AWS_REGION>.amazonaws.com/keycloak:<keycloakTag>`
     (and `:latest`). Use `buildRunner` `ubuntu-24.04-arm` if the server is arm64.
   - **Build Backup Image** (`build-backup.yml`) pushes
     `public.ecr.aws/<PUBLIC_ECR_REGISTRY_ALIAS>/keycloak/keycloak-backup:<tag>`. It rarely changes;
     the deploy uses the tag in the `BACKUP_TAG` variable.
2. **Deploy Keycloak** (`deploy.yml`, run by hand):
   1. joins the tailnet as an ephemeral node tagged `TS_DEPLOY_TAG` (default `tag:keycloak-deploy`);
   2. writes `.env` from the GitHub secrets and variables;
   3. if the server has no database yet (`<deployPath>/postgres` missing), or
      `forceRestoreLatest=true`, copies the latest backup from S3 to the server
      (see [Restoring](#restoring));
   4. uploads `docker-compose.yml`, `deploy.sh`, `.env`, `traefik/keycloak.yml`; runs
      `deploy.sh --bootstrap` (installs Docker), logs the server in to the private ECR with a
      short-lived token from the runner, runs `deploy.sh`, then logs the server out again.

Database migrations run automatically when the new Keycloak starts. They cannot be undone, so
check that a recent backup exists in S3 before deploying a new Keycloak version.

## One-time setup

### Server (blank machine)

Any Ubuntu/Debian machine with ports 80 and 443 open to the internet, and a DNS `A` record for
`KEYCLOAK_DOMAIN` pointing at it. Docker is installed by the first deploy.

Install Tailscale with Tailscale SSH and the server tag:

```sh
curl -fsSL https://tailscale.com/install.sh | sh
sudo tailscale up --ssh --advertise-tags=tag:keycloak-server
```

The SSH user (`KEYCLOAK_SSH_USER`) must be root or have passwordless `sudo`.

### Tailscale policy

```jsonc
"tagOwners": {
  "tag:keycloak-deploy": ["autogroup:admin"],
  "tag:keycloak-server": ["autogroup:admin"]
},
"ssh": [
  // GitHub Actions deploys
  { "action": "accept", "src": ["tag:keycloak-deploy"], "dst": ["tag:keycloak-server"], "users": ["<KEYCLOAK_SSH_USER>"] }
]
```

Also make sure your own devices may reach `tag:keycloak-server` on port 8888 (Dozzle).
Create an OAuth client (Settings → OAuth clients) with the `auth_keys` write scope for
`tag:keycloak-deploy`: that is `TS_OAUTH_CLIENT_ID` / `TS_OAUTH_SECRET`.

### AWS

1. A private ECR repository `keycloak` in `AWS_REGION`, and an ECR Public repository
   `keycloak/keycloak-backup` (us-east-1; it holds only Postgres tools and `backup.sh`).
2. An S3 bucket for backups. Add a lifecycle rule on `<S3_PREFIX>/` to expire old
   timestamped dumps (e.g. after 30 days); `latest/` is overwritten on every backup.
3. Two IAM users, with these policies.

Build and deploy (`DEPLOY_AWS_*`: pushes both images, gives the server a pull token, and
reads the latest backup when a deploy restores, like srdm):

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": [
        "ecr-public:BatchCheckLayerAvailability", "ecr-public:CompleteLayerUpload",
        "ecr-public:DescribeImages", "ecr-public:DescribeRepositories",
        "ecr-public:InitiateLayerUpload", "ecr-public:PutImage", "ecr-public:UploadLayerPart"
      ],
      "Resource": "arn:aws:ecr-public::<AWS_ACCOUNT_ID>:repository/keycloak/keycloak-backup"
    },
    {
      "Effect": "Allow",
      "Action": [
        "ecr:BatchCheckLayerAvailability", "ecr:BatchGetImage", "ecr:CompleteLayerUpload",
        "ecr:GetDownloadUrlForLayer", "ecr:InitiateLayerUpload", "ecr:PutImage", "ecr:UploadLayerPart"
      ],
      "Resource": "arn:aws:ecr:<AWS_REGION>:<AWS_ACCOUNT_ID>:repository/keycloak"
    },
    {
      "Effect": "Allow",
      "Action": ["ecr:GetAuthorizationToken", "ecr-public:GetAuthorizationToken", "sts:GetServiceBearerToken"],
      "Resource": "*"
    },
    { "Effect": "Allow", "Action": "s3:GetObject", "Resource": "arn:aws:s3:::<S3_BUCKET>/<S3_PREFIX>/*" },
    { "Effect": "Allow", "Action": "s3:ListBucket", "Resource": "arn:aws:s3:::<S3_BUCKET>" }
  ]
}
```

`s3:ListBucket` makes a missing backup answer "404 Not Found" instead of "403 Forbidden", so the
deploy can tell "no backup yet" (start empty) from "no access" (stop).

Backups (`S3_AWS_*`, used only by the backup container on the server):

```json
{
  "Version": "2012-10-17",
  "Statement": [
    { "Effect": "Allow", "Action": "s3:PutObject", "Resource": "arn:aws:s3:::<S3_BUCKET>/<S3_PREFIX>/*" }
  ]
}
```

### GitHub secrets

| Secret | Used by | What |
|---|---|---|
| `SUBMODULES_TOKEN` | build | Fine-grained token, read-only "Contents" on `keycloak-email-2fa` and `keycloak-theme` |
| `DEPLOY_AWS_ACCESS_KEY_ID`, `DEPLOY_AWS_SECRET_ACCESS_KEY` | build, build-backup, deploy | ECR push/pull, and reading the backup to restore |
| `AWS_ACCOUNT_ID`, `AWS_REGION` | build, deploy | Private ECR registry (`<AWS_ACCOUNT_ID>.dkr.ecr.<AWS_REGION>.amazonaws.com`) |
| `PUBLIC_ECR_REGISTRY_ALIAS` | build-backup, deploy | ECR Public alias |
| `TS_OAUTH_CLIENT_ID`, `TS_OAUTH_SECRET` | deploy | Tailscale OAuth client |
| `KEYCLOAK_SERVER_TS_HOST` | deploy | Server's tailnet IP or MagicDNS name |
| `KEYCLOAK_SSH_USER` | deploy | SSH user on the server |
| `S3_AWS_ACCESS_KEY_ID`, `S3_AWS_SECRET_ACCESS_KEY` | deploy | Backup container's upload key (written to the server's `.env`) |
| `S3_AWS_DEFAULT_REGION` | deploy | Bucket region (default `AWS_REGION`) |
| `S3_BUCKET`, `S3_PREFIX` | deploy | Backup location (prefix default `keycloak`) |
| `POSTGRES_PASSWORD` | deploy | Optional, default `keycloak`. Postgres is reachable only inside the Docker network. Applied only when the database is first created: changing it later breaks Keycloak's connection |
| `KEYCLOAK_ADMIN_PASSWORD` | deploy | Admin password, only used if the database has no admin yet |

### GitHub variables

| Variable | Default | What |
|---|---|---|
| `KEYCLOAK_DOMAIN` | (required) | e.g. `auth.example.com` |
| `ACME_EMAIL` | (required) | Let's Encrypt account email |
| `POSTGRES_DB`, `POSTGRES_USER` | `keycloak` | Database name and user |
| `KEYCLOAK_ADMIN` | `admin` | Bootstrap admin user name |
| `BACKUP_INTERVAL_SECONDS` | `21600` | Backup interval (6 hours) |
| `TS_DEPLOY_TAG` | `tag:keycloak-deploy` | Tailscale tag of the deploy runner |
| `BACKUP_TAG` | `1.0.0` | Tag of the `keycloak-backup` image to deploy |

## First deploy onto a new machine

1. Run **Build Backup Image** and **Build & Push Keycloak Image**.
2. Put the initial database in S3 at `<S3_PREFIX>/latest/` (see [Restoring](#restoring)).
   The current prod export (gzipped `pg_dump` custom format) can go there as is:
   `aws s3 cp prod.sql.gz s3://<S3_BUCKET>/<S3_PREFIX>/latest/keycloak-db-latest.sql.gz`
3. Run **Deploy Keycloak** with the default inputs.
4. After it finishes, in the admin console: Authentication → **custom browser** →
   **Conditional 2FA**: add **Email OTP (No Enrollment)** as *Alternative* and delete the
   old **Email OTP** step (only needed once, when coming from the old email OTP plugin).

Later deploys restore nothing: the server keeps its database in `<deployPath>/postgres`.
Once the first `.sql` backup is in `latest/`, the `.sql.gz` is no longer used and can be deleted.

## Backups

The `backup` container dumps the database when it starts and then every
`BACKUP_INTERVAL_SECONDS`, in the same format and layout as srdm (plain SQL,
`pg_dump --format=plain --no-owner --no-privileges`):

- `s3://<S3_BUCKET>/<S3_PREFIX>/YYYY-MM/DD-HHMMSS/keycloak-db-DD-HHMMSS.sql` (point in time)
- `s3://<S3_BUCKET>/<S3_PREFIX>/latest/keycloak-db-latest.sql` (overwritten each time)

A dump under 100 KB is not uploaded, so a broken dump never replaces `latest/`. Check the
backups in the backup container's logs (Dozzle) or with `aws s3 ls`.

The backup image uses the same PostgreSQL release as the server (`postgres:16.15`): a newer
`pg_dump` writes SQL (`\restrict`) that an older `psql` rejects. Bump both together.

## Restoring

The deploy workflow restores when the server has no database, or when
`forceRestoreLatest=true` (this **replaces** the server's database). It takes the first of
these that exists:

1. `<S3_PREFIX>/latest/keycloak-db-latest.sql` (what the backup container writes)
2. `<S3_PREFIX>/latest/keycloak-db-latest.sql.gz` (the initial prod export)

If neither exists, Keycloak starts with an empty database.

`deploy.sh` detects the format from the content: plain SQL or `pg_dump` custom format, each
either as is or gzipped. It refuses a file under 10 KB, so a failed download never wipes the
database. Owners and grants in the dump are ignored, so it may come from a server with other
database user names. Keycloak's cluster membership table is cleared after a restore.

To restore an older point in time, copy that timestamped `.sql` over `latest/keycloak-db-latest.sql`
and deploy with `forceRestoreLatest=true`.

To convert a custom-format export to plain SQL by hand:

```sh
gzip -dc prod.sql.gz | docker run -i --rm postgres:16.15 pg_restore --no-owner --no-acl -f - > keycloak-db-latest.sql
```

## Logs (Dozzle)

`http://<server tailnet name>:8888` from any device on the tailnet: live logs of every
container, with search. Dozzle is not behind Traefik: Docker publishes it on the server's
Tailscale IP only (`DOZZLE_BIND_IP`, set by `deploy.sh` from `tailscale ip -4`), so it is never
reachable from the internet. If Tailscale is missing at deploy time it binds to 127.0.0.1.

## Local development

```sh
git submodule update --init --recursive
docker compose build keycloak          # or: scripts/build-providers.sh for just the jars
```

Pushing to `main` deploys nothing: deploys are started by hand from the Actions tab.
