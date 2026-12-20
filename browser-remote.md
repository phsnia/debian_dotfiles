# Remote Browser

Ubuntu / Debian server → Brave → Xpra → HTML5 → Tailscale Serve → your browser.

Supports Debian-based systems (Ubuntu, Debian). Shortcut for every step below:
`./remote-browser.sh` (idempotent; `SKIP_SERVE=1` skips step 4, `XPRA_REPO=0` never adds the xpra.org repo).

## 1. Install

Base packages (both distros):

```bash
sudo apt update
sudo apt install -y xvfb xauth dbus-x11 fonts-liberation curl ca-certificates openssl
```

Xpra — check whether your release packages it:

```bash
apt-cache policy xpra
```

- **Ubuntu**: usually available, `sudo apt install -y xpra`.
- **Debian 13 (trixie) and others where `Candidate: (none)`**: add the official
  xpra.org repo first (see https://github.com/Xpra-org/xpra/wiki/Download):

  ```bash
  codename=$(. /etc/os-release && echo "$VERSION_CODENAME")
  sudo curl -fsSLo /usr/share/keyrings/xpra.asc https://xpra.org/xpra.asc
  printf 'Types: deb\nURIs: https://xpra.org\nSuites: %s\nComponents: main\nSigned-By: /usr/share/keyrings/xpra.asc\n' "$codename" \
    | sudo tee /etc/apt/sources.list.d/xpra.sources >/dev/null
  sudo apt update && sudo apt install -y xpra
  ```

Brave (skip if `brave-browser` is already installed):

```bash
sudo install -d -m 0755 /etc/apt/keyrings
curl -fsSL https://brave-browser-apt-release.s3.brave.com/brave-browser-archive-keyring.gpg \
  | sudo tee /etc/apt/keyrings/brave-browser-archive-keyring.gpg >/dev/null
echo "deb [signed-by=/etc/apt/keyrings/brave-browser-archive-keyring.gpg] https://brave-browser-apt-release.s3.brave.com/ stable main" \
  | sudo tee /etc/apt/sources.list.d/brave-browser-release.list
sudo apt update && sudo apt install -y brave-browser
```

## 2. Account and password

```bash
sudo useradd -m -d /srv/remote-browser -s /usr/sbin/nologin remote-browser
sudo install -d -m 0700 -o remote-browser -g remote-browser /srv/remote-browser/profile
sudo install -d -m 0755 /etc/xpra   # must be traversable by remote-browser
openssl rand -base64 24 | tr -d '\n' | sudo tee /etc/xpra/password.txt >/dev/null
sudo chown remote-browser:remote-browser /etc/xpra/password.txt
sudo chmod 0400 /etc/xpra/password.txt
```

No trailing newline in the password file — Xpra reads it verbatim.

## 3. Service

`/etc/systemd/system/remote-browser.service`:

```ini
[Unit]
Description=Remote browser (Xpra + Brave)
After=network-online.target
Wants=network-online.target

[Service]
User=remote-browser
Group=remote-browser
Environment=HOME=/srv/remote-browser
Environment=XDG_RUNTIME_DIR=/run/xpra
RuntimeDirectory=xpra
RuntimeDirectoryMode=0700
ExecStart=/usr/bin/xpra start :100 \
  --daemon=no \
  --xvfb="Xvfb -screen 0 1920x1080x24 -nolisten tcp" \
  --bind-tcp=127.0.0.1:14500,auth=file:filename=/etc/xpra/password.txt \
  --html=on \
  --start="brave-browser --user-data-dir=/srv/remote-browser/profile --password-store=basic --no-first-run --no-default-browser-check --disable-gpu"
Restart=always

[Install]
WantedBy=multi-user.target
```

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now remote-browser
journalctl -u remote-browser -f
```

## 4. HTTPS on the tailnet

```bash
sudo tailscale serve --bg --https=443 http://127.0.0.1:14500
tailscale serve status
```

MagicDNS and HTTPS certificates must be enabled in the Tailscale admin console (DNS page); otherwise `serve` fails.

## 5. Connect

Open `https://<host>.<tailnet>.ts.net/` in Chrome, Safari, or Firefox. Password:

```bash
sudo cat /etc/xpra/password.txt
```

Close the tab any time; Brave keeps running and the next visit reattaches.

## Rules

- Bind Xpra to `127.0.0.1` only, never `0.0.0.0`.
- Never use `tailscale funnel`; Serve is tailnet-only.
- The profile holds live cookies and logins: keep it `0700`, encrypt backups.
- Brave has full host network access. Treat the server as a browsing sandbox, not a vault.

## If it breaks

| Symptom | Fix |
|---|---|
| Blank page / 502 | `ss -ltnp \| grep 14500`; check `journalctl -u remote-browser` |
| Refused over tailnet | `tailscale serve status`, re-run the serve command |
| Password rejected | Newline in `/etc/xpra/password.txt`, or `/etc/xpra` is 0700 (log says "password file is missing"): `sudo chmod 0755 /etc/xpra` |
| `Unable to locate package xpra` | Debian: add the xpra.org repo (step 1) |
| `Address already in use` on 14500 | Debian's xpra package ships `xpra.socket`: `sudo systemctl disable --now xpra.socket xpra.service && sudo systemctl mask xpra.socket xpra.service` |
| Brave won't start | Missing `dbus-x11`, or stale `SingletonLock` in the profile |
| Slow / blurry | `xpra control :100 encoding webp`, then `quality 75` |
