# Working on this repository

Use an Apple Silicon macOS checkout with Nix flakes enabled. Run commands from the repository root.

## Where to make a change

- Edit host profiles in `nix/darwin.nix`, `nix/home.nix` and `nix/services.nix`. Keep the example `nix/host.json` usable with the placeholder account and the server profile disabled.
- Edit deployed shell scripts in `nix/maintenance/`. Their counterparts in `scripts/` are symlinks. The flake must build using files contained in `nix/`.
- Change backup file selection in both `nix/maintenance/backup-state.sh` and `scripts/recover_mac.py`. Update the archive and restore fixtures together.
- Change updater state transitions in `nix/update_host.py` and their launchd settings in `nix/auto-update.nix`.
- Use temporary homes, repositories and service data in tests. Put operator credentials and endpoints in the login keychain. Use synthetic values in examples and fixtures.
- Run public workflows on GitHub-hosted runners with read-only repository permissions. Keep deployment and recovery commands operator-invoked.

## Verify the change

```sh
nix flake check --no-build --no-write-lock-file path:./nix
nix build --no-link --no-write-lock-file path:./nix#checks.aarch64-darwin.disk-cleanup-app
nix shell path:./nix#test-tools -c python3 -B -m unittest discover -s nix/tests
nix shell path:./nix#test-tools -c zsh scripts/test-disk-cleanup.sh
nix shell path:./nix#test-tools -c gitleaks dir --redact --no-banner .
```

Update the matching guide under `docs/` when changing setup, schedules, retained files or recovery steps. The [validation workflow](.github/workflows/validate.yaml) is the source of truth for CI.
