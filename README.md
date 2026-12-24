# Infrastructure Automation for Game Servers

This project automates the hosting of game servers (currently works for VRising, Barotrauma and Valheim).

A design priority was low cost, ideally 0 when unused. To that end, this repo saves all state (essentially) to GitHub — allowing `terraform destroy` to purge GCP down to a near 0 cost.

Tech Stack tl;dr is: GCP, Packer, Terraform, and Bash. (+ Steam, and a few linux tools)

There is a small admin console for managing the server and accessing the logs. It was designed to give limited admin control and debugging details without needing technical skills.

---

## 🧰 Requirements

- Terraform
    ```shell
    brew tap hashicorp/tap
    brew install hashicorp/tap/terraform
    ```
- Packer
    ```shell
    brew tap hashicorp/tap
    brew install hashicorp/tap/packer
    ```
- Google Cloud SDK (`gcloud`) (see [docs/setup/installing-gcloud.md](docs/setup/installing-gcloud.md) for help installing)
- A valid GCP project (e.g., `europan-world`)
- GitHub project (e.g. `baroboys`)
- `direnv` (see .envrc for configuration)

---

## 🚀 Getting Started

1. **First time?** See the [Cold Boot Guide](docs/setup/cold-boot.md) — prerequisites, ordering, troubleshooting.

2. **Already set up?** See [Step-by-Step Setup](#-step-by-step-setup) below for the quick path.

3. **Runtime Debugging** — [docs/usage/troubleshooting.md](./docs/usage/troubleshooting.md)

---

## 🚀 Step-by-Step Setup

### 1. Fork this repo and then clone it

```bash
git clone git@github.com:<YOUR_USER>/<YOUR_FORK>.git
```

---

### 2. Bootstrap GCP infrastructure

Ensure you are authenticated as a project owner:

```bash
gcloud auth application-default login
gcloud config set project <YOUR_PROJECT>
````

This creates the Terraform state bucket, runtime service account, and shared
static game-server IP. It is safe to run again in the same project.

```bash
make bootstrap
```

- See [`docs/setup/cold-boot.md`](docs/setup/cold-boot.md) for the full setup flow.
- See [`docs/setup/gcp-service-accounts.md`](docs/setup/gcp-service-accounts.md) for IAM details.

---

### 3. Create secrets

Set the shared password for game servers, admin panel, and RCON:

```bash
make secret-set-password
```

Store the DuckDNS token used by the local Terraform apply workflow to update
`baroboys.duckdns.org`:

```bash
make secret-set-duckdns-token
```

Create the GitHub deploy key so the VM can clone this repo (requires `gh` CLI):

```bash
make secret-set-deploy-key
```

A fourth secret, the Discord bot token (`make secret-set-discord-bot-token`), is only
needed to register Discord commands; see [`docs/setup/vm-control.md`](docs/setup/vm-control.md).

---

### 4. Build all packer images

```bash
make build
```

* Installs dependencies and enables services that run on boot.
    * (see `scripts/dependencies` and `scripts/services`)
    * Steam, Wine, Xvfb, and their dependencies
    * Some helpful server side command line tools. e.g., curl, wget, etc.
    * Install GCP monitoring packages.
* (Note that this builds images for all games. See Makefile `help` for more fine-grained control.)

---

### 5. Apply Terraform to create the VM and start the game server

```bash
make terraform-apply-<Game>
```

* Replace `<Game>` with `VRising`, `Barotrauma`, or `Valheim`.
* This boots the game VM in its own Terraform workspace.
* All games use the shared static IP reserved during bootstrap. Only one game VM can be attached to it at a time.
* The server shuts down after 60 minutes of inactivity (CPU at or below the idle threshold), saving the game automatically.
* To restart: `make game-start-<Game>`
* To grant others the ability to start the server: `make iam-add-admin`
* To get the admin panel URL: `make admin-url-<Game>`

---

### 6. (Optional) Destroy the instance when done

```bash
make destroy              # all games
make terraform-destroy-<Game>  # one game
```

---

### 7. See Makefile help for more options

```bash
make help
```

---

## 🛠️ Debugging

| Goal              | Command                                                                            |
|-------------------|------------------------------------------------------------------------------------|
| View startup logs | `gcloud compute instances get-serial-port-output <MACHINE_NAME> --zone=us-west1-b` |
| View service logs | `make admin-logs-<GAME>`                                                           |

---

## 📦 Repo Structure

- **General Documentation** (`/docs`)
    - Setup and usage instructions
    - [`docs/design.md`](docs/design.md) — design philosophy and mental models
    - [`docs/architecture.md`](docs/architecture.md) — full system architecture reference
    - [`docs/known-issues.md`](docs/known-issues.md) — known bugs and gaps
    - [`docs/admin/using_admin.md`](docs/admin/using_admin.md) — admin panel usage guide

- **Bootstrapping** (`/bootstrap`)
    - Sets up service accounts, the Terraform state bucket, and the shared static IP.

- **VM Image** (`/packer`)
    - Installs dependencies and enables services that run on boot.

- **Infrastructure** (`/terraform`)
    - Provisions VMs, setup firewall rules, etc.

- **Gameserver Setup and Execution** (`/scripts`)
    - Installers / updaters for environment dependencies
    - Services that support the game's server
    - Misc tools for debugging and development

- **Barotrauma State & Mods** (`/Barotrauma`)
    - Contains saved games, mod files, and game server config

- **VRising State & Mods** (`/VRising`)
    - Contains saved games and game server config

- **Valheim State** (`/Valheim`)
    - Contains the saved world and the admin, ban and permitted lists

- **Discord / VM control** (`/cloud_run`)
    - Cloud Run service that reports on and starts a stopped game VM from Discord

---

## License

This project is licensed under the [Polyform Small Business License](https://polyformproject.org/licenses/small-business/1.0.0/).

- ✅ Free for personal, educational use
- ❌ Commercial use by larger companies requires a commercial license

If you're a business that would like to use this project, please contact me at [bwinter.sc81@gmail.com].
