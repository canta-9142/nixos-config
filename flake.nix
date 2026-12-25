{
  description = "My NixOS configurations";

  inputs = {
    flake-parts.url = "github:hercules-ci/flake-parts";

    nixpkgs.url = "https://channels.nixos.org/nixos-unstable/nixexprs.tar.zst";
    nixpkgs-master.url = "github:NixOS/nixpkgs/master";
    deploy-rs = {
      url = "github:serokell/deploy-rs";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    cubiea5e = {
      url = "github:patryk4815/nixos-cubie-a5e";
      flake = false;
    };

    nixpkgs-stable.url = "https://channels.nixos.org/nixos-26.11/nixexprs.tar.zst";

    lanzaboote.url = "github:nix-community/lanzaboote/v1.2.0";
    lanzaboote.inputs.nixpkgs.follows = "nixpkgs";

    mikuboot.url = "gitlab:EvysGarden/mikuboot";
    mikuboot.inputs.nixpkgs.follows = "nixpkgs";

    nix-packages = {
      url = "github:DanielTallon/nix-packages";
      inputs = {
        nixpkgs.follows = "nixpkgs";
        home-manager.follows = "home-manager";
      };
    };

    home-manager.url = "github:nix-community/home-manager";
    home-manager.inputs.nixpkgs.follows = "nixpkgs";

    nix-hazkey-community.url = "github:canta-9142/nix-hazkey-community";
    nix-hazkey-community.inputs.nixpkgs.follows = "nixpkgs";

    nix-meltype.url = "github:aster-void/nix-meltype";
    nix-meltype.inputs.nixpkgs.follows = "nixpkgs";

    nix-flatpak.url = "github:gmodena/nix-flatpak";

    sops-nix.url = "github:Mic92/sops-nix";
    sops-nix.inputs.nixpkgs.follows = "nixpkgs-stable";

    nclean.url = "github:p0nczek/nclean";
    nclean.inputs.nixpkgs.follows = "nixpkgs";

    qshare.url = "github:canta-9142/qshare";
    qshare.inputs.nixpkgs.follows = "nixpkgs";

    # Keep Umbriel's own nixpkgs pin so its binary cache can be used.
    umbriel.url = "github:noctalia-dev/umbriel/cachix";

    noctalia.url = "github:noctalia-dev/noctalia/cachix";

    herdr.url = "github:herdrdev/herdr/v0.8.0";
    herdr.inputs.nixpkgs.follows = "nixpkgs";

    gitwand.url = "github:canta-9142/GitWand-Nix";
    gitwand.inputs.nixpkgs.follows = "nixpkgs";

    line-linux.url = "github:canta-9142/line-linux-nix";
    line-linux.inputs.nixpkgs.follows = "nixpkgs";

    look.url = "github:kunkka19xx/look";

    ytkew.url = "github:canta-9142/ytkew/feat/add-nix-flake";
    ytkew.inputs.nixpkgs.follows = "nixpkgs";

    ghgrab = {
      url = "github:abhixdd/ghgrab";
      inputs = {
        nixpkgs.follows = "nixpkgs";
        rust-overlay.inputs.nixpkgs.follows = "nixpkgs";
      };
    };

    nix-exporter.url = "github:canta-9142/nix-exporter";
    nix-exporter.inputs.nixpkgs.follows = "nixpkgs";
  };

  nixConfig = {
    extra-substituters = [
      "https://noctalia.cachix.org"
      "https://look.cachix.org"
    ];

    extra-trusted-public-keys = [
      "noctalia.cachix.org-1:pCOR47nnMEo5thcxNDtzWpOxNFQsBRglJzxWPp3dkU4="
      "look.cachix.org-1:8elPCeSVBzlDZXqIRKBK9GyLIK/Hoe1xiWZF0ir7uX4="
    ];
  };

  outputs =
    inputs@{ self, flake-parts, ... }:
    let
      deployNodes = import ./lib/ha-deploy-nodes.nix;
      deployHostKeyAliases = {
        cubiea5e = "cubiea5e.home.arpa";
        ryzen = "ryzen.home.arpa";
      };
    in
    flake-parts.lib.mkFlake { inherit inputs; } {
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];

      perSystem =
        {
          pkgs,
          system,
          lib,
          ...
        }:
        let
          haCtl = pkgs.writeShellApplication {
            name = "ha-ctl";
            runtimeInputs = [
              pkgs.git
              pkgs.openssh
              pkgs.python3
              inputs.deploy-rs.packages.${system}.default
            ];
            text = ''
              export HA_DEPLOY_NODES=${lib.escapeShellArg (builtins.toJSON deployNodes)}
              export HA_DEPLOY_HOST_KEY_ALIASES=${lib.escapeShellArg (builtins.toJSON deployHostKeyAliases)}
              exec python3 ${./scripts/ha-deploy.py} "$@"
            '';
          };
        in
        {
          packages = lib.optionalAttrs (system == "x86_64-linux") {
            rock3b-image = import ./lib/make-extlinux-image.nix {
              inherit pkgs;
              inherit (self.nixosConfigurations.rock3b) config;
              baseName = "rock3b-nvme";
            };
            cubiea5e-image = import ./lib/make-extlinux-image.nix {
              inherit pkgs;
              inherit (self.nixosConfigurations.cubiea5e) config;
              baseName = "cubiea5e-nvme";
            };
          };
          devShells.default = pkgs.mkShellNoCC {
            packages = with pkgs; [
              nixfmt-tree
              statix
              deadnix
              nixd
              sops
              age
              inputs.deploy-rs.packages.${system}.default
              haCtl
              (pkgs.writeShellApplication {
                name = "ha-deploy";
                text = ''
                  exec ${haCtl}/bin/ha-ctl deploy "$@"
                '';
              })
            ];
          };

          checks =
            inputs.deploy-rs.lib.${system}.deployChecks self.deploy
            // lib.optionalAttrs (system == "x86_64-linux") {
              sbc-ha = pkgs.testers.runNixOSTest (import ./tests/ha.nix { });
              sbc-ha-sbd = pkgs.testers.runNixOSTest (import ./tests/ha.nix { disklessSbd = true; });
              sbc-ha-drbd = pkgs.testers.runNixOSTest (import ./tests/ha-drbd.nix);
              ha-deploy = pkgs.testers.runNixOSTest (import ./tests/ha-deploy.nix);
              ha-deploy-auto = pkgs.runCommand "ha-deploy-auto-tests" { } ''
                export HA_DEPLOY_TEST_SCRIPT=${./scripts/ha-deploy.py}
                export HA_DEPLOY_TEST_AGENT=${./scripts/ha-deploy-agent.py}
                ${pkgs.python3}/bin/python3 ${./tests/ha-deploy-auto.py}
                touch "$out"
              '';
            };

          formatter = pkgs.nixfmt-tree;
        };

      flake = {
        deploy.nodes = {
          ryzen = {
            hostname = "ryzen.home.arpa";
            sshUser = "jinji";
            interactiveSudo = true;
            remoteBuild = true;
            profiles.system = {
              user = "root";
              path = inputs.deploy-rs.lib.x86_64-linux.activate.nixos self.nixosConfigurations.ryzen;
            };
          };
        }
        // builtins.listToAttrs (
          map (
            node:
            let
              host = self.nixosConfigurations.${node};
              system = host.pkgs.stdenv.hostPlatform.system;
              manifest = host.pkgs.writeTextDir "manifest.json" (
                builtins.toJSON {
                  inherit node;
                  revision = self.rev or null;
                  system = toString host.config.system.build.toplevel;
                }
              );
            in
            {
              name = "${node}-stage";
              value = {
                hostname = "${node}.home.arpa";
                sshUser = "jinji";
                interactiveSudo = true;
                remoteBuild = true;
                sshOpts = [
                  "-o"
                  "StrictHostKeyChecking=yes"
                ]
                ++ (
                  if deployHostKeyAliases ? ${node} then
                    [
                      "-o"
                      "HostKeyAlias=${deployHostKeyAliases.${node}}"
                    ]
                  else
                    [ ]
                );
                profiles.stage = {
                  user = "root";
                  profilePath = "/nix/var/nix/profiles/ha-stage";
                  magicRollback = false;
                  path = inputs.deploy-rs.lib.${system}.activate.noop manifest;
                };
              };
            }
          ) (builtins.attrNames deployNodes)
        );

        nixosConfigurations = {
          ryzen = inputs.nixpkgs.lib.nixosSystem {
            system = "x86_64-linux";
            specialArgs = { inherit inputs; };
            modules = [ ./hosts/ryzen ];
          };
          rock3b = inputs.nixpkgs.lib.nixosSystem {
            system = "aarch64-linux";
            specialArgs = { inherit inputs; };
            modules = [ ./hosts/rock3b ];
          };
          cubiea5e = inputs.nixpkgs.lib.nixosSystem {
            system = "aarch64-linux";
            specialArgs = {
              inherit inputs;
              inherit (inputs) cubiea5e;
            };
            modules = [ ./hosts/cubiea5e ];
          };

          inspiron5425 = inputs.nixpkgs.lib.nixosSystem {
            system = "x86_64-linux";
            specialArgs = { inherit inputs; };
            modules = [ ./hosts/inspiron5425 ];
          };
        };
      };
    };
}
