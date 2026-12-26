{
  config,
  lib,
  pkgs,
  ...
}:
let
  addresses = import ../../../lib/ha-deploy-nodes.nix;
  cfg = config.services.nix-cache-replication;
  script = ../../../scripts/nix-cache-gc.py;
  exportDir = "/srv/nix-cache-export";
  mirrorDir = "/srv/nix-cache-mirror";
  source = addresses.ryzen;
  mirror = addresses.cubiea5e;
  port = "1873";
  cacheKey = lib.trim (builtins.readFile ../nix/cache.pub);

  snapshot = pkgs.writeShellApplication {
    name = "nix-cache-snapshot";
    runtimeInputs = with pkgs; [
      python3
      util-linux
    ];
    text = ''
      umask 022
      exec 9>/run/lock/nix-cache-publish.lock
      flock 9
      python ${script} snapshot ${exportDir} "$@"
    '';
  };

  rsyncConfig = pkgs.writeText "nix-cache-export-rsyncd.conf" ''
    address = ${source}
    port = ${port}
    use chroot = no

    [cache]
    path = ${exportDir}/current
    read only = yes
    list = no
    hosts allow = ${mirror}
    hosts deny = *
  '';

  pull = pkgs.writeShellApplication {
    name = "nix-cache-mirror-sync";
    runtimeInputs = [
      config.nix.package
      pkgs.coreutils
      pkgs.diffutils
      pkgs.python3
      pkgs.rsync
      pkgs.util-linux
    ];
    text = ''
      cd ${mirrorDir}
      exec 9>.lock
      flock 9
      remote="rsync://${source}:${port}/cache/"
      if [[ -f current/mirror-generation ]]; then
        generation=$(mktemp .generation.XXXXXX)
        trap 'rm -f -- "$generation"' EXIT
        rsync --contimeout=10 --timeout=15 "''${remote}mirror-generation" "$generation"
        if cmp -s "$generation" current/mirror-generation; then
          exit 0
        fi
      fi
      mkdir -p .incoming
      previous=$(readlink current || true)
      link=()
      if [[ $previous =~ ^generation-[A-Za-z0-9]+$ ]]; then
        link=(--link-dest="../$previous")
      fi
      rsync -rt --delete-delay --partial-dir=.partial --contimeout=10 --timeout=60 \
        "''${link[@]}" "$remote" .incoming/
      python ${script} verify-snapshot .incoming
      nix store verify --store "file://$PWD/.incoming" --recursive --no-contents \
        --sigs-needed 1 --option trusted-public-keys ${lib.escapeShellArg cacheKey} \
        --stdin < .incoming/mirror-roots

      if [[ -n $previous ]] && cmp -s .incoming/mirror-generation current/mirror-generation; then
        exit 0
      fi
      next=$(mktemp -d generation-XXXXXXXX)
      mv -T .incoming "$next"
      if [[ -n $previous ]]; then
        ln -sfnT "$previous" .previous
        mv -Tf .previous previous
      fi
      ln -sfnT "$next" .next
      mv -Tf .next current
      for generation in generation-*; do
        if [[ $generation != "$next" && $generation != "$previous" ]]; then
          rm -rf -- "$generation"
        fi
      done
    '';
  };
in
{
  options.services.nix-cache-replication = {
    export.enable = lib.mkEnableOption "read-only export of each repository's latest cache publication";
    mirror.enable = lib.mkEnableOption "Cubie binary cache mirror";
  };

  config = lib.mkMerge [
    (lib.mkIf cfg.export.enable {
      environment.systemPackages = [ snapshot ];
      networking.firewall.extraInputRules = ''
        iifname "enp39s0" ip saddr ${mirror} ip daddr ${source} tcp dport ${port} accept
      '';
      systemd = {
        tmpfiles.rules = [ "d ${exportDir} 0755 root root -" ];

        services = {
          nix-cache-export-snapshot = {
            description = "Snapshot the latest signed Nix cache publications";
            serviceConfig = {
              Type = "oneshot";
              ExecStart = lib.getExe snapshot;
            };
          };
          nix-cache-export = {
            description = "Serve Nix cache snapshots to Cubie";
            wantedBy = [ "multi-user.target" ];
            after = [ "network-online.target" ];
            wants = [ "network-online.target" ];
            serviceConfig = {
              DynamicUser = true;
              ProtectSystem = "strict";
              ExecStart = "${lib.getExe pkgs.rsync} --daemon --no-detach --config=${rsyncConfig}";
              Restart = "on-failure";
            };
          };
        };
        timers.nix-cache-export-snapshot = {
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnBootSec = "2min";
            OnUnitInactiveSec = "30min";
          };
        };
      };
    })
    (lib.mkIf cfg.mirror.enable {
      networking.firewall.extraInputRules = ''
        ip saddr ${source} ip daddr ${mirror} tcp dport 8081 accept
      '';
      users.groups.nix-cache-mirror = { };
      users.users.nix-cache-mirror = {
        isSystemUser = true;
        group = "nix-cache-mirror";
      };
      systemd = {
        tmpfiles.rules = [ "d ${mirrorDir} 0755 nix-cache-mirror nix-cache-mirror -" ];
        services.nix-cache-mirror-sync = {
          description = "Verify and mirror signed Nix cache publications";
          serviceConfig = {
            Type = "oneshot";
            User = "nix-cache-mirror";
            Group = "nix-cache-mirror";
            ProtectSystem = "strict";
            ReadWritePaths = [ mirrorDir ];
            UMask = "0022";
            ExecStart = lib.getExe pull;
          };
        };

        # Commission the potentially large first copy manually.
        timers.nix-cache-mirror-sync = {
          wantedBy = [ "timers.target" ];
          unitConfig.ConditionPathExists = "${mirrorDir}/current/nix-cache-info";
          timerConfig = {
            OnBootSec = "30s";
            OnUnitInactiveSec = "30s";
            AccuracySec = "5s";
          };
        };
      };

      services.caddy.virtualHosts."http://:8081" = {
        listenAddresses = [
          "127.0.0.1"
          mirror
        ];
        logFormat = "output stderr";
        extraConfig = ''
          root * ${mirrorDir}/current
          header Cache-Control "no-store"
          @write not method GET HEAD
          handle @write {
            respond 403
          }
          @manifest path /mirror-roots /mirror-generation
          handle @manifest {
            respond 404
          }
          handle /nar/* {
            @current file
            handle @current {
              file_server
            }
            handle {
              root * ${mirrorDir}/previous
              file_server
            }
          }
          handle {
            file_server
          }
        '';
      };
    })
  ];
}
