{
  config,
  lib,
  pkgs,
  inputs,
  profile,
  recovery,
  ...
}:
let
  settings = pkgs.writeText "homelab-update-config.json" (
    builtins.toJSON {
      source = inputs.self.outPath;
      user = profile.username;
      home = profile.home;
      repository = "${profile.home}/homelab";
      homelab = profile.homelab;
      recovery = recovery;
      nix = "${config.nix.package}/bin/nix";
    }
  );
  runner = pkgs.writeShellScriptBin "homelab-update" ''
    exec ${pkgs.python3}/bin/python3 -B ${inputs.self.outPath}/update_host.py \
      --config ${settings} "$@"
  '';
in
{
  assertions = [
    {
      assertion = lib.versions.major pkgs.redis.version == "8";
      message = "Redis changed major version. Review its data migration before automatic upgrades.";
    }
  ];

  environment.systemPackages = [ runner ];
  environment.etc."homelab/source".source = inputs.self.outPath;
  environment.etc."homelab/update-config.json".source = settings;

  launchd.daemons.homelab-update = lib.mkIf (profile.homelab && !recovery) {
    serviceConfig = {
      Label = "org.example.homelab.update";
      ProgramArguments = [
        "${runner}/bin/homelab-update"
        "--scheduled"
      ];
      StartCalendarInterval = {
        Hour = 2;
        Minute = 0;
      };
      RunAtLoad = false;
      ProcessType = "Background";
      LowPriorityIO = true;
      Nice = 10;
      StandardOutPath = "/var/log/homelab-update.log";
      StandardErrorPath = "/var/log/homelab-update.log";
    };
  };

  launchd.daemons.homelab-update-preflight.serviceConfig = {
    Label = "org.example.homelab.update-preflight";
    ProgramArguments = [
      "${runner}/bin/homelab-update"
      "--preflight"
    ];
    RunAtLoad = false;
    StandardOutPath = "/var/log/homelab-update.log";
    StandardErrorPath = "/var/log/homelab-update.log";
  };

  system.activationScripts.checks.text = lib.mkAfter ''
    for name in ${lib.escapeShellArgs (builtins.attrNames (builtins.fromJSON (builtins.readFile ./maintenance/native-apps.json)))}; do
      link="/Applications/$name.app"
      previous="/Applications/Nix Apps/$name.app"
      if [[ -L "$link" && -d "$previous" && "$link" -ef "$previous" ]]; then
        echo "Run python3 scripts/migrate-native-apps.py before switching to preserve $name." >&2
        exit 1
      fi
    done
    ${runner}/bin/homelab-update --guard
  '';
  # Existing OrbStack installations may have published these command links from their old bundle.
  system.activationScripts.postActivation.text = lib.mkAfter ''
    for name in docker docker-compose docker-buildx docker-credential-osxkeychain kubectl orb orbctl; do
      link="/usr/local/bin/$name"
      [[ -L "$link" ]] || continue
      old=$(/usr/bin/readlink "$link")
      case "$old" in
        "/Applications/Nix Apps/OrbStack.app/"*)
          native="/Applications/OrbStack.app/''${old#*/OrbStack.app/}"
          [[ ! -x "$native" ]] || /bin/ln -sfn "$native" "$link"
          ;;
      esac
    done
  '';

  # App Store apps remain Apple-owned; this does not authorize macOS reboots.
  system.defaults.CustomSystemPreferences."com.apple.commerce".AutoUpdate = true;
  system.defaults.CustomUserPreferences."com.apple.commerce".AutoUpdate = true;
}
