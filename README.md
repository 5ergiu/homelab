# macOS Homelab

A reproducible Apple Silicon workstation that can also run as an always-on server. A single nix-darwin flake describes the system, Home Manager owns the shell environment, and launchd schedules maintenance.

| Component | How it works |
| --- | --- |
| [Host configuration](docs/macos.md) | Build workstation and recovery profiles from a locked set of inputs. Opt into the server profile for local PostgreSQL, Redis and scheduled jobs. |
| [Backup and recovery](docs/recovery.md) | Send an encrypted configuration snapshot to Cloudflare R2 each month. Recover the selected snapshot into a replacement account with a resumable wizard. |
| [Updates and cleanup](docs/updates.md) | Build updates before activation, keep the previous system available for rollback, and preview cleanup against age, Git and open-file checks. |

## Try it on an Apple Silicon Mac

Install Nix with `nix-command` and `flakes` enabled. These commands evaluate the profiles and exercise the maintenance scripts against temporary fixtures.

```sh
git clone https://github.com/5ergiu/homelab.git
cd homelab
nix flake check --no-build --no-write-lock-file path:./nix
nix shell path:./nix#test-tools -c python3 -B -m unittest discover -s nix/tests
nix shell path:./nix#test-tools -c zsh scripts/test-disk-cleanup.sh
```

The example account is `operator` and the server profile is off by default. To install on your own Mac, follow the [host setup](docs/macos.md). For a machine with an existing encrypted backup, start with [recovery](docs/recovery.md#restore-onto-a-replacement-mac).

Public pull requests run on GitHub-hosted macOS. The [validation workflow](.github/workflows/validate.yaml) exercises the same fixtures, including an encrypted backup and restore, without a cloud account.
