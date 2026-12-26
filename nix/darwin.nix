{
  config,
  lib,
  pkgs,
  inputs,
  profile,
  recovery,
  ...
}:
{
  imports = [ ./auto-update.nix ];
  nixpkgs.hostPlatform = "aarch64-darwin";
  nixpkgs.config.allowUnfree = true;
  system.stateVersion = 6;
  system.primaryUser = profile.username;
  users.users.${profile.username}.home = profile.home;

  nix.settings.experimental-features = [
    "nix-command"
    "flakes"
  ];
  nix.settings.auto-optimise-store = false;
  nix.gc = {
    automatic = true;
    interval = {
      Weekday = 7;
      Hour = 5;
      Minute = 30;
    };
    options = "--delete-older-than 14d";
  };
  homebrew.enable = false;
  programs.zsh.enable = true;

  system.keyboard = {
    enableKeyMapping = true;
    userKeyMapping = [
      {
        HIDKeyboardModifierMappingSrc = 30064771296;
        HIDKeyboardModifierMappingDst = 30064771299;
      }
      {
        HIDKeyboardModifierMappingSrc = 30064771299;
        HIDKeyboardModifierMappingDst = 30064771296;
      }
    ];
  };
  # hidutil mappings are lost at reboot or when the last keyboard disconnects.
  launchd.daemons.homelab-keyboard.serviceConfig = {
    Label = "org.example.homelab.keyboard";
    ProgramArguments = [
      "/usr/bin/hidutil"
      "property"
      "--set"
      (builtins.toJSON { UserKeyMapping = config.system.keyboard.userKeyMapping; })
    ];
    RunAtLoad = true;
    StartInterval = 30;
    StandardErrorPath = "/var/log/homelab-keyboard.log";
  };

  # launchd starts the app directly so macOS can attribute external-volume access to it.
  launchd.user.agents.disk-cleanup = lib.mkIf (profile.homelab && !recovery) {
    serviceConfig = {
      Label = "org.example.homelab.disk-cleanup";
      ProgramArguments = [
        "/Applications/Nix Apps/Homelab Disk Cleanup.app/Contents/MacOS/HomelabDiskCleanup"
        "--scheduled"
      ];
      StartCalendarInterval = {
        Hour = 4;
        Minute = 30;
      };
      ProcessType = "Background";
      StandardOutPath = "${profile.home}/Library/Logs/homelab/disk-cleanup.log";
      StandardErrorPath = "${profile.home}/Library/Logs/homelab/disk-cleanup.error.log";
    };
  };

  # Photos access belongs to the signed-in user and the installed app bundle.
  launchd.user.agents.keepsake =
    lib.mkIf (profile.homelab && !recovery && (profile.keepsake or false))
      {
        serviceConfig = import ./keepsake.nix profile.home;
      };

  power = lib.mkIf profile.homelab {
    restartAfterPowerFailure = true;
    sleep = {
      computer = "never";
      harddisk = "never";
      display = 20;
      allowSleepByPowerButton = false;
    };
  };
  # This preserves the existing login policy; it does not provision a password.
  system.defaults.loginwindow = lib.mkIf profile.homelab {
    autoLoginUser = profile.username;
  };
  system.activationScripts.postActivation.text = lib.mkAfter (
    lib.optionalString profile.homelab ''
      /usr/bin/pmset -g custom | /usr/bin/awk '
        BEGIN { restart = sleep = disk = display = -1 }
        $1 == "autorestart" { restart = $2 }
        $1 == "sleep" { sleep = $2 }
        $1 == "disksleep" { disk = $2 }
        $1 == "displaysleep" { display = $2 }
        END { if (restart != 1 || sleep != 0 || disk != 0 || display != 20) {
          print "ERROR: power recovery settings did not apply" > "/dev/stderr"; exit 1
        } }
      '
    ''
  );

  environment.systemPackages =
    lib.optional (profile.homelab && !recovery) (pkgs.callPackage ./disk-cleanup-app.nix { })
    ++ (with pkgs; [
      git
      gh
      jq
      yq-go
      restic
      opentofu
      python3
      (lib.hiPrio docker-client)
      docker-compose
      docker-buildx
      docker-credential-helpers
      inputs.postgres-nixpkgs.legacyPackages.aarch64-darwin.postgresql_19
      redis
      nixfmt
      shellcheck
    ]);
  home-manager = {
    useGlobalPkgs = true;
    useUserPackages = true;
    extraSpecialArgs = { inherit inputs profile recovery; };
    users.${profile.username} = import ./home.nix;
  };
}
