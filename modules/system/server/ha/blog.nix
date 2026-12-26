{
  config,
  lib,
  pkgs,
  ...
}:
let
  ha = config.homelab.ha;
  cfg = ha.blog;
  hostname = config.networking.hostName;
  origins = [
    "ryzen"
    "cubiea5e"
  ];
  isOrigin = lib.elem hostname origins;
  originNodes = lib.filter (node: lib.elem node.name origins) ha.member.nodes;
  health = pkgs.writeShellApplication {
    name = "floating-gate-ha-health";
    runtimeInputs = with pkgs; [
      coreutils
      curl
      systemd
    ];
    text = ''
      probe() {
        curl --fail-early --fail --silent --show-error --max-time 4 \
          -H 'Host: floating-gate.com' -o /dev/null \
          -A 'Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36' \
          http://127.0.0.1:8082/ -o /dev/null http://127.0.0.1:8082/rss.xml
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
  options.homelab.ha.blog = {
    enable = lib.mkEnableOption "Pacemaker-managed floating-gate blog origin";
    vip = lib.mkOption {
      type = lib.types.strMatching "192[.]168[.]11[.](25[0-4]|2[0-4][0-9]|1[0-9][0-9]|[1-9][0-9]|[1-9])";
      description = "Reserved LAN address for the blog, shared by all cluster members.";
    };
    tunnelId = lib.mkOption {
      type = lib.types.nullOr (lib.types.strMatching "[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}");
      default = null;
      description = "Dedicated blog Cloudflare Tunnel UUID, after the LAN VIP is verified.";
    };
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      {
        assertions = [
          {
            assertion = ha.threeVotingMembers && ha.member.enable;
            message = "The blog VIP requires the three-voting-member cluster.";
          }
          {
            assertion = cfg.vip != ha.forgejo.vip && lib.all (node: node.address != cfg.vip) ha.member.nodes;
            message = "The blog VIP needs a distinct usable LAN host address.";
          }
        ];

        environment.etc."pacemaker/blog.xml".text = import ./origin-xml.nix {
          inherit lib originNodes;
          inherit (cfg) vip;
          name = "blog";
          healthUnit = "floating-gate-ha-health";
          interfaces = ha.probe.interfaces;
          preferred = {
            idSuffix = "prefer-ryzen";
            node = "ryzen";
          };
          excluded = {
            idSuffix = "exclude-rock";
            node = "rock3b";
          };
        };
      }
      (lib.mkIf isOrigin {
        networking.firewall.extraInputRules = ''
          iifname "${ha.member.interface}" ip saddr { ${
            lib.concatMapStringsSep ", " (node: node.address) originNodes
          } } ip daddr ${cfg.vip} tcp dport 8082 accept
        '';

        systemd.services.floating-gate-ha-health = {
          description = "Check the blog origin through Caddy and Anubis";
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
            ingress."floating-gate.com" = "http://${cfg.vip}:8082";
            default = "http_status:404";
          };
        };
        systemd.services."cloudflared-tunnel-${cfg.tunnelId}".unitConfig.ConditionPathExists =
          "/var/lib/cloudflared/${cfg.tunnelId}.json";
      })
    ]
  );
}
