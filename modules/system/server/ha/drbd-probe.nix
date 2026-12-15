{
  nodes,
  interface,
  size ? null,
  driver ? config: config.boot.kernelPackages.drbd,
}:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  local = nodes.${config.networking.hostName};
  peers = lib.filterAttrs (name: _: name != config.networking.hostName) nodes;
  port = 7789;
  portString = toString port;
in
lib.mkMerge [
  {
    boot.extraModulePackages = [ (driver config) ];
    environment.systemPackages = [ pkgs.drbd ];
    networking.firewall.extraInputRules = ''
      iifname "${interface}" ip saddr { ${
        lib.concatStringsSep ", " (lib.mapAttrsToList (_: node: node.address) peers)
      } } ip daddr ${local.address} tcp dport ${portString} accept
    '';
    environment.etc."drbd.conf".text = ''
      global {
        usage-count no;
      }

      resource phase3 {
        options {
          auto-promote no;
          quorum majority;
          on-no-quorum io-error;
          on-no-data-accessible io-error;
        }

        net {
          protocol C;
          allow-two-primaries no;
        }

        ${lib.optionalString (size != null) "disk { size ${size}; }"}

        ${lib.concatStringsSep "\n" (
          lib.mapAttrsToList (name: node: ''
            on ${name} {
              node-id ${toString node.id};
              address ${node.address}:${portString};
              device /dev/drbd0;
              disk ${if node.disk == "none" then "none" else builtins.toJSON node.disk};
              ${lib.optionalString (node.disk != "none") "meta-disk internal;"}
            }
          '') nodes
        )}

        connection-mesh {
          hosts ${lib.concatStringsSep " " (builtins.attrNames nodes)};
        }
      }
    '';
  }
  (lib.mkIf (local.disk != "none") {
    systemd.services = {
      ha-drbd-test = {
        restartIfChanged = false;
        serviceConfig = {
          ExecStartPre = "${pkgs.util-linux}/bin/mountpoint -q /mnt/phase3";
          ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
        };
      };
      pacemaker = {
        # Pacemaker supplies crm_master for the OCF DRBD agent.
        environment.HA_SBIN_DIR = "${config.services.pacemaker.package}/bin";
        path = [
          config.services.pacemaker.package
          pkgs.e2fsprogs
          pkgs.drbd
          pkgs.kmod
          pkgs.psmisc
        ];
      };
    };
    environment.etc."pacemaker/ha-drbd-test.xml".source = ./drbd-probe.xml;
  })
]
