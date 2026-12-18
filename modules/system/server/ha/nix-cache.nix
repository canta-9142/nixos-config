{
  config,
  lib,
  pkgs,
  ...
}:
let
  ha = config.homelab.ha;
  cfg = ha.nixCache;
  origins = [
    "ryzen"
    "cubiea5e"
  ];
  isOrigin = lib.elem config.networking.hostName origins;
  originNodes = lib.filter (node: lib.elem node.name origins) ha.member.nodes;
  domain = "cache.floating-gate.com";
  port = "8081";
  health = pkgs.writeShellApplication {
    name = "nix-cache-ha-health";
    runtimeInputs = with pkgs; [
      coreutils
      curl
      gnugrep
      systemd
    ];
    text = ''
      probe() {
        curl --fail --silent --show-error --max-time 4 -H 'Host: ${domain}' \
          'http://127.0.0.1:${port}/nix-cache-info' |
          grep -Fx 'StoreDir: /nix/store' >/dev/null
      }
      probe
      systemd-notify --ready
      while sleep 5; do
        probe
      done
    '';
  };
  vipInterfaces = lib.concatMapStrings (node: ''
    <instance_attributes id="nix-cache-vip-${node.name}">
      <rule id="nix-cache-vip-rule-${node.name}" score="INFINITY">
        <expression id="nix-cache-vip-node-${node.name}" attribute="#uname" operation="eq" value="${node.name}"/>
      </rule>
      <nvpair id="nix-cache-vip-nic-${node.name}" name="nic" value="${
        ha.probe.interfaces.${node.name}
      }"/>
    </instance_attributes>
  '') originNodes;
in
{
  options.homelab.ha.nixCache = {
    enable = lib.mkEnableOption "Pacemaker-managed Nix binary cache";
    vip = lib.mkOption {
      type = lib.types.strMatching "192[.]168[.]11[.](25[0-4]|2[0-4][0-9]|1[0-9][0-9]|[1-9][0-9]|[1-9])";
      description = "Reserved LAN address for the Nix binary cache.";
    };
    tunnelId = lib.mkOption {
      type = lib.types.nullOr (lib.types.strMatching "[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}");
      default = null;
      description = "Dedicated reverse tunnel for the public Nix binary cache.";
    };
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      {
        assertions = [
          {
            assertion = ha.threeVotingMembers && ha.member.enable;
            message = "The Nix cache VIP requires the three-voting-member cluster.";
          }
          {
            assertion =
              cfg.vip != ha.forgejo.vip
              && (!ha.blog.enable || cfg.vip != ha.blog.vip)
              && (!ha.grafana.enable || cfg.vip != ha.grafana.vip)
              && lib.all (node: node.address != cfg.vip) ha.member.nodes;
            message = "The Nix cache VIP needs a distinct usable LAN host address.";
          }
        ];

        environment.etc."pacemaker/nix-cache.xml".text = ''
          <configuration>
            <resources>
              <group id="nix-cache-origin">
                <meta_attributes id="nix-cache-origin-meta">
                  <nvpair id="nix-cache-origin-target" name="target-role" value="Stopped"/>
                  <nvpair id="nix-cache-origin-stickiness" name="resource-stickiness" value="200"/>
                </meta_attributes>
                <primitive id="nix-cache-origin-health" class="systemd" type="nix-cache-ha-health">
                  <meta_attributes id="nix-cache-health-meta">
                    <nvpair id="nix-cache-health-migration-threshold" name="migration-threshold" value="1"/>
                    <nvpair id="nix-cache-health-failure-timeout" name="failure-timeout" value="60s"/>
                  </meta_attributes>
                  <operations>
                    <op id="nix-cache-health-monitor" name="monitor" interval="5s" timeout="10s"/>
                  </operations>
                </primitive>
                <primitive id="nix-cache-vip" class="ocf" provider="heartbeat" type="IPaddr2">
                  <instance_attributes id="nix-cache-vip-address">
                    <nvpair id="nix-cache-ip" name="ip" value="${cfg.vip}"/>
                    <nvpair id="nix-cache-netmask" name="cidr_netmask" value="24"/>
                  </instance_attributes>
                  ${vipInterfaces}
                  <operations>
                    <op id="nix-cache-vip-monitor" name="monitor" interval="5s" timeout="10s"/>
                  </operations>
                </primitive>
              </group>
            </resources>
            <constraints>
              <rsc_location id="nix-cache-prefer-ryzen" rsc="nix-cache-origin" node="ryzen" score="100"/>
              <rsc_location id="nix-cache-exclude-rock" rsc="nix-cache-origin" node="rock3b" score="-INFINITY"/>
            </constraints>
          </configuration>
        '';
      }
      (lib.mkIf isOrigin {
        services.caddy.virtualHosts."http://:${port}".listenAddresses = lib.mkForce [ "0.0.0.0" ];
        networking.firewall.extraInputRules = ''
          iifname "${ha.member.interface}" ip saddr { ${
            lib.concatMapStringsSep ", " (node: node.address) originNodes
          } } ip daddr ${cfg.vip} tcp dport ${port} accept
        '';

        systemd.services.nix-cache-ha-health = {
          description = "Check the Nix binary cache endpoint";
          after = [ "caddy.service" ];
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
            ingress.${domain} = "http://${cfg.vip}:${port}";
            default = "http_status:404";
          };
        };
        systemd.services."cloudflared-tunnel-${cfg.tunnelId}".unitConfig.ConditionPathExists =
          "/var/lib/cloudflared/${cfg.tunnelId}.json";
      })
    ]
  );
}
