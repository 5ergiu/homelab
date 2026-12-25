{
  description = "Declarative macOS workstation and optional always-on homelab";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    postgres-nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    nix-darwin.url = "github:nix-darwin/nix-darwin/master";
    nix-darwin.inputs.nixpkgs.follows = "nixpkgs";
    home-manager.url = "github:nix-community/home-manager/master";
    home-manager.inputs.nixpkgs.follows = "nixpkgs";
    mole.url = "github:tw93/Mole";
    mole.inputs.nixpkgs.follows = "nixpkgs";
  };

  outputs =
    inputs@{
      nixpkgs,
      nix-darwin,
      home-manager,
      ...
    }:
    let
      system = "aarch64-darwin";
      pkgs = import nixpkgs {
        inherit system;
        config.allowUnfree = true;
      };
      settings = builtins.fromJSON (builtins.readFile ./host.json);
      profile = settings // {
        home = "/Users/${settings.username}";
      };
      makeMachine =
        recovery:
        nix-darwin.lib.darwinSystem {
          specialArgs = { inherit inputs profile recovery; };
          modules = [
            ./darwin.nix
            home-manager.darwinModules.home-manager
          ];
        };
      machine = makeMachine false;
      recoveryMachine = makeMachine true;
    in
    {
      darwinConfigurations.mac-mini = machine;
      darwinConfigurations.mac-mini-recovery = recoveryMachine;
      packages.${system} = {
        default = machine.system;
        test-tools = pkgs.buildEnv {
          name = "homelab-test-tools";
          pathsToLink = [ "/bin" ];
          paths = [
            pkgs.python3
            pkgs.jq
            pkgs.git
            pkgs.restic
            pkgs.gitleaks
            pkgs.actionlint
            inputs.postgres-nixpkgs.legacyPackages.${system}.postgresql_19
          ];
        };
        darwin-rebuild = nix-darwin.packages.${system}.darwin-rebuild;
      };
      checks.${system} = {
        configuration = machine.system;
        recovery = recoveryMachine.system;
        disk-cleanup-app = pkgs.callPackage ./disk-cleanup-app.nix { };
      };
      formatter.${system} = pkgs.nixfmt;
    };
}
