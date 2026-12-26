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

        environment.etc."pacemaker/grafana.xml".text = import ./origin-xml.nix {
          inherit lib originNodes;
          inherit (cfg) vip;
          name = "grafana";
          healthUnit = "grafana-ha-health";
          interfaces = ha.probe.interfaces;
          preferred = {
            idSuffix = "prefer-rock";
            node = "rock3b";
          };
          excluded = {
            idSuffix = "exclude-cubie";
            node = "cubiea5e";
          };
        };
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
