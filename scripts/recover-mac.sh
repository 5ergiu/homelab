#!/usr/bin/env bash
set -euo pipefail

# ──────────────────────────────────────────────────────────────────────────
# Wizard library: delightful, consistent UX, identical across every wizard.
# ──────────────────────────────────────────────────────────────────────────

if [[ -t 1 ]] && command -v tput >/dev/null 2>&1 && [[ "$(tput colors 2>/dev/null || echo 0)" -ge 8 ]]; then
  BOLD=$(tput bold); DIM=$(tput dim); RESET=$(tput sgr0)
  BLUE=$(tput setaf 4); GREEN=$(tput setaf 2); YELLOW=$(tput setaf 3)
else
  BOLD=""; DIM=""; RESET=""; BLUE=""; GREEN=""; YELLOW=""
fi

TOTAL_STAGES=0

_STAGE_INDEX=0
SKIPPED=()

# _clear wipes the terminal so only the current step is on screen. No-op when
# output isn't a terminal, so piped logs stay readable.
_clear() {
  [[ -t 1 ]] || return 0
  if command -v tput >/dev/null 2>&1 && tput clear 2>/dev/null; then return 0; fi
  printf '\033[2J\033[3J\033[H'
}

# banner "Title" shows the opening frame: what this wizard does.
banner() {
  _clear
  printf '\n%s%s  %s%s\n' "$BOLD" "$BLUE" "$1" "$RESET"
  printf '%s  %s stages%s\n\n' "$DIM" "$TOTAL_STAGES" "$RESET"
  printf '%s  You drive the browser; this wizard tells you exactly what to do and\n' "$DIM"
  printf '  captures the values you copy back. Stop any time with Ctrl-C and re-run\n'
  printf '  later, since it remembers values already saved.%s\n' "$RESET"
  pause "Ready to start?"
}

# stage "Name" clears the screen, then announces a stage and shows progress.
# Clearing keeps only the current step on screen.
stage() {
  _clear
  _STAGE_INDEX=$((_STAGE_INDEX + 1))
  printf '\n%s%s▸ Stage %s/%s · %s%s\n' \
    "$BOLD" "$BLUE" "$_STAGE_INDEX" "$TOTAL_STAGES" "$1" "$RESET"
}

# say "..." prints a plain instruction line.
say()  { printf '  %s\n' "$1"; }
# step "..." is a numbered-feeling action the human takes in the browser.
step() { printf '  %s•%s %s\n' "$BLUE" "$RESET" "$1"; }
note() { printf '  %s%s%s\n' "$DIM" "$1" "$RESET"; }
warn() { printf '  %s⚠ %s%s\n' "$YELLOW" "$1" "$RESET"; }

# open_url URL opens it in the human's browser, cross-platform incl. WSL.
open_url() {
  local url="$1"
  printf '  %s↗ opening%s %s\n' "$GREEN" "$RESET" "$url"
  { if   command -v wslview     >/dev/null 2>&1; then wslview "$url"
    elif command -v explorer.exe >/dev/null 2>&1; then explorer.exe "$url"
    elif command -v xdg-open    >/dev/null 2>&1; then xdg-open "$url"
    elif command -v open        >/dev/null 2>&1; then open "$url"
    else false; fi
  } >/dev/null 2>&1 || warn "couldn't open a browser, so visit it manually: $url"
}

# pause "msg" waits for the human to confirm they've done the manual part.
pause() {
  printf '  %s%s%s ' "$DIM" "${1:-Press Enter to continue}" "$RESET"
  read -r _ || true
}

# confirm "question" is a y/N gate; returns success on yes.
confirm() {
  local reply=""
  printf '  %s? %s [y/N] ' "$YELLOW" "$1"
  read -r reply || true
  [[ "$reply" =~ ^[Yy] ]]
}

# Read secrets from the operator's terminal without echoing or persisting them.
ask_secret() {
  local key="$1" prompt="$2" input
  printf '  %s ' "$prompt"
  IFS= read -rs input || return 1
  printf '\n'
  printf -v "$key" '%s' "$input"
}

# finish clears, then shows a closing summary of everything configured.
finish() {
  _clear
  printf '\n%s%s  ✓ Setup complete%s\n' "$BOLD" "$GREEN" "$RESET"
  if (( ${#SKIPPED[@]} )); then
    printf '\n'; warn "still to do by hand:"
    for s in "${SKIPPED[@]}"; do note "  - $s"; done
  fi
  printf '\n'
}

load_recovery_tools() {
  local source=$1 tools=$2
  local nix_flags=(--extra-experimental-features 'nix-command flakes')
  nix "${nix_flags[@]}" build --inputs-from "path:$source/nix" --out-link "$tools/python" nixpkgs#python3
  nix "${nix_flags[@]}" build --inputs-from "path:$source/nix" --out-link "$tools/restic" nixpkgs#restic
  RECOVERY_PYTHON="$tools/python/bin/python3"
  export PATH="$tools/restic/bin:$tools/python/bin:$PATH"
}

run_wizard() {
  local snapshot="" source helper journal system installer temporary variable service credential _attempt ready
  TOTAL_STAGES=5
  umask 077
  while (( $# )); do
    case "$1" in
      --snapshot) snapshot="${2:?--snapshot requires an ID}"; shift 2 ;;
      --help)
        printf 'Usage: bash recover-mac.sh [--snapshot ID]\n'
        return ;;
      *) printf 'Unknown option: %s\n' "$1" >&2; return 2 ;;
    esac
  done
  local options=()
  [[ -z "$snapshot" ]] || options+=(--snapshot "$snapshot")
  [[ "$(uname -s)" == Darwin && "$(uname -m)" == arm64 && "$(id -u)" != 0 ]] || {
    warn "Use an Apple Silicon Mac, as its normal administrator account, not with sudo."
    return 1
  }
  [[ -t 0 ]] || { warn "Run in an interactive Terminal."; return 1; }
  journal="$HOME/Library/Application Support/Homelab/recovery/state.json"
  if [[ -e /etc/homelab/source && ! -f "$journal" ]]; then
    warn "This Mac is already configured. This is a new-Mac recovery tool, not an in-place migration."
    return 1
  fi
  banner "Recover this Mac"
  stage "Prepare Command Line Tools, Nix and the repository"
  if ! /usr/bin/xcode-select -p >/dev/null 2>&1; then
    step "Approve Apple's Command Line Tools installation and wait for it to finish."
    /usr/bin/xcode-select --install
    pause "Press Enter after installation completes."
    /usr/bin/xcode-select -p >/dev/null
  fi
  export PATH="/etc/profiles/per-user/$USER/bin:/run/current-system/sw/bin:/nix/var/nix/profiles/default/bin:/usr/bin:/bin:/usr/sbin:/sbin:$PATH"
  if ! command -v nix >/dev/null; then
    say "Install official multi-user Nix 2.34.9. Its installer requests administrator authorization."
    confirm "Download and run the checksum-pinned official Nix installer?" || return 1
    temporary=$(mktemp -d "${TMPDIR:-/tmp}/homelab-nix.XXXXXX")
    installer="$temporary/install"
    /usr/bin/curl --fail --location --proto '=https' --tlsv1.2 --max-time 120 \
      https://releases.nixos.org/nix/nix-2.34.9/install -o "$installer"
    expected=a03ce2e9eaf4ea1560260b9a93e311dbaf589d28fb5c9318f8d9e768ee6339d8
    [[ "$(/usr/bin/shasum -a 256 "$installer" | /usr/bin/awk '{print $1}')" == "$expected" ]] || {
      warn "Nix installer checksum mismatch; refusing execution."; return 1;
    }
    /bin/sh "$installer" --daemon
    rm "$installer"
    rmdir "$temporary"
    command -v nix >/dev/null
  fi
  source="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  if [[ ! -f "$source/nix/flake.nix" ]]; then
    source="$HOME/homelab"
    [[ ! -e "$source" ]] || { warn "Clone destination already exists; use its recovery script."; return 1; }
    git clone https://github.com/5ergiu/homelab.git "$source"
    exec /bin/bash "$source/scripts/recover-mac.sh" ${options[@]+"${options[@]}"}
  fi
  [[ "$source" == "$HOME/homelab" ]] || { warn "Place this checkout at $HOME/homelab."; return 1; }
  cd "$source"
  # Hold the locked tools as GC roots throughout recovery, including both activations.
  bootstrap_tools=$(mktemp -d "${TMPDIR:-/tmp}/homelab-recovery-tools.XXXXXX")
  trap 'rm -f -- "$bootstrap_tools/python" "$bootstrap_tools/restic"; rmdir "$bootstrap_tools"' EXIT
  load_recovery_tools "$source" "$bootstrap_tools"
  local python="$RECOVERY_PYTHON"
  helper="$source/scripts/recover_mac.py"
  if [[ -f "$journal" ]] && [[ "$("$python" -B "$helper" status)" == complete ]]; then
    "$python" -B "$helper" finish
    say "This recovery is already complete. No activation or restore repeated."
    return
  fi
  stage "Unlock encrypted recovery and restore private files"
  say "Target account: $(id -un). Existing different keys will not be overwritten."
  confirm "Recover this account and install the selected profile?" || return 1
  "$python" -B "$helper" begin
  if [[ "$("$python" -B -c 'import json,sys; print("fetched" in json.load(open(sys.argv[1]))["steps"])' "$journal")" != True ]]; then
    open_url "https://dash.cloudflare.com/?to=/:account/r2/overview"
    step "Use the existing backup password from your external password manager, never a new password."
    step "Reuse or reissue R2 Object Read & Write credentials for the existing backup bucket."
    say "Credentials are hidden, saved only to login Keychain, never to .env or Git."
    for variable in RESTIC_REPOSITORY AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY RESTIC_PASSWORD; do
      case "$variable" in
        RESTIC_REPOSITORY) service=homelab.restic.repository ;;
        AWS_ACCESS_KEY_ID) service=homelab.r2.access-key-id ;;
        AWS_SECRET_ACCESS_KEY) service=homelab.r2.secret-access-key ;;
        RESTIC_PASSWORD) service=homelab.restic.password ;;
      esac
      if ! /usr/bin/security find-generic-password -a "$USER" -s "$service" >/dev/null 2>&1; then
        ask_secret credential "$variable:"
        [[ -n "$credential" ]] || { warn "A required credential is empty."; return 1; }
        export "$variable=$credential"
        unset credential
      fi
    done
    local selection=()
    [[ -z "$snapshot" ]] || selection=(--snapshot "$snapshot")
    "$python" -B "$helper" fetch ${selection[@]+"${selection[@]}"}
    unset RESTIC_REPOSITORY AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY RESTIC_PASSWORD
  fi
  "$python" -B "$helper" prepare
  stage "Install the paused Nix recovery profile"
  say "Nix tools and public dotfiles install now. Native GUI apps use their vendor installers."
  say "Existing public dotfiles are preserved under the private recovery journal."
  system=$(nix --extra-experimental-features 'nix-command flakes' build --no-link --print-out-paths \
    path:./nix#darwinConfigurations.mac-mini-recovery.system)
  [[ "$system" == /nix/store/* && -x "$system/sw/bin/darwin-rebuild" ]] || return 1
  sudo "$system/sw/bin/darwin-rebuild" switch --flake path:./nix#mac-mini-recovery
  stage "Prepare local services"
  "$python" -B "$helper" native
  stage "Activate, verify and release background jobs"
  confirm "Activate this profile and start the managed local services?" || return 1
  system=$(nix --extra-experimental-features 'nix-command flakes' build --no-link --print-out-paths \
    path:./nix#darwinConfigurations.mac-mini.system)
  sudo "$system/sw/bin/darwin-rebuild" switch --flake path:./nix#mac-mini
  ready=false
  for _attempt in {1..60}; do
    if pg_isready -q -h /tmp -p 5432 && [[ "$(redis-cli ping)" == PONG ]]; then
      ready=true
      break
    fi
    sleep 1
  done
  [[ "$ready" == true ]] || { warn "Native databases did not become ready; inspect their launchd logs and resume."; return 1; }
  /bin/zsh /etc/homelab/source/maintenance/verify-nix.sh
  "$python" -B "$helper" finish
  SKIPPED+=("Sign into any native apps you use on this Mac.")
  SKIPPED+=("If your SSH key has a passphrase, unlock it for this Mac and verify GitHub SSH access.")
  SKIPPED+=("Restore OrbStack data separately if needed; its storage is not in the host backup.")
  SKIPPED+=("Verify the next monthly configuration backup. PostgreSQL and Redis are disposable.")
  finish
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  run_wizard "$@"
fi
