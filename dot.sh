#!/usr/bin/env bash
set -euo pipefail

# Dotfiles bootstrap manager (Debian/Ubuntu-based)
# Package manifest: packages.conf (plain-text INI-style sections)
# Installs: base dev tools, pacstall, mise, Brave browser
# State: .packages-state.txt (packages installed by this script; used by update)

if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
  SUDO=""
else
  SUDO="sudo"
fi

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
MANIFEST_FILE="${SCRIPT_DIR}/packages.conf"
STATE_FILE="${SCRIPT_DIR}/.packages-state.txt"

log() { printf '\n==> %s\n' "$*"; }
warn() { printf '\n[warn] %s\n' "$*" >&2; }
have() { command -v "$1" >/dev/null 2>&1; }

usage() {
  cat <<'EOF'
Usage: ./dot.sh update [-h|--help]

Commands:
  update    Prune packages installed by this script that are no longer listed
            in packages.conf, install any missing packages, then upgrade the
            packages listed in packages.conf.

  -h, --help   Show this help.
EOF
}

require_apt() {
  if ! have apt-get; then
    echo "This script currently supports apt-based systems (Debian/Ubuntu) only." >&2
    exit 1
  fi
}

trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

read_section_file() {
  # Usage: read_section_file <section> <file>
  # Prints one entry per line from the plain-text "[section]" of <file>.
  local section="$1"
  local file="$2"
  [[ -f "$file" ]] || return 0

  local line in_section=0
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%%#*}"
    line="$(trim "$line")"
    [[ -z "$line" ]] && continue

    if [[ "$line" =~ ^\[([^][]+)\]$ ]]; then
      if [[ "${BASH_REMATCH[1]}" == "$section" ]]; then
        in_section=1
      else
        in_section=0
      fi
      continue
    fi

    if [[ "$in_section" -eq 1 ]]; then
      printf '%s\n' "$line"
    fi
  done < "$file"
}

read_packages_section() {
  # Usage: read_packages_section <section> [manifest-file]
  # Prints one package per line from packages.conf's "[section]".
  local section="${1:?section required}"
  local file="${2:-$MANIFEST_FILE}"
  read_section_file "$section" "$file"
}

state_ensure() {
  [[ -f "$STATE_FILE" ]] && return 0
  local tmp
  tmp="$(mktemp "${STATE_FILE}.XXXXXX")"
  printf '[apt]\n[pacstall]\n[flatpak]\n' > "$tmp"
  chmod 600 "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$STATE_FILE"
}

state_list() {
  # Usage: state_list <section>  -> one recorded package per line
  local section="$1"
  [[ -f "$STATE_FILE" ]] || return 0
  read_section_file "$section" "$STATE_FILE"
}

state_write_section() {
  # Usage: state_write_section <section> [pkg ...]
  # Atomically replaces one state section, preserving the others.
  local target="$1"
  shift
  state_ensure
  local tmp s pkg
  local -a items=()
  tmp="$(mktemp "${STATE_FILE}.XXXXXX")"
  {
    for s in apt pacstall flatpak; do
      printf '[%s]\n' "$s"
      if [[ "$s" == "$target" ]]; then
        items=("$@")
      else
        mapfile -t items < <(read_section_file "$s" "$STATE_FILE")
      fi
      if [[ ${#items[@]} -gt 0 ]]; then
        for pkg in "${items[@]}"; do
          if [[ -n "$pkg" ]]; then
            printf '%s\n' "$pkg"
          fi
        done | sort -u
      fi
    done
  } > "$tmp"
  chmod 600 "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$STATE_FILE"
}

state_add() {
  # Usage: state_add <section> <pkg> [...]  -> add installed packages to state
  local section="$1"
  shift
  [[ $# -gt 0 ]] || return 0
  state_ensure
  local -a existing=() merged=()
  mapfile -t existing < <(state_list "$section")
  local pkg
  for pkg in "${existing[@]}" "$@"; do
    [[ -n "$pkg" ]] && merged+=("$pkg")
  done
  if [[ ${#merged[@]} -gt 0 ]]; then
    state_write_section "$section" "${merged[@]}"
  else
    state_write_section "$section"
  fi
}

state_remove() {
  # Usage: state_remove <section> <pkg> [...]  -> drop removed packages from state
  local section="$1"
  shift
  [[ $# -gt 0 ]] || return 0
  [[ -f "$STATE_FILE" ]] || return 0
  local -a current=() keep=() remove=("$@")
  mapfile -t current < <(state_list "$section")
  local pkg r remove_it
  for pkg in "${current[@]}"; do
    [[ -n "$pkg" ]] || continue
    remove_it=0
    for r in "${remove[@]}"; do
      if [[ "$pkg" == "$r" ]]; then
        remove_it=1
        break
      fi
    done
    if [[ $remove_it -eq 0 ]]; then
      keep+=("$pkg")
    fi
  done
  if [[ ${#keep[@]} -gt 0 ]]; then
    state_write_section "$section" "${keep[@]}"
  else
    state_write_section "$section"
  fi
}

prune_candidates() {
  # Usage: prune_candidates <section>
  # Packages recorded in state but no longer listed in packages.conf.
  local section="$1"
  local recorded listed
  recorded="$(state_list "$section")"
  [[ -n "$recorded" ]] || return 0
  listed="$(read_packages_section "$section" "$MANIFEST_FILE")"
  if [[ -n "$listed" ]]; then
    comm -23 <(printf '%s\n' "$recorded" | sort -u) <(printf '%s\n' "$listed" | sort -u)
  else
    printf '%s\n' "$recorded" | sort -u
  fi
}

prune_section() {
  # Usage: prune_section <section>
  # Uninstall state-recorded packages absent from packages.conf, then forget them.
  local section="$1"
  local extras_raw
  extras_raw="$(prune_candidates "$section")"
  [[ -n "$extras_raw" ]] || return 0

  local extras=()
  while IFS= read -r pkg; do
    [[ -n "$pkg" ]] && extras+=("$pkg")
  done <<< "$extras_raw"

  log "Removing ${section} package(s) no longer in packages.conf: ${extras[*]}"
  local pkg
  case "$section" in
    apt)
      $SUDO apt-get purge -y "${extras[@]}"
      state_remove "$section" "${extras[@]}"
      ;;
    pacstall)
      if ! have pacstall; then
        warn "pacstall is not available on PATH; skipping removal of: ${extras[*]}"
        return 0
      fi
      for pkg in "${extras[@]}"; do
        if ! pacstall -Ci "$pkg" >/dev/null 2>&1; then
          state_remove "$section" "$pkg"
          continue
        fi
        if pacstall -P -R "$pkg"; then
          state_remove "$section" "$pkg"
        else
          warn "pacstall: failed to remove ${pkg}; keeping it in state"
        fi
      done
      ;;
    flatpak)
      if ! have flatpak; then
        warn "flatpak is not available on PATH; skipping removal of: ${extras[*]}"
        return 0
      fi
      for pkg in "${extras[@]}"; do
        if ! flatpak info --user "$pkg" >/dev/null 2>&1; then
          state_remove "$section" "$pkg"
          continue
        fi
        if flatpak uninstall -y --user "$pkg"; then
          state_remove "$section" "$pkg"
        else
          warn "flatpak: failed to remove ${pkg}; keeping it in state"
        fi
      done
      ;;
  esac
}

install_base() {
  local pkg_file="$MANIFEST_FILE"

  local packages=()
  local packages_raw
  packages_raw="$(read_packages_section "apt" "$pkg_file")"
  while IFS= read -r pkg; do
    [[ -n "$pkg" ]] && packages+=("$pkg")
  done <<< "$packages_raw"

  local manifest_apt_count=${#packages[@]}
  if [[ ${#packages[@]} -eq 0 ]]; then
    packages=(
      build-essential git curl wget ca-certificates gnupg lsb-release
      unzip zip tar xz-utils pkg-config openssh-client ripgrep fd-find
      jq htop tmux neovim
    )
  fi

  local missing=()
  local pkg
  for pkg in "${packages[@]}"; do
    if ! dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q 'install ok installed'; then
      missing+=("$pkg")
    fi
  done

  if [[ ${#missing[@]} -eq 0 ]]; then
    log "All apt packages from packages.conf are already installed"
  else
    log "Updating package lists"
    $SUDO apt-get update

    log "Installing missing apt packages: ${missing[*]}"
    $SUDO apt-get install -y "${missing[@]}"
  fi

  if [[ -f "$pkg_file" && $manifest_apt_count -gt 0 ]]; then
    state_add apt "${packages[@]}"
  fi
}

install_pacstall() {
  if have pacstall; then
    log "pacstall already installed ($(pacstall -V 2>/dev/null || echo 'version unknown'))"
    return
  fi

  log "Installing pacstall"
  # Official pacstall installer (https://pacstall.dev)
  bash -c "$(curl -fsSL https://pacstall.dev/q/install)"

  hash -r 2>/dev/null || true
}

install_pacstall_packages() {
  local pkg_file="$MANIFEST_FILE"

  local packages=()
  local packages_raw
  packages_raw="$(read_packages_section "pacstall" "$pkg_file")"
  while IFS= read -r pkg; do
    [[ -n "$pkg" ]] && packages+=("$pkg")
  done <<< "$packages_raw"

  if [[ ${#packages[@]} -eq 0 ]]; then
    log "No pacstall packages listed in packages.conf (\"pacstall\" array is empty)"
    return
  fi

  if ! have pacstall; then
    warn "pacstall is not available on PATH; skipping \"pacstall\" packages"
    return
  fi

  log "Installing pacstall packages from packages.conf"
  for pkg in "${packages[@]}"; do
    if pacstall -Ci "$pkg" >/dev/null 2>&1; then
      log "pacstall: ${pkg} already installed, skipping"
      state_add pacstall "$pkg"
      continue
    fi
    log "pacstall: installing ${pkg}"
    pacstall -P -I "$pkg"
    state_add pacstall "$pkg"
  done
}

install_mise() {
  if have mise; then
    log "mise already installed ($(mise --version 2>/dev/null || echo 'version unknown'))"
    return
  fi

  log "Installing mise"
  curl https://mise.run | sh

  # Make mise available in current shell if installed to default location
  if [[ -x "${HOME}/.local/bin/mise" ]]; then
    export PATH="${HOME}/.local/bin:${PATH}"
  fi

  if have mise; then
    log "mise installed: $(mise --version)"
  else
    warn "mise was installed but is not on PATH yet. Add ~/.local/bin to your PATH, then run 'mise --version'."
  fi
}

install_flatpak() {
  if ! have flatpak; then
    warn "flatpak command not found; skipping flatpak setup"
    return
  fi

  log "Configuring Flatpak (Flathub remote)"
  # Add Flathub for the current user if missing.
  if ! flatpak remote-list --user --columns=name 2>/dev/null | grep -qx 'flathub'; then
    flatpak remote-add --user --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo
  else
    log "Flathub remote already configured"
  fi
}

install_flatpak_packages() {
  local pkg_file="$MANIFEST_FILE"

  local packages=()
  local packages_raw
  packages_raw="$(read_packages_section "flatpak" "$pkg_file")"
  while IFS= read -r pkg; do
    [[ -n "$pkg" ]] && packages+=("$pkg")
  done <<< "$packages_raw"

  if [[ ${#packages[@]} -eq 0 ]]; then
    log "No flatpak apps listed in packages.conf (\"flatpak\" array is empty)"
    return
  fi

  if ! have flatpak; then
    warn "flatpak is not available on PATH; skipping \"flatpak\" apps"
    return
  fi

  log "Installing flatpak apps from packages.conf"
  for pkg in "${packages[@]}"; do
    if flatpak info --user "$pkg" >/dev/null 2>&1; then
      log "flatpak: ${pkg} already installed, skipping"
      state_add flatpak "$pkg"
      continue
    fi
    log "flatpak: installing ${pkg}"
    flatpak install -y --user flathub "$pkg"
    state_add flatpak "$pkg"
  done
}

update_apt_packages() {
  local pkg_file="$MANIFEST_FILE"
  local packages=() installed=() packages_raw pkg

  packages_raw="$(read_packages_section "apt" "$pkg_file")"
  while IFS= read -r pkg; do
    [[ -n "$pkg" ]] && packages+=("$pkg")
  done <<< "$packages_raw"

  if [[ ${#packages[@]} -eq 0 ]]; then
    log "No apt packages listed in packages.conf to update"
    return 0
  fi

  for pkg in "${packages[@]}"; do
    if dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q 'install ok installed'; then
      installed+=("$pkg")
    fi
  done

  if [[ ${#installed[@]} -eq 0 ]]; then
    log "No installed apt packages from packages.conf to update"
    return 0
  fi

  log "Updating apt package lists"
  $SUDO apt-get update

  log "Upgrading apt packages from packages.conf"
  $SUDO apt-get install -y --only-upgrade "${installed[@]}"
}

update_pacstall_packages() {
  local pkg_file="$MANIFEST_FILE"
  local packages=() packages_raw pkg

  packages_raw="$(read_packages_section "pacstall" "$pkg_file")"
  while IFS= read -r pkg; do
    [[ -n "$pkg" ]] && packages+=("$pkg")
  done <<< "$packages_raw"

  if [[ ${#packages[@]} -eq 0 ]]; then
    log "No pacstall packages listed in packages.conf to update"
    return 0
  fi

  if ! have pacstall; then
    warn "pacstall is not available on PATH; skipping pacstall updates"
    return 0
  fi

  local installed=()
  for pkg in "${packages[@]}"; do
    if pacstall -Ci "$pkg" >/dev/null 2>&1; then
      installed+=("$pkg")
    fi
  done

  if [[ ${#installed[@]} -eq 0 ]]; then
    log "No installed pacstall packages from packages.conf to update"
    return 0
  fi

  log "Upgrading pacstall packages"
  # pacstall's upgrade script calls `stty -g`, so it needs a TTY. Without
  # stdin redirected to /dev/null, a normal terminal already provides one;
  # fall back to a pseudo-TTY (script) when run non-interactively.
  if [[ -t 0 ]]; then
    pacstall -P -Up
  elif have script; then
    script -qec "pacstall -P -Up" /dev/null
  else
    warn "pacstall upgrade requires a TTY; skipping"
  fi
}

update_flatpak_packages() {
  local pkg_file="$MANIFEST_FILE"
  local packages=() installed=() packages_raw pkg

  packages_raw="$(read_packages_section "flatpak" "$pkg_file")"
  while IFS= read -r pkg; do
    [[ -n "$pkg" ]] && packages+=("$pkg")
  done <<< "$packages_raw"

  if [[ ${#packages[@]} -eq 0 ]]; then
    log "No flatpak apps listed in packages.conf to update"
    return 0
  fi

  if ! have flatpak; then
    warn "flatpak is not available on PATH; skipping flatpak updates"
    return 0
  fi

  for pkg in "${packages[@]}"; do
    if flatpak info --user "$pkg" >/dev/null 2>&1; then
      installed+=("$pkg")
    fi
  done

  if [[ ${#installed[@]} -eq 0 ]]; then
    log "No installed flatpak apps from packages.conf to update"
    return 0
  fi

  log "Updating flatpak apps from packages.conf"
  flatpak update -y --user "${installed[@]}"
}

update_mise() {
  if ! have mise; then
    warn "mise is not available on PATH; skipping mise updates"
    return 0
  fi

  log "Upgrading mise tools"
  if ! mise upgrade; then
    warn "mise upgrade failed; continuing"
  fi
}

main() {
  local cmd="${1:-}"
  case "$cmd" in
    update) ;;
    -h|--help) usage; exit 0 ;;
    "")
      usage >&2
      exit 2
      ;;
    *)
      echo "Unknown command: $cmd" >&2
      usage >&2
      exit 2
      ;;
  esac

  require_apt
  # install_base runs first and bootstraps any needed base packages.
  install_base

  log "Pruning packages removed from packages.conf"
  prune_section apt
  prune_section pacstall
  prune_section flatpak

  install_flatpak
  install_flatpak_packages
  install_pacstall
  install_pacstall_packages
  install_mise

  update_apt_packages
  update_pacstall_packages
  update_flatpak_packages
  update_mise

  log "Done."
  echo "Installed tools:"
  for cmd in git curl wget gcc make pacstall mise brave-browser flatpak; do
    if have "$cmd"; then
      printf '  - %s: %s\n' "$cmd" "$(command -v "$cmd")"
    else
      printf '  - %s: not found on PATH\n' "$cmd"
    fi
  done
}

main "$@"
