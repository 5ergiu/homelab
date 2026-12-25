# Backup and recovery

The monthly backup archives the deployed Nix source, its lockfile and an explicit set of SSH files. The required pair is `~/.ssh/id_ed25519` and `~/.ssh/id_ed25519.pub`. SSH config and known hosts are included when present. PostgreSQL and Redis start as fresh local services after recovery. Keep independent backups for any service data, source checkouts or native application data you need to retain.

## Set up the first backup

Use a dedicated bucket or repository prefix for each host. The scripts group snapshots under the restic host name `mac-mini`. In Keychain Access, create generic password items in the login keychain. Use your macOS short account name as the **Account** on every item.

| Keychain item | Password field |
| --- | --- |
| `homelab.restic.repository` | Full restic repository address, such as `s3:https://<account-id>.r2.cloudflarestorage.com/<bucket>/<prefix>` |
| `homelab.r2.access-key-id` | R2 access key ID scoped to the backup bucket |
| `homelab.r2.secret-access-key` | Corresponding R2 secret with object read and write access |
| `homelab.restic.password` | Encryption password for this restic repository |

Keep the endpoint and a recoverable copy of the encryption password outside the Mac. Initialize a **new, empty** destination once in an interactive shell. For an existing backup, skip initialization and use the original password.

```sh
(
  set -e
  RESTIC_REPOSITORY=$(security find-generic-password -w -a "$USER" -s homelab.restic.repository)
  RESTIC_PASSWORD=$(security find-generic-password -w -a "$USER" -s homelab.restic.password)
  AWS_ACCESS_KEY_ID=$(security find-generic-password -w -a "$USER" -s homelab.r2.access-key-id)
  AWS_SECRET_ACCESS_KEY=$(security find-generic-password -w -a "$USER" -s homelab.r2.secret-access-key)
  export RESTIC_REPOSITORY RESTIC_PASSWORD AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_DEFAULT_REGION=auto
  restic init
)
```

After activating the server profile, run `zsh /etc/homelab/source/maintenance/backup-r2.sh --now` as the login user. The job checks the returned snapshot ID, path, host and tag before writing a success receipt. The staging archive contains plaintext SSH material until the job removes it. Use the private staging area that the wrapper creates.

## Schedule and retention

| When, in local time | Action |
| --- | --- |
| First day of the month at 00:30 and at login | Create a backup if this month has no recent verified receipt. |
| Daily and at login | Report a missing receipt or one older than 35 days. |
| Second day at 09:00 | Check one quarter of stored data, rotate the quarter for next month, and retain six monthly restore points. |

To exercise the full encrypted write and read path with synthetic data, run `nix shell path:./nix#test-tools -c python3 -B -m unittest discover -s nix/tests -p test_backups.py`. For a live restore drill, use a separate Mac or disposable macOS environment with access to the intended backup.

## Restore onto a replacement Mac

1. Sign in as the replacement administrator account. Clone this repo into `~/homelab`.
2. From the checkout, run `bash scripts/recover-mac.sh` in Terminal. To select a restore point, pass `--snapshot FULL_SNAPSHOT_ID`.
3. Supply the original repository address and credentials when prompted. The wizard downloads the encrypted snapshot, validates its contents and pauses background jobs. It checks for conflicting SSH files before it writes them.
4. Approve the recovery and normal profile activations when prompted. The wizard checks service readiness and the graphical login session before it releases the pending marker.

After interruption, run the same command under the same account. The recovery journal pins the snapshot and records completed steps. The wizard enables the always-on host profile on the replacement Mac.
