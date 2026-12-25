# GitHub SSH Deploy Key — Manual Setup

> **Prefer `make secret-set-deploy-key`** — it automates all three steps below.
> This doc is the manual fallback if the `gh` CLI isn't available.

---

## 1. Generate SSH Key Pair

```bash
ssh-keygen -t ecdsa -b 521 -C "vm-github-access" -f github-deploy-key -N ""
```

⚠️ **Do not commit the private key to source control.**

---

## 2. Add the Public Key to GitHub

* Go to your GitHub repository → **Settings** → **Deploy Keys**
* Click **Add deploy key**
* Paste in the contents of `github-deploy-key.pub`
* Grant **write** access (needed for git push on shutdown)

---

## 3. Store the Private Key in Secret Manager

```bash
# First time only: the second command alone adds a new version to an existing secret.
gcloud secrets create github-deploy-key --replication-policy=automatic
gcloud secrets versions add github-deploy-key --data-file=github-deploy-key
```

Then delete `github-deploy-key` and `github-deploy-key.pub` from your machine.

---

## Replacing the key

Run `make secret-set-deploy-key` (or the steps above). The VM reads the latest secret version at
its next boot. After a boot and a shutdown push have worked, remove the older deploy key under the
repository's **Settings** → **Deploy Keys** and disable the older secret version.

---

## Notes

* This is a **deploy key on this repository only**. Do not add it to your GitHub account: an
  account key can read and write every repository you can.
* The `vm-runtime` service account has
  `roles/secretmanager.secretAccessor` — it can read this secret at boot.
* The key is retrieved by `refresh_repo.sh` on every boot; the VM uses it to pull and to push saves.
* Disk images built by Packer also hold a copy of the key that was current at build time. Boot
  overwrites it; removing the key from GitHub makes the copy useless.
