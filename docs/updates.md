# Updates and disk cleanup

## Nightly updates

With the server profile enabled, launchd starts the updater at 02:00 local time. It copies the active Nix source to a staging directory, updates its lockfile and builds the candidate. Activation requires a usable graphical login session, a recent backup receipt and a maintenance window that is still open. A verified candidate can wait for the next window.

The updater records the previous system as a Nix garbage-collection root, saves the new boot profile, activates it and runs the host checks. Inspect `/var/log/homelab-update.log` and `/var/log/homelab-update-state.json` for the outcome. After a successful update, run `homelab-update --sync-state` as the checkout owner and review the resulting `nix/flake.lock` diff.

The Nix garbage collector runs weekly and removes generations older than 14 days. The updater retains its explicit rollback root. Native GUI apps use their own update channels.

## Preview disk cleanup

```sh
cd ~/homelab
zsh scripts/disk-cleanup.sh --dry-run
zsh scripts/disk-cleanup.sh --dry-run --copilot-builds
```

The scheduled cleanup runs at 04:30 local time. The public defaults start disk-pressure cleanup below 60 GiB free and aim for 70 GiB. Separate age and usage checks protect recent files, tracked content and open worktrees. The Copilot build mode targets generated Rust and JavaScript outputs in linked Git worktrees. It preserves the worktrees themselves.

Review the output before running a command without `--dry-run`. Set local cleanup overrides in `~/homelab/.env`. The available settings are listed in `.env.example`. If `~/code` is a symlink to an external volume, set `HOMELAB_CODE_ROOT` to its physical target. The scheduled job uses the Homelab Disk Cleanup app, which macOS can prompt to allow access to a removable volume.

An optional Discord webhook can report backup and update outcomes. Store it as `homelab.discord-webhook-url` in the operator's login keychain. Local job logs and receipts are available independently of webhook delivery.
