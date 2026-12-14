{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.homelab.ha.member;
  corosync = config.services.corosync;
  localNode = lib.findFirst (node: node.name == config.networking.hostName) null cfg.nodes;
  peer = lib.findFirst (node: node.name != config.networking.hostName) null cfg.nodes;
in
{
  options.homelab.ha.member = {
    enable = lib.mkEnableOption "the two-node Pacemaker cluster";
    interface = lib.mkOption { type = lib.types.str; };
    witness = lib.mkOption { type = lib.types.str; };
    qdeviceSyncTimeoutMs = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = null;
      description = "QDevice synchronization timeout override in milliseconds.";
    };
    nodes = lib.mkOption {
      type = lib.types.listOf (
        lib.types.submodule {
          options = {
            name = lib.mkOption { type = lib.types.str; };
            address = lib.mkOption { type = lib.types.str; };
          };
        }
      );
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = builtins.length cfg.nodes == 2 && localNode != null && peer != null;
        message = "The HA cluster requires exactly two members, including this host.";
      }
    ];

    services.corosync = {
      enable = true;
      clusterName = "sbc-ha";
    };
    services.pacemaker.enable = true;

    # The stock two-node configuration enables two_node, which conflicts with QDevice.
    environment.etc."corosync/corosync.conf".text = lib.mkForce ''
      totem {
        version: 2
        cluster_name: ${corosync.clusterName}
        transport: knet
        ip_version: ipv4
        secauth: on
        keyfile: /etc/corosync/authkey
      }
      nodelist {
        ${lib.concatStringsSep "\n" (
          lib.imap1 (id: node: ''
            node {
              name: ${node.name}
              nodeid: ${toString id}
              ring0_addr: ${node.address}
            }
          '') cfg.nodes
        )}
      }
      quorum {
        provider: corosync_votequorum
        wait_for_all: 1
        device {
          model: net
          votes: 1${
            lib.optionalString (
              cfg.qdeviceSyncTimeoutMs != null
            ) "\n          sync_timeout: ${toString cfg.qdeviceSyncTimeoutMs}"
          }
          net {
            host: ${cfg.witness}
            algorithm: ffsplit
            tie_breaker: lowest
            tls: required
          }
        }
      }
      logging {
        to_syslog: yes
      }
    '';

    networking.firewall.extraInputRules = lib.mkIf (localNode != null && peer != null) ''
      iifname "${cfg.interface}" ip saddr ${peer.address} ip daddr ${localNode.address} udp dport 5405 accept
    '';

    environment.systemPackages = [
      pkgs.corosync-qdevice
      pkgs.nss.tools
    ];
    systemd.tmpfiles.rules = [ "d /etc/corosync/qdevice/net 0700 root root -" ];
    systemd.services = {
      corosync = {
        wants = [
          "network-online.target"
          "corosync-qdevice.service"
        ];
        after = [ "network-online.target" ];
        restartIfChanged = false;
        serviceConfig.ExecStartPre = "${pkgs.coreutils}/bin/test -s /etc/corosync/authkey";
      };
      corosync-qdevice = {
        description = "Corosync quorum device";
        after = [ "corosync.service" ];
        requires = [ "corosync.service" ];
        partOf = [ "corosync.service" ];
        restartIfChanged = false;
        serviceConfig = {
          ExecStart = "${pkgs.corosync-qdevice}/bin/corosync-qdevice -f";
          RuntimeDirectory = "corosync-qdevice";
          RuntimeDirectoryMode = "0700";
          Restart = "on-failure";
          RestartSec = "5s";
        };
      };
      pacemaker = {
        environment.HA_RSCTMP = "/run/resource-agents";
        partOf = [ "corosync.service" ];
        restartIfChanged = false;
        serviceConfig = {
          RuntimeDirectory = "resource-agents";
          # Pacemakerd owns its state directory. systemd would recursively
          # reset ownership to root on restart, making the saved CIB unusable.
          StateDirectory = lib.mkForce "";
        };
        # The packaged OCF agents use which for command detection and logger for syslog.
        path = with pkgs; [
          gawk
          iproute2
          iputils
          util-linux
          which
        ];
      };
    };
  };
}
