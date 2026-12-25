#!/bin/zsh

set -euo pipefail
export PATH="/etc/profiles/per-user/$USER/bin:/run/current-system/sw/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
ROOT_DIR=${0:A:h:h}
fail() { print -u2 "ERROR: $*"; exit 1; }
homelab=$(python3 -B -c 'import json; print(str(json.load(open("/etc/homelab/update-config.json")).get("homelab", True)).lower())')
for tool in nix git jq docker restic tofu python3 postgres redis-cli mole homelab-update; do
  executable=$(command -v "$tool") || fail "Missing command: $tool"
  [[ "${executable:A}" == /nix/store/* ]] || fail "$tool is not supplied by Nix: $executable"
done
if [[ "$homelab" == true ]]; then
  launchctl print system/org.example.homelab.update >/dev/null
fi
launchctl print system/org.example.homelab.update-preflight >/dev/null
launchctl print system/org.example.homelab.keyboard >/dev/null

if [[ "$homelab" == true ]]; then
pmset -g custom | awk '
  BEGIN { restart = sleep = disk = display = -1 }
  $1 == "autorestart" { restart = $2 }
  $1 == "sleep" { sleep = $2 }
  $1 == "disksleep" { disk = $2 }
  $1 == "displaysleep" { display = $2 }
  END { if (restart != 1 || sleep != 0 || disk != 0 || display != 20) exit 1 }
' || fail "Expected autorestart=1, sleep=0, disksleep=0 and displaysleep=20."
[[ "$(defaults read /Library/Preferences/com.apple.loginwindow autoLoginUser)" == "$USER" ]] ||
  fail "Automatic login is not configured for $USER."
fi
print "FileVault: $(fdesetup status)"
for dotfile in .zshrc .zshenv .zprofile .zsh/aliases.zsh .gitconfig .config/starship.toml; do
  [[ -L "$HOME/$dotfile" ]] || fail "Home Manager does not own $dotfile"
  resolved="$HOME/$dotfile"
  [[ "${resolved:A}" == /nix/store/* ]] || fail "Unexpected dotfile target: $dotfile"
done

if [[ "$homelab" != true ]]; then
  print "Workstation packages, keyboard agent and Home Manager ownership verified."
  exit 0
fi

[[ "$(psql -X -h /tmp -p 5432 -d postgres -Atc 'SHOW data_directory')" == "$HOME/Library/Application Support/Homelab/postgresql-19" ]] ||
  fail "PostgreSQL is not using the expected data directory."
[[ "$(psql -X -h /tmp -p 5432 -d postgres -Atc 'SHOW server_version_num')" == 19[0-9][0-9][0-9][0-9] ]] ||
  fail "The local PostgreSQL server is not version 19."
[[ "$(redis-cli ping)" == PONG ]] || fail "Redis did not respond."
[[ "$(redis-cli --raw CONFIG GET dir | tail -1)" == "$HOME/Library/Application Support/Homelab/redis" ]] ||
  fail "Redis is not using the migrated data."
if [[ -x /Applications/Ollama.app/Contents/Resources/ollama ]]; then
  curl --fail --silent --show-error --retry 5 --retry-connrefused http://127.0.0.1:11434/api/tags >/dev/null || fail "Ollama did not respond."
fi
for label in postgresql-19 redis ollama state-backup state-backup-health state-backup-maintenance disk-cleanup; do
  launchctl print "gui/$(id -u)/org.example.homelab.$label" >/dev/null
done
docker compose version
docker buildx version
orb_socket="$HOME/.orbstack/run/docker.sock"
if [[ -S "$orb_socket" ]]; then
  docker --host "unix://$orb_socket" info >/dev/null
else
  print "OrbStack is not running; local Docker daemon verification skipped."
fi
print "Nix ownership, local databases, power settings and retained services verified."
