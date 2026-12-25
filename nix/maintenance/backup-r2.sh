#!/bin/zsh
set -euo pipefail
umask 077
export PATH="/etc/profiles/per-user/$USER/bin:/run/current-system/sw/bin:/nix/var/nix/profiles/default/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

SCRIPT_DIR=${0:A:h}
STATE_DIR="$HOME/Library/Application Support/Homelab"
STATE_FILE="$STATE_DIR/state-backup.state"
SUCCESS_FILE="$STATE_DIR/state-backup.last-success.json"
mode=${1:---monthly}
(( $# <= 1 )) && [[ "$mode" == (--now|--monthly|--maintenance|--check-age) ]] || { print -u2 "Usage: $0 [--monthly|--now|--maintenance|--check-age]"; exit 2; }
[[ ! -e "$STATE_DIR/recovery/pending" ]] || { print -u2 "Recovery pending. Backup jobs are paused."; exit 1; }
mkdir -p "$STATE_DIR"

notify() {
  python3 -B "$SCRIPT_DIR/discord-notify.py" --severity "$1" --title "$2" --message "$3" ||
    print -u2 "Discord notification was not delivered."
}
recent() {
  [[ -f "$SUCCESS_FILE" ]] && jq -e '(.format == 2) and (.snapshot_id | test("^[0-9a-f]{64}$")) and (.time <= now and .time > now - 35*86400)' "$SUCCESS_FILE" >/dev/null
}
if [[ "$mode" == --check-age ]]; then
  recent && exit 0
  notify urgent "Mac mini backup overdue" "No verified R2 snapshot has been recorded in the last 35 days."
  exit 1
fi

# The kernel releases this lock even when a job is killed or the Mac restarts.
zmodload zsh/system
touch "$STATE_DIR/state-backup.flock"
zsystem flock -t 120 -f lock_fd "$STATE_DIR/state-backup.flock" || { print -u2 "Another backup job is running."; exit 1; }
if [[ "$mode" == --monthly ]] && recent && jq -e '(.time | strflocaltime("%Y-%m")) == (now | strflocaltime("%Y-%m"))' "$SUCCESS_FILE" >/dev/null; then
  print "This month already has a verified configuration snapshot."
  exit 0
fi
staging=$(mktemp -d "$STATE_DIR/state-backup.XXXXXX")
write_state() {
  print -r -- "$1|$(date +%s)" >"$staging/status"
  mv -f "$staging/status" "$STATE_FILE"
}
cleanup() {
  local rc=$?
  trap - EXIT
  if (( rc != 0 )); then
    [[ "$mode" == --maintenance ]] || write_state failure
    notify urgent "Mac mini backup job failed" "The R2 job ($mode) failed. See the host backup log."
  fi
  rm -rf -- "$staging"
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
if [[ -z "${RESTIC_REPOSITORY:-}" ]]; then
  RESTIC_REPOSITORY=$(security find-generic-password -w -a "$USER" -s homelab.restic.repository)
fi
export RESTIC_REPOSITORY AWS_DEFAULT_REGION=auto
AWS_ACCESS_KEY_ID=$(security find-generic-password -w -a "$USER" -s homelab.r2.access-key-id)
AWS_SECRET_ACCESS_KEY=$(security find-generic-password -w -a "$USER" -s homelab.r2.secret-access-key)
RESTIC_PASSWORD=$(security find-generic-password -w -a "$USER" -s homelab.restic.password)
export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY RESTIC_PASSWORD
if [[ "$mode" == --maintenance ]]; then
  recent || { print -u2 "Create a fresh backup before running retention."; exit 1; }
  part=1
  [[ ! -f "$STATE_DIR/state-backup.next-part" ]] || part=$(<"$STATE_DIR/state-backup.next-part")
  [[ "$part" == [1-4] ]] || { print -u2 "Invalid repository check cursor."; exit 1; }
  restic check --read-data-subset="$part/4"
  restic forget --host mac-mini --tag mac-state --tag homelab --group-by host --keep-monthly 6 --prune
  print $((part % 4 + 1)) >"$staging/next"
  mv -f "$staging/next" "$STATE_DIR/state-backup.next-part"
  exit 0
fi

write_state running
"$SCRIPT_DIR/backup-state.sh" "$staging"
archives=("$staging"/mac-state-*.tar.gz(N))
(( ${#archives} == 1 )) || { print -u2 "Expected one host state archive."; exit 1; }
archive=${archives[1]}
restic backup --json --host mac-mini --tag mac-state --group-by host,tags "$archive" >"$staging/result.jsonl"
snapshot=$(jq -ser 'map(select(.message_type == "summary")) | if length == 1 then .[0].snapshot_id else empty end | select(test("^[0-9a-f]{8,64}$"))' "$staging/result.jsonl")
restic snapshots --json "$snapshot" >"$staging/snapshot.json"
jq -ec --arg archive "$archive" --argjson captured "$(date +%s)" '
  select(length == 1) | .[0] | select(.hostname == "mac-mini" and .paths == [$archive] and (.tags | index("mac-state")) != null)
  | select(.id | test("^[0-9a-f]{64}$")) | {format: 2, snapshot_id: .id, time: $captured}
' "$staging/snapshot.json" >"$staging/receipt"
mv -f "$staging/receipt" "$SUCCESS_FILE"
write_state success
print "Verified R2 snapshot $(jq -r .snapshot_id "$SUCCESS_FILE")"
notify success "Mac mini state backup" "A new encrypted host configuration snapshot is available in R2."
