{
  config,
  lib,
  pkgs,
  ...
}:
let
  ha = config.homelab.ha;
  cfg = ha.grafana;
  hostname = config.networking.hostName;
  origins = [
    "rock3b"
    "ryzen"
  ];
  isOrigin = lib.elem hostname origins;
  originNodes = lib.filter (node: lib.elem node.name origins) ha.member.nodes;
  grafana = config.services.grafana.settings.server;
  health = pkgs.writeShellApplication {
    name = "grafana-ha-health";
    runtimeInputs = with pkgs; [
      coreutils
      curl
      jq
      systemd
    ];
    text = ''
      probe() {
        curl --fail --silent --show-error --max-time 4 -H 'Host: ${grafana.domain}' \
          'http://127.0.0.1:${toString grafana.http_port}/api/health' |
          jq --exit-status '.database == "ok"' >/dev/null
      }
      probe
      systemd-notify --ready
      while sleep 5; do
        probe
      done
    '';
  };
  vipInterfaces = lib.concatMapStrings (node: ''
    <instance_attributes id="grafana-vip-${node.name}">
      <rule id="grafana-vip-rule-${node.name}" score="INFINITY">
        <expression id="grafana-vip-node-${node.name}" attribute="#uname" operation="eq" value="${node.name}"/>
      </rule>
      <nvpair id="grafana-vip-nic-${node.name}" name="nic" value="${ha.probe.interfaces.${node.name}}"/>
    </instance_attributes>
  '') originNodes;
in
{
  options.homelab.ha.grafana = {
    enable = lib.mkEnableOption "Pacemaker-managed Grafana origin";
    vip = lib.mkOption {
      type = lib.types.strMatching "192[.]168[.]11[.](25[0-4]|2[0-4][0-9]|1[0-9][0-9]|[1-9][0-9]|[1-9])";
      description = "Reserved LAN address for Grafana, shared by all cluster members.";
    };
    tunnelId = lib.mkOption {
      type = lib.types.nullOr (lib.types.strMatching "[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}");
      default = null;
      description = "Dedicated Grafana Cloudflare Tunnel UUID.";
    };
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      {
        assertions = [
          {
            assertion = ha.threeVotingMembers && ha.member.enable;
            message = "The Grafana VIP requires the three-voting-member cluster.";
          }
          {
            assertion =
              cfg.vip != ha.forgejo.vip
              && (!ha.blog.enable || cfg.vip != ha.blog.vip)
              && lib.all (node: node.address != cfg.vip) ha.member.nodes;
            message = "The Grafana VIP needs a distinct usable LAN host address.";
          }
          {
            assertion = !isOrigin || config.services.grafana.enable;
            message = "Both Grafana origin nodes must enable Grafana.";
          }
        ];

        environment.etc."pacemaker/grafana.xml".text = ''
          <configuration>
            <resources>
              <group id="grafana-origin">
                <meta_attributes id="grafana-origin-meta">
                  <nvpair id="grafana-origin-target" name="target-role" value="Stopped"/>
                  <nvpair id="grafana-origin-stickiness" name="resource-stickiness" value="200"/>
                </meta_attributes>
                <primitive id="grafana-origin-health" class="systemd" type="grafana-ha-health">
                  <meta_attributes id="grafana-health-meta">
                    <nvpair id="grafana-health-migration-threshold" name="migration-threshold" value="1"/>
                    <nvpair id="grafana-health-failure-timeout" name="failure-timeout" value="60s"/>
                  </meta_attributes>
                  <operations>
                    <op id="grafana-health-monitor" name="monitor" interval="5s" timeout="10s"/>
                  </operations>
                </primitive>
                <primitive id="grafana-vip" class="ocf" provider="heartbeat" type="IPaddr2">
                  <instance_attributes id="grafana-vip-address">
                    <nvpair id="grafana-ip" name="ip" value="${cfg.vip}"/>
                    <nvpair id="grafana-netmask" name="cidr_netmask" value="24"/>
                  </instance_attributes>
                  ${vipInterfaces}
                  <operations>
                    <op id="grafana-vip-monitor" name="monitor" interval="5s" timeout="10s"/>
                  </operations>
                </primitive>
              </group>
            </resources>
            <constraints>
              <rsc_location id="grafana-prefer-rock" rsc="grafana-origin" node="rock3b" score="100"/>
              <rsc_location id="grafana-exclude-cubie" rsc="grafana-origin" node="cubiea5e" score="-INFINITY"/>
            </constraints>
          </configuration>
        '';
      }
      (lib.mkIf isOrigin {
        services.grafana.settings.server.http_addr = "0.0.0.0";
        networking.firewall.extraInputRules = ''
          iifname "${ha.member.interface}" ip saddr { ${
            lib.concatMapStringsSep ", " (node: node.address) originNodes
          } } ip daddr ${cfg.vip} tcp dport ${toString grafana.http_port} accept
        '';

        systemd.services.grafana-ha-health = {
          description = "Check the Grafana HTTP API and database";
          after = [ "grafana.service" ];
          restartIfChanged = false;
          serviceConfig = {
            Type = "notify";
            NotifyAccess = "all";
            DynamicUser = true;
            Restart = "no";
            ExecStart = lib.getExe health;
          };
        };
      })
      (lib.mkIf (isOrigin && cfg.tunnelId != null) {
        services.cloudflared = {
          enable = true;
          tunnels.${cfg.tunnelId} = {
            credentialsFile = "/var/lib/cloudflared/${cfg.tunnelId}.json";
            ingress.${grafana.domain} = "http://${cfg.vip}:${toString grafana.http_port}";
            default = "http_status:404";
          };
        };
        systemd.services."cloudflared-tunnel-${cfg.tunnelId}".unitConfig.ConditionPathExists =
          "/var/lib/cloudflared/${cfg.tunnelId}.json";
      })
    ]
  );
}
