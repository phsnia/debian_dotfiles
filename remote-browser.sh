#!/usr/bin/env bash
set -euo pipefail

# Bootstrap the remote browser from browser-remote.md:
#   Brave -> Xpra (HTML5) -> Tailscale Serve -> your browser
# Debian/Ubuntu. Run as your normal user (uses sudo) or as root.
#
# Env:
#   SKIP_SERVE=1   don't configure `tailscale serve`
#   XPRA_REPO=0    never add the xpra.org apt repo (fail if xpra is missing)

if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then SUDO=""; else SUDO="sudo"; fi

log() { printf '\n==> %s\n' "$*"; }
warn() { printf '\n[warn] %s\n' "$*" >&2; }
have() { command -v "$1" >/dev/null 2>&1; }

RB_USER=remote-browser
RB_HOME=/srv/remote-browser
PW_FILE=/etc/xpra/password.txt
UNIT=/etc/systemd/system/remote-browser.service
XPRA_PORT=14500

command -v apt-get >/dev/null || { echo "apt-based systems only" >&2; exit 1; }

# --- 1. Install ---------------------------------------------------------
install_packages() {
  log "Installing Xvfb and helpers"
  $SUDO apt-get update
  $SUDO apt-get install -y xvfb xauth dbus-x11 fonts-liberation curl ca-certificates openssl

  if ! have xpra; then
    if ! apt-cache policy xpra | grep -q 'Candidate: [^(]'; then
      if [[ "${XPRA_REPO:-1}" == "0" ]]; then
        echo "xpra is not in your apt sources and XPRA_REPO=0" >&2; exit 1
      fi
      add_xpra_repo
    fi
    log "Installing xpra"
    $SUDO apt-get install -y xpra
  fi

  if ! have brave-browser; then
    log "Installing Brave"
    $SUDO install -d -m 0755 /etc/apt/keyrings
    curl -fsSL https://brave-browser-apt-release.s3.brave.com/brave-browser-archive-keyring.gpg \
      | $SUDO tee /etc/apt/keyrings/brave-browser-archive-keyring.gpg >/dev/null
    echo "deb [signed-by=/etc/apt/keyrings/brave-browser-archive-keyring.gpg] https://brave-browser-apt-release.s3.brave.com/ stable main" \
      | $SUDO tee /etc/apt/sources.list.d/brave-browser-release.list >/dev/null
    $SUDO apt-get update
    $SUDO apt-get install -y brave-browser
  else
    log "Brave already installed"
  fi
}

add_xpra_repo() {
  # xpra is not packaged in Debian 13; use the official xpra.org repo.
  local codename
  codename="$(. /etc/os-release && echo "${VERSION_CODENAME:-}")"
  [[ -n "$codename" ]] || { echo "cannot detect distro codename" >&2; exit 1; }
  log "Adding xpra.org apt repo for ${codename} (https://github.com/Xpra-org/xpra/wiki/Download)"
  $SUDO curl -fsSLo /usr/share/keyrings/xpra.asc https://xpra.org/xpra.asc
  $SUDO tee /etc/apt/sources.list.d/xpra.sources >/dev/null <<EOF
Types: deb
URIs: https://xpra.org
Suites: ${codename}
Components: main
Signed-By: /usr/share/keyrings/xpra.asc
EOF
  $SUDO apt-get update
}

# --- 2. Account and password -------------------------------------------
setup_account() {
  log "Creating ${RB_USER} account"
  id "$RB_USER" >/dev/null 2>&1 || \
    $SUDO useradd -m -d "$RB_HOME" -s /usr/sbin/nologin "$RB_USER"
  $SUDO install -d -m 0700 -o "$RB_USER" -g "$RB_USER" "$RB_HOME/profile"
  # Must be traversable by ${RB_USER}; the password file itself is 0400.
  $SUDO install -d -m 0755 /etc/xpra

  if $SUDO test -s "$PW_FILE"; then
    log "Keeping existing ${PW_FILE}"
  else
    # No trailing newline: Xpra reads the file verbatim.
    openssl rand -base64 24 | tr -d '\n' | $SUDO tee "$PW_FILE" >/dev/null
  fi
  $SUDO chown "$RB_USER:$RB_USER" "$PW_FILE"
  $SUDO chmod 0400 "$PW_FILE"
  $SUDO chmod 0755 /etc/xpra
}

# --- 3. Service ---------------------------------------------------------
install_service() {
  log "Writing ${UNIT}"
  $SUDO tee "$UNIT" >/dev/null <<EOF
[Unit]
Description=Remote browser (Xpra + Brave)
After=network-online.target
Wants=network-online.target

[Service]
User=${RB_USER}
Group=${RB_USER}
Environment=HOME=${RB_HOME}
Environment=XDG_RUNTIME_DIR=/run/xpra
RuntimeDirectory=xpra
RuntimeDirectoryMode=0700
ExecStart=/usr/bin/xpra start :100 \\
  --daemon=no \\
  --xvfb="Xvfb -screen 0 1920x1080x24 -nolisten tcp" \\
  --bind-tcp=127.0.0.1:${XPRA_PORT},auth=file:filename=${PW_FILE} \\
  --html=on \\
  --start="brave-browser --user-data-dir=${RB_HOME}/profile --password-store=basic --no-first-run --no-default-browser-check --disable-gpu"
Restart=always

[Install]
WantedBy=multi-user.target
EOF
  # The Debian xpra package ships its own xpra.socket/xpra.service that grab
  # port 14500 first; disable them so remote-browser can bind it.
  $SUDO systemctl disable --now xpra.socket xpra.service 2>/dev/null || true
  $SUDO systemctl mask xpra.socket xpra.service 2>/dev/null || true
  $SUDO systemctl daemon-reload
  $SUDO systemctl reset-failed remote-browser 2>/dev/null || true
  $SUDO systemctl enable remote-browser
  $SUDO systemctl restart remote-browser
  sleep 3
  if ss -ltn | grep -q "127.0.0.1:${XPRA_PORT}"; then
    log "Xpra is listening on 127.0.0.1:${XPRA_PORT}"
  else
    warn "Nothing on 127.0.0.1:${XPRA_PORT} yet; check: journalctl -u remote-browser -e"
  fi
}

# --- 4. HTTPS on the tailnet -------------------------------------------
setup_serve() {
  if [[ "${SKIP_SERVE:-0}" == "1" ]]; then return; fi
  if ! have tailscale; then warn "tailscale not installed; skipping serve"; return; fi
  log "Configuring tailscale serve (tailnet-only, never funnel)"
  if ! $SUDO tailscale serve --bg --https=443 "http://127.0.0.1:${XPRA_PORT}"; then
    warn "tailscale serve failed. Enable MagicDNS + HTTPS Certificates in the admin console, then re-run:"
    warn "  sudo tailscale serve --bg --https=443 http://127.0.0.1:${XPRA_PORT}"
    return
  fi
  tailscale serve status || true
}

main() {
  install_packages
  setup_account
  install_service
  setup_serve

  log "Done."
  echo "Open the https://<host>.<tailnet>.ts.net/ URL shown above."
  echo "Password:  sudo cat ${PW_FILE}"
}

main "$@"
