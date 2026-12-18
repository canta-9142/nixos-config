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
  peers = lib.filter (node: node.name != config.networking.hostName) cfg.nodes;
  hasQDevice = cfg.witness != null;
in
{
  options.homelab.ha.member = {
    enable = lib.mkEnableOption "the Pacemaker cluster";
    interface = lib.mkOption { type = lib.types.str; };
    witness = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
    };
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
        assertion = localNode != null && builtins.length cfg.nodes == (if hasQDevice then 2 else 3);
        message = "The HA cluster requires two members with QDevice or three voting members, including this host.";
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
        ${lib.optionalString hasQDevice ''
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
        ''}
      }
      logging {
        to_syslog: yes
      }
    '';

    networking.firewall.extraInputRules = lib.mkIf (localNode != null && peers != [ ]) ''
      iifname "${cfg.interface}" ip saddr { ${
        lib.concatMapStringsSep ", " (node: node.address) peers
      } } ip daddr ${localNode.address} udp dport 5405 accept
    '';

    environment.systemPackages = lib.optionals hasQDevice [
      pkgs.corosync-qdevice
      pkgs.nss.tools
    ];
    systemd.tmpfiles.rules = lib.optionals hasQDevice [
      "d /etc/corosync/qdevice/net 0700 root root -"
    ];
    systemd.services = {
      corosync = {
        wants = [ "network-online.target" ] ++ lib.optional hasQDevice "corosync-qdevice.service";
        after = [ "network-online.target" ];
        restartIfChanged = false;
        serviceConfig.ExecStartPre = "${pkgs.coreutils}/bin/test -s /etc/corosync/authkey";
      };
      corosync-qdevice = lib.mkIf hasQDevice {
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
