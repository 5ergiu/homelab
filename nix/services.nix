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
  home = config.home.homeDirectory;
  state = "${home}/Library/Application Support/Homelab";
  logs = "${home}/Library/Logs/homelab";
  postgresConfig = pkgs.writeText "postgresql-19.conf" ''
    listen_addresses = 'localhost'
    port = 5432
    unix_socket_directories = '/tmp'
  '';
  redisConfig = pkgs.writeText "redis.conf" ''
    bind 127.0.0.1 ::1
    protected-mode yes
    port 6379
    dir "${state}/redis"
    dbfilename dump.rdb
    appendonly no
    save 3600 1 300 100 60 10000
    daemonize no
  '';
  maintenance = ./maintenance;
  backupAgent = name: args: schedule: {
    enable = true;
    config = {
      Label = "org.example.homelab.${name}";
      ProgramArguments = [
        "/bin/zsh"
        "${maintenance}/backup-r2.sh"
      ]
      ++ args;
      ProcessType = "Background";
      LowPriorityIO = true;
      StandardOutPath = "${logs}/${name}.log";
      StandardErrorPath = "${logs}/${name}.log";
    }
    // schedule;
  };
in
{
  launchd.agents = lib.mkIf (!recovery && profile.homelab) {
    state-backup = backupAgent "state-backup" [ "--monthly" ] {
      RunAtLoad = true;
      StartCalendarInterval = {
        Day = 1;
        Hour = 0;
        Minute = 30;
      };
    };
    state-backup-health = backupAgent "state-backup-health" [ "--check-age" ] {
      RunAtLoad = true;
      StartInterval = 86400;
    };
    state-backup-maintenance = backupAgent "state-backup-maintenance" [ "--maintenance" ] {
      StartCalendarInterval = {
        Day = 2;
        Hour = 9;
        Minute = 0;
      };
    };
    ollama = {
      enable = true;
      config = {
        Label = "org.example.homelab.ollama";
        ProgramArguments = [
          "/Applications/Ollama.app/Contents/Resources/ollama"
          "serve"
        ];
        EnvironmentVariables = {
          OLLAMA_HOST = "127.0.0.1:11434";
          OLLAMA_CONTEXT_LENGTH = "65536";
        };
        KeepAlive.PathState."/Applications/Ollama.app/Contents/Resources/ollama" = true;
        ThrottleInterval = 30;
        StandardOutPath = "${logs}/ollama.log";
        StandardErrorPath = "${logs}/ollama.error.log";
      };
    };
    postgresql-19 = {
      enable = true;
      config = {
        Label = "org.example.homelab.postgresql-19";
        ProgramArguments = [
          "${inputs.postgres-nixpkgs.legacyPackages.aarch64-darwin.postgresql_19}/bin/postgres"
          "-D"
          "${state}/postgresql-19"
          "-c"
          "config_file=${postgresConfig}"
          "-c"
          "hba_file=${state}/postgresql-19/pg_hba.conf"
          "-c"
          "ident_file=${state}/postgresql-19/pg_ident.conf"
        ];
        EnvironmentVariables.LC_ALL = "en_US.UTF-8";
        RunAtLoad = true;
        KeepAlive = true;
        StandardOutPath = "${logs}/postgresql-19.log";
        StandardErrorPath = "${logs}/postgresql-19.error.log";
      };
    };
    redis = {
      enable = true;
      config = {
        Label = "org.example.homelab.redis";
        ProgramArguments = [
          "${pkgs.redis}/bin/redis-server"
          "${redisConfig}"
        ];
        RunAtLoad = true;
        KeepAlive = true;
        StandardOutPath = "${logs}/redis.log";
        StandardErrorPath = "${logs}/redis.error.log";
      };
    };
  };
}
