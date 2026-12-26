# Set up a Mac

Use an Apple Silicon Mac with an existing local administrator account, Xcode Command Line Tools, and multi-user Nix with flakes enabled. Clone the repository to `~/homelab` on the Mac you intend to manage. The updater and recovery wizard use that path.

## Install the workstation profile

1. Set `username` in `nix/host.json` to the output of `id -un`. Start with `"homelab": false`.
2. Review the files mapped under `home.file` in `nix/home.nix`. Back up any existing dotfiles you want to keep. Set your Git identity in `~/.gitconfig.local`, which the managed Git configuration includes.
3. Build the system, then switch to it when ready to apply the system settings and dotfiles.

```sh
cd ~/homelab
system=$(nix build --no-link --print-out-paths path:./nix#darwinConfigurations.mac-mini.system)
sudo "$system/sw/bin/darwin-rebuild" switch --flake path:./nix#mac-mini
zsh /etc/homelab/source/maintenance/verify-nix.sh
```

Nix manages command-line tools. Install GUI applications through their vendor or the App Store so they can update themselves. If migrating an app formerly linked into the Nix store, inspect `scripts/migrate-native-apps.py` and its list of accepted signing identities before running it.

## Enable the always-on profile

1. Set up the dedicated backup repository and required SSH files described in [backup and recovery](recovery.md). Run the first backup after activating the server profile.
2. On a new installation, initialize the disposable PostgreSQL cluster as the local user. Use an empty directory.

   ```sh
   initdb -D "$HOME/Library/Application Support/Homelab/postgresql-19" \
     --auth-local=peer --auth-host=scram-sha-256 --locale=en_US.UTF-8
   ```

3. Set `"homelab": true` in `nix/host.json` and repeat the build, switch and verification above. The profile requests automatic login for this account, disables computer sleep and enables restart after a power failure. Configure the account's automatic-login credentials in macOS if required.
4. Sign in to the graphical session so user launch agents can start. PostgreSQL listens on localhost and a Unix socket, Redis binds to loopback, and the optional Ollama service uses the vendor application when installed.

Server data and job receipts live under `~/Library/Application Support/Homelab`. Service and cleanup logs are in `~/Library/Logs/homelab`. The active Nix source is available at `/etc/homelab/source`.

### Optional Keepsake photo updates

Follow the [Keepsake setup guide](https://github.com/5ergiu/keepsake#build-and-configure) to install the native app at `~/Applications/Keepsake.app`, authorize Photos in the foreground and complete the initial curation. Set `"keepsake": true` alongside `"homelab": true` in the operator's host settings before switching. The regular server profile runs the app as the signed-in user at 19:15 local time on the first day of each month. The workstation and recovery profiles leave the job disabled.

Homelab only schedules the installed app with `--scheduled`. Keepsake handles curation, album naming, local reports and optional notifications. See [Keepsake operations](https://github.com/5ergiu/keepsake/blob/main/docs/operations.md) for the monthly preview and update policy. To pause, set `"keepsake": false` and switch. Inspect the job with `launchctl print gui/$(id -u)/org.example.homelab.keepsake`. The app stores private state under `~/Library/Application Support/Keepsake` and exports under `~/Pictures/Keepsake`. Both stay outside the homelab backup set. Preserve them separately when migrating the app.
