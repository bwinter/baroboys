# VM Control Cloud Run Service

The VM-control service is a Cloud Run service that can inspect and start
configured VM instances. It is intentionally separate from the per-game Terraform
workspaces: Terraform creates and destroys VMs, while this service starts existing
stopped instances.

## Setup

`make bootstrap` includes the VM-control bootstrap. It is idempotent and:

- Enables the required Cloud Run, Cloud Build, Artifact Registry, Compute Engine,
  IAM, and Cloud Tasks APIs.
- Creates the `vm-control` runtime service account.
- Creates or updates the project-level `vmController` custom role.
- Grants the service account permission to inspect and start instances.
- Creates the `vm-control` Cloud Tasks queue with bounded retries.
- Deploys the initial Cloud Run revision.

The service is publicly reachable (`--allow-unauthenticated`) so Discord can call
it. That makes Cloud Run's own invoker check accept everyone, so each route
authenticates its callers itself:

- `/discord/interactions`: every Discord request must pass Ed25519 signature
  validation and match the configured guild and control channel. `/status` and
  `/start` return Discord's deferred-response acknowledgement immediately; Cloud
  Tasks performs the slow Compute Engine call and edits the original Discord
  response. Discord allows 3 seconds for that acknowledgement and a cold start
  used to spend about that long importing Google's client libraries, so the
  app imports them lazily and sends the acknowledgement before the task is
  queued; the queueing runs on a thread. That thread needs CPU after the
  response, which is why the service is deployed with `--no-cpu-throttling`.
  An idle instance still shuts down within 15 minutes of its last request;
  that idle time is billed, inside the free 240,000 vCPU-seconds a month
  (<https://cloud.google.com/run/pricing>).
- `/discord/tasks`: only accepts a Cloud Tasks OIDC token from the `vm-control`
  service account.
- `/v1/...` (manual invocation, below): requires a Google identity token for an
  account in `VM_CONTROL_OPERATOR_EMAILS`. The deploy script sets that to the
  deploying account; export it with `;`-separated emails before deploying to
  allow others. With the variable unset the routes reject everyone. The token's
  audience must be the gcloud CLI's OAuth client, which is what
  `gcloud auth print-identity-token` issues for a user account; export
  `VM_CONTROL_OPERATOR_AUDIENCE` before deploying to accept a different one (a
  service account's audience-restricted token, for example). Both variables go
  through the deploy script: it replaces every variable on the service, so a
  value set on the service by hand does not survive the next deploy.

## Manual invocation

List configured VM states:

```bash
make vm-control-invoke ACTION=status
```

Start a stopped VM instance:

```bash
make vm-control-invoke ACTION=start INSTANCE=valheim
```

Possible responses include `starting`, `already_running`, `NOT_DEPLOYED`, and
`another_instance_active`. A destroyed VM is reported as not deployed; this
service does not run Terraform.

## Deploying changes

After changing `cloud_run/vm_control/`, deploy a new revision with:

```bash
make vm-control-deploy
```

The deploy script passes the Discord public key and allowed guild/channel pairs
from
`scripts/tools/discord/config.sh`. Locations use the format
`guild_id:channel_id;guild_id:channel_id`, allowing one service to support multiple
Discord servers or channels. It also passes `VM_ADMIN_URL`, the human-facing admin
page URL linked in Discord responses. Override this configuration when using a
different DuckDNS hostname or admin endpoint. The public key and admin URL are not
secrets. `DISCORD_ADMIN_CONTACT` (same file) is who the bot tells players to ask when
no game server exists, which is the normal state between sessions: a name, or a
Discord mention such as `<@user-id>`.

The Discord bot token is stored separately from the VM-control service:

```bash
make secret-set-discord-bot-token
```

Register the development commands with the bot token:

```bash
make discord-register-commands
```

The commands are guild-scoped so updates appear immediately. The bot token is
read from Secret Manager and is not passed to Cloud Run.

The initial Discord interface is intentionally single-server: `/status` and
`/start` automatically target the only deployed VM. The underlying VM-control
API remains instance-aware for manual use and future multi-game support.

Inspect queued tasks and retry attempts with:

```bash
gcloud tasks tasks list --queue=vm-control --location=us-west1
```
