#!/bin/zsh

set -euo pipefail
umask 077

export PATH="/etc/profiles/per-user/$USER/bin:/run/current-system/sw/bin:/nix/var/nix/profiles/default/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

[[ $# == 1 ]] || { print -u2 "Usage: $0 /path/to/backup-directory"; exit 2; }
backup_root=${1:A}
[[ -d "$backup_root" && -w "$backup_root" ]] || {
  print -u2 "Backup directory must exist and be writable: $backup_root"
  exit 1
}

timestamp=$(date -u +%Y%m%dT%H%M%SZ)
staging=$(mktemp -d "${TMPDIR:-/tmp}/mac-state-backup.XXXXXX")
archive="$backup_root/mac-state-$timestamp.tar.gz"
trap 'rm -rf "$staging"' EXIT INT TERM

[[ -d "$HOME/.ssh" && ! -L "$HOME/.ssh" && -O "$HOME/.ssh" ]] || {
  print -u2 "Expected an account-owned .ssh directory."
  exit 1
}
mkdir -p "$staging/private/home/.ssh"
for relative in .ssh/id_ed25519 .ssh/id_ed25519.pub; do
  private_file="$HOME/$relative"
  [[ -f "$private_file" && -s "$private_file" && ! -L "$private_file" && -O "$private_file" ]] || {
    print -u2 "Missing or unexpected required private file: $relative"
    exit 1
  }
  cp "$private_file" "$staging/private/home/$relative"
  chmod 600 "$staging/private/home/$relative"
done
for relative in .ssh/config .ssh/known_hosts; do
  private_file="$HOME/$relative"
  if [[ -e "$private_file" || -L "$private_file" ]]; then
    [[ -f "$private_file" && ! -L "$private_file" && -O "$private_file" ]] || {
      print -u2 "Unexpected SSH configuration file: $relative"
      exit 1
    }
    cp "$private_file" "$staging/private/home/$relative"
    chmod 600 "$staging/private/home/$relative"
  fi
done

[[ -d /etc/homelab/source ]] || { print -u2 "Missing deployed host configuration."; exit 1; }
mkdir -p "$staging/infrastructure"
/usr/bin/ditto /etc/homelab/source "$staging/infrastructure/nix"
chmod -R u+rwX "$staging/infrastructure/nix"
source_hash=$(nix --extra-experimental-features nix-command hash path "$staging/infrastructure/nix")
jq -n --arg hash "$source_hash" '{format: 2, scope: "host-configuration", source_nar_hash: $hash}' >"$staging/manifest.json"

COPYFILE_DISABLE=1 tar -czf "$archive" -C "$staging" .
chmod 600 "$archive"
print "Mac configuration backup created: $archive"
