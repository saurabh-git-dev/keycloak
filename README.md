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
| `.github/workflows/build.yml` | Builds and pushes the `keycloak` and `keycloak-backup` images to ECR Public. |
| `.github/workflows/deploy.yml` | Deploys to the server over Tailscale SSH. |

## How a deploy works

1. **Build & Push Images to ECR** (`build.yml`, run by hand) builds both images and pushes them
   to `public.ecr.aws/<ECR_REGISTRY_ALIAS>/keycloak:<tag>` and `.../keycloak-backup:<tag>`.
2. **Deploy Keycloak** (`deploy.yml`, run by hand):
   1. joins the tailnet as an ephemeral node tagged `tag:keycloak-deploy`;
   2. writes `.env` from the GitHub secrets and variables;
   3. if the server has no database yet (`<deploy_path>/postgres` missing), or `force_restore=true`,
      downloads a dump from S3 and uploads it to the server (see [Restoring](#restoring));
   4. uploads `docker-compose.yml`, `deploy.sh`, `.env`, `traefik/keycloak.yml` and runs `deploy.sh`.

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

1. ECR Public repositories `keycloak` and `keycloak-backup` (us-east-1). The images are
   public: they contain Keycloak, the theme and the plugin, never configuration or data.
2. An S3 bucket for backups. Add a lifecycle rule on `<S3_PREFIX>/` to expire old
   timestamped dumps (e.g. after 30 days); `latest/` is overwritten on every backup.
3. Two IAM users, with these policies.

Build (`DEPLOY_AWS_*`):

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
      "Resource": [
        "arn:aws:ecr-public::<AWS_ACCOUNT_ID>:repository/keycloak",
        "arn:aws:ecr-public::<AWS_ACCOUNT_ID>:repository/keycloak-backup"
      ]
    },
    { "Effect": "Allow", "Action": ["ecr-public:GetAuthorizationToken", "sts:GetServiceBearerToken"], "Resource": "*" }
  ]
}
```

Backup and restore (`S3_AWS_*`, used by the deploy workflow and the backup container):

```json
{
  "Version": "2012-10-17",
  "Statement": [
    { "Effect": "Allow", "Action": ["s3:GetObject", "s3:PutObject"], "Resource": "arn:aws:s3:::<S3_BUCKET>/*" },
    { "Effect": "Allow", "Action": "s3:ListBucket", "Resource": "arn:aws:s3:::<S3_BUCKET>" }
  ]
}
```

If the initial dump lives under another prefix of the bucket, `<S3_BUCKET>/*` covers it;
otherwise add its path to the `GetObject` resource.

### GitHub secrets

| Secret | Used by | What |
|---|---|---|
| `SUBMODULES_TOKEN` | build | Fine-grained token, read-only "Contents" on `keycloak-email-2fa` and `keycloak-theme` |
| `DEPLOY_AWS_ACCESS_KEY_ID`, `DEPLOY_AWS_SECRET_ACCESS_KEY` | build | ECR push user |
| `ECR_REGISTRY_ALIAS` | build, deploy | ECR Public alias |
| `TS_OAUTH_CLIENT_ID`, `TS_OAUTH_SECRET` | deploy | Tailscale OAuth client |
| `KEYCLOAK_SERVER_TS_HOST` | deploy | Server's tailnet IP or MagicDNS name |
| `KEYCLOAK_SSH_USER` | deploy | SSH user on the server |
| `S3_AWS_ACCESS_KEY_ID`, `S3_AWS_SECRET_ACCESS_KEY`, `S3_AWS_DEFAULT_REGION` | deploy | Backup/restore user |
| `S3_BUCKET`, `S3_PREFIX` | deploy | Backup location (prefix default `keycloak`) |
| `POSTGRES_PASSWORD` | deploy | Database password (any strong value; set once, keep it) |
| `KEYCLOAK_ADMIN_PASSWORD` | deploy | Admin password, only used if the database has no admin yet |

### GitHub variables

| Variable | Default | What |
|---|---|---|
| `KEYCLOAK_DOMAIN` | (required) | e.g. `auth.example.com` |
| `ACME_EMAIL` | (required) | Let's Encrypt account email |
| `POSTGRES_DB`, `POSTGRES_USER` | `keycloak` | Database name and user |
| `KEYCLOAK_ADMIN` | `admin` | Bootstrap admin user name |
| `BACKUP_INTERVAL_SECONDS` | `21600` | Backup interval (6 hours) |

## First deploy onto a new machine

1. Run **Build & Push Images to ECR**.
2. Upload the initial database dump to the S3 bucket (any key).
3. Run **Deploy Keycloak** with `restore_s3_key` set to that key.
4. After it finishes, in the admin console: Authentication → **custom browser** →
   **Conditional 2FA**: add **Email OTP (No Enrollment)** as *Alternative* and delete the
   old **Email OTP** step (only needed once, when coming from the old email OTP plugin).

Later deploys need no restore inputs: the server keeps its database in `<deploy_path>/postgres`.

## Backups

The `backup` container dumps the database when it starts and then every
`BACKUP_INTERVAL_SECONDS`:

- `s3://<S3_BUCKET>/<S3_PREFIX>/YYYY-MM/DD-HHMMSS/keycloak-db-<ts>.dump` (point in time)
- `s3://<S3_BUCKET>/<S3_PREFIX>/latest/keycloak-db-latest.dump` (overwritten each time)

Check them in the backup container's logs (Dozzle) or with `aws s3 ls`.

## Restoring

The deploy workflow restores when the server has no database, or when `force_restore=true`
(this **replaces** the server's database). It uses `restore_s3_key`, or by default
`<S3_PREFIX>/latest/keycloak-db-latest.dump`. With no dump and no database the deploy stops,
unless `allow_empty_db=true` (a brand-new Keycloak).

Accepted dump formats, each either as is or gzipped:

- `pg_dump` custom format (`pg_dump -Fc`), what the backup container writes;
- plain SQL (`pg_dump` default output).

Owners and grants in the dump are ignored, so it may come from a server with other database
user names. Keycloak's cluster membership table is cleared after a restore.

## Logs (Dozzle)

`http://<server tailnet name>:8888` from any device on the tailnet: live logs of every
container, with search. It listens on the server's Tailscale address only, never publicly.

## Local development

```sh
git submodule update --init --recursive
docker compose build keycloak          # or: scripts/build-providers.sh for just the jars
```

Pushing to `main` deploys nothing: deploys are started by hand from the Actions tab.
