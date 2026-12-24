# 🧪 Nginx Log Access Troubleshooter

Having trouble accessing your admin logs at `http://<your-ip>:8080/api/logs/game.log`?

Start here:

---

## 📄 1. Inspect Nginx Error Logs

SSH into the VM and check:

```bash
/usr/bin/sudo tail -n 50 /var/log/nginx/error.log
```

Look for messages like:

* `Permission denied`
* `user "vrising" was not found`
* `open() failed`
* `404 Not Found`

---

## ✅ 2. Confirm Nginx is Running

```bash
/usr/bin/sudo systemctl status nginx
```

If it's not running:

```bash
/usr/bin/sudo systemctl start nginx
```

Or to apply config changes:

```bash
/usr/bin/sudo systemctl reload nginx
```

---

## 🔐 3. Check .htpasswd Permissions

Error:

```text
open() "/etc/nginx/.htpasswd" failed (13: Permission denied)
```

Fix it. The file holds password hashes, so keep it to root and Nginx's `www-data` group
rather than opening it to everyone; this is what `nginx/refresh.sh` sets at boot:

```bash
/usr/bin/sudo chown root:www-data /etc/nginx/.htpasswd
/usr/bin/sudo chmod 640 /etc/nginx/.htpasswd
```

---

## 👤 4. Check the Login Name Exists

Error:

```text
user "<name>" was not found in "/etc/nginx/.htpasswd"
```

The login is the active world/save name (for example `Donaldsheim`); `admin` also works.
View the names in the file:

```bash
/usr/bin/sudo cut -d: -f1 /etc/nginx/.htpasswd
```

The file is derived from `server-password` at boot by `nginx/refresh.sh`. To rebuild it the
same way:

```bash
/usr/bin/sudo systemctl restart admin-server-refresh.service
```

Or by hand:

```bash
ADMIN_USERNAME="<active-world-name>"
PASSWORD=$(gcloud secrets versions access latest --secret=server-password)
sudo htpasswd -cbB /etc/nginx/.htpasswd "$ADMIN_USERNAME" "$PASSWORD"
sudo htpasswd -bB /etc/nginx/.htpasswd admin "$PASSWORD"
sudo systemctl reload nginx
```

---

## 🌍 5. Confirm Logs Are Reachable

Visit:

```text
http://<your-ip>:8080/api/logs/game.log
```

Nginx does not read the log files itself: it proxies `/api/` to the Flask admin server,
which runs as `bwinter_sc81`, the owner of `/var/log/baroboys`. So an error here is an
admin-server problem, not a file-permission one. Check the service and its own log:

```bash
/usr/bin/sudo systemctl status admin-server-startup.service
tail -n 50 /var/log/baroboys/admin_server.log
```

---

> ℹ️ Once fixed, log files like `game.log` will be browsable via a web browser
> with Basic Auth.
