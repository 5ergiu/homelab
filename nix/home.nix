{
  lib,
  pkgs,
  inputs,
  profile,
  ...
}:
{
  imports = [ ./services.nix ];
  home = {
    username = profile.username;
    homeDirectory = profile.home;
    stateVersion = "26.05";
    packages = with pkgs; [
      bat
      btop
      eza
      fzf
      ripgrep
      starship
      zoxide
      neovim
      gitleaks
      actionlint
      inputs.mole.packages.aarch64-darwin.default
    ];
    file = {
      ".zshrc".source = ./home/zshrc;
      ".zshenv".source = ./home/zshenv;
      ".zprofile".source = ./home/zprofile;
      ".zsh/aliases.zsh".source = ./home/aliases.zsh;
      ".gitconfig".source = ./home/gitconfig;
      ".config/starship.toml".source = ./home/starship.toml;
    };
    activation.homelabDirectories = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
      $DRY_RUN_CMD mkdir -p "$HOME/Library/Logs/homelab" \
        "$HOME/Library/Application Support/Homelab" \
        "$HOME/Library/Application Support/Homelab/postgresql-19" \
        "$HOME/Library/Application Support/Homelab/redis"
    '';
    activation.moleWhitelist = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
      if [[ -z "$DRY_RUN_CMD" ]]; then
        mkdir -p "$HOME/.config/mole"
        touch "$HOME/.config/mole/whitelist"
        while IFS= read -r line; do
          [[ -n "$line" && "$line" != \#* ]] || continue
          grep -qxF "$line" "$HOME/.config/mole/whitelist" ||
            printf '%s\n' "$line" >>"$HOME/.config/mole/whitelist"
        done < ${./mole-whitelist}
      fi
    '';
  };
  programs.home-manager.enable = true;
}
