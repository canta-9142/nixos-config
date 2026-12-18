{
  config,
  lib,
  pkgs,
  ...
}:
let
  ha = config.homelab.ha;
  forgejo = config.services.forgejo;
  inherit (ha) member;
  inherit (ha.forgejo) vip;
  stateDir = "/srv/forgejo-ha";
  device = "/dev/drbd0";
  user = "forgejo-ha";
  activeUnit = "forgejo.service";
  mountAssertions = {
    AssertPathIsMountPoint = stateDir;
    AssertPathExists = "${stateDir}/.migration-ready";
  };
  checkMount = ''
    ${pkgs.util-linux}/bin/findmnt --noheadings --nocanonicalize --types ext4 \
      --mountpoint '${stateDir}' --source '${device}' >/dev/null
  '';
  tunnelSources = lib.unique (
    map (node: node.address) member.nodes ++ lib.optional (member.witness != null) member.witness
  );
  vipInterfaces = lib.concatMapStrings (node: ''
    <instance_attributes id="forgejo-vip-${node.name}">
      <rule id="forgejo-vip-rule-${node.name}" score="INFINITY">
        <expression id="forgejo-vip-node-${node.name}" attribute="#uname" operation="eq" value="${node.name}"/>
      </rule>
      <nvpair id="forgejo-vip-nic-${node.name}" name="nic" value="${ha.probe.interfaces.${node.name}}"/>
    </instance_attributes>
  '') member.nodes;
in
{
  options.homelab.ha.forgejo = {
    enable = lib.mkEnableOption "Pacemaker-managed Forgejo on the replicated volume";
    routeViaVip = lib.mkEnableOption "routing the Ryzen Forgejo Tunnel and runners through the cluster VIP";
    vip = lib.mkOption {
      type = lib.types.str;
      description = "Reserved cluster LAN address for Forgejo.";
    };
  };

  config = lib.mkMerge [
    (lib.mkIf member.enable {
      # Register this fragment manually after retiring the probe's use of this VIP.
      environment.etc."pacemaker/forgejo.xml".text = ''
        <configuration>
          <resources>
            <clone id="forgejo-replicas">
              <meta_attributes id="forgejo-replicas-meta">
                <nvpair id="forgejo-promotable" name="promotable" value="true"/>
                <nvpair id="forgejo-promoted-max" name="promoted-max" value="1"/>
                <nvpair id="forgejo-notify" name="notify" value="true"/>
                <nvpair id="forgejo-replicas-target" name="target-role" value="Stopped"/>
              </meta_attributes>
              <primitive id="forgejo-drbd" class="ocf" provider="linbit" type="drbd">
                <instance_attributes id="forgejo-drbd-params">
                  <nvpair id="forgejo-drbd-resource" name="drbd_resource" value="forgejo"/>
                </instance_attributes>
                <operations>
                  <op id="forgejo-drbd-primary-monitor" name="monitor" interval="5s" role="Promoted" timeout="20s"/>
                  <op id="forgejo-drbd-secondary-monitor" name="monitor" interval="7s" role="Unpromoted" timeout="20s"/>
                </operations>
              </primitive>
            </clone>
            <group id="forgejo-app">
              <meta_attributes id="forgejo-app-meta">
                <nvpair id="forgejo-app-target" name="target-role" value="Stopped"/>
              </meta_attributes>
              <primitive id="forgejo-filesystem" class="ocf" provider="heartbeat" type="Filesystem">
                <instance_attributes id="forgejo-filesystem-params">
                  <nvpair id="forgejo-filesystem-device" name="device" value="${device}"/>
                  <nvpair id="forgejo-filesystem-directory" name="directory" value="${stateDir}"/>
                  <nvpair id="forgejo-filesystem-type" name="fstype" value="ext4"/>
                </instance_attributes>
                <operations>
                  <op id="forgejo-filesystem-monitor" name="monitor" interval="10s" timeout="20s"/>
                </operations>
              </primitive>
              <primitive id="forgejo-web" class="systemd" type="forgejo">
                <operations>
                  <op id="forgejo-web-start" name="start" interval="0" timeout="150s"/>
                  <op id="forgejo-web-stop" name="stop" interval="0" timeout="120s"/>
                  <op id="forgejo-web-monitor" name="monitor" interval="10s" timeout="20s"/>
                </operations>
              </primitive>
              <primitive id="forgejo-vip" class="ocf" provider="heartbeat" type="IPaddr2">
                <instance_attributes id="forgejo-vip-address">
                  <nvpair id="forgejo-vip-ip" name="ip" value="${vip}"/>
                  <nvpair id="forgejo-vip-netmask" name="cidr_netmask" value="24"/>
                </instance_attributes>
                ${vipInterfaces}
                <operations>
                  <op id="forgejo-vip-monitor" name="monitor" interval="10s" timeout="20s"/>
                </operations>
              </primitive>
            </group>
          </resources>
          <constraints>
            <rsc_location id="forgejo-prefer-rock" rsc="forgejo-replicas">
              <rule id="forgejo-prefer-rock-rule" role="Promoted" score="100">
                <expression id="forgejo-rock-node" attribute="#uname" operation="eq" value="rock3b"/>
              </rule>
            </rsc_location>
            ${lib.optionalString (member.witness == null) ''
              <rsc_location id="forgejo-no-ryzen-primary" rsc="forgejo-replicas">
                <rule id="forgejo-no-ryzen-primary-rule" role="Promoted" score="-INFINITY">
                  <expression id="forgejo-ryzen-node" attribute="#uname" operation="eq" value="ryzen"/>
                </rule>
              </rsc_location>
            ''}
            <rsc_colocation id="forgejo-app-on-primary" rsc="forgejo-app" with-rsc="forgejo-replicas" with-rsc-role="Promoted" score="INFINITY"/>
            <rsc_order id="forgejo-promote-before-app" first="forgejo-replicas" first-action="promote" then="forgejo-app" then-action="start" kind="Mandatory" symmetrical="true"/>
          </constraints>
        </configuration>
      '';
    })
    (lib.mkIf ha.forgejo.enable {
      assertions = [
        {
          assertion = member.enable && forgejo.enable;
          message = "Pacemaker-managed Forgejo requires a configured SBC cluster member and VIP.";
        }
      ];

      services.forgejo = {
        inherit stateDir user;
        group = user;
        settings.server.SSH_DOMAIN = vip;
        dump.backupDir = "/var/backup/forgejo-ha";
      };

      users.users.${user} = {
        uid = 780;
        group = user;
        home = stateDir;
        isSystemUser = true;
      };
      users.groups.${user}.gid = 780;

      networking.firewall.extraInputRules = ''
        iifname "${member.interface}" ip saddr { ${lib.concatStringsSep ", " tunnelSources} } ip daddr ${vip} tcp dport 3000 accept
        iifname "${member.interface}" ip saddr 192.168.11.0/24 ip daddr ${vip} tcp dport 2222 accept
      '';

      systemd.services = {
        forgejo = {
          wantedBy = lib.mkForce [ ];
          wants = [ "forgejo-dump.timer" ];
          restartIfChanged = false;
          unitConfig = mountAssertions;
          preStart = lib.mkBefore checkMount;
          serviceConfig = {
            Restart = lib.mkForce "no";
            TimeoutStartSec = "120s";
            TimeoutStopSec = "90s";
          };
        };
        forgejo-secrets = {
          partOf = [ activeUnit ];
          restartIfChanged = false;
          unitConfig = mountAssertions;
          preStart = lib.mkBefore checkMount;
        };
        forgejo-dump = {
          partOf = [ activeUnit ];
          restartIfChanged = false;
          unitConfig = mountAssertions // {
            Requisite = activeUnit;
          };
          preStart = checkMount;
          serviceConfig = {
            TimeoutStopSec = "15s";
          }
          // lib.optionalAttrs (config.networking.hostName == "cubiea5e") {
            MemoryHigh = "768M";
            MemoryMax = "1G";
          };
        };
      };
      systemd.timers.forgejo-dump = {
        wantedBy = lib.mkForce [ ];
        partOf = [ activeUnit ];
      };
    })
  ];
}
