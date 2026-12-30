{
  config,
  lib,
  pkgs,
  ...
}:
let
  ha = config.homelab.ha;
  cfg = ha.prometheus;
  display = config.homelab.prometheus.display;
  hostname = config.networking.hostName;
  origins = [
    "rock3b"
    "ryzen"
    "cubiea5e"
  ];
  isOrigin = lib.elem hostname origins;
  originNodes = lib.filter (node: lib.elem node.name origins) ha.member.nodes;
  prometheusPort = config.services.prometheus.port;
  health = pkgs.writeShellApplication {
    name = "prometheus-ha-health";
    runtimeInputs = with pkgs; [
      coreutils
      curl
      jq
      systemd
    ];
    text = ''
      probe() {
        curl --fail --silent --show-error --max-time 2 \
          'http://127.0.0.1:${toString prometheusPort}/-/ready' >/dev/null
        curl --fail --silent --show-error --max-time 2 \
          'http://127.0.0.1:${toString display.port}/display/v1/nodes' |
          jq --exit-status '.status == "success"' >/dev/null
        curl --fail --silent --show-error --max-time 2 \
          'http://127.0.0.1:${toString display.port}/display/v1/ci' |
          jq --exit-status '.status == "success"' >/dev/null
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
  options.homelab.ha.prometheus = {
    enable = lib.mkEnableOption "Pacemaker-managed Prometheus display API origin";
    vip = lib.mkOption {
      type = lib.types.strMatching "192[.]168[.]11[.](25[0-4]|2[0-4][0-9]|1[0-9][0-9]|[1-9][0-9]|[1-9])";
      description = "Reserved LAN address for the Prometheus display API, shared by all cluster members.";
    };
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      {
        assertions = [
          {
            assertion = ha.threeVotingMembers && ha.member.enable;
            message = "The Prometheus VIP requires the three-voting-member cluster.";
          }
          {
            assertion =
              cfg.vip != ha.forgejo.vip
              && (!ha.blog.enable || cfg.vip != ha.blog.vip)
              && (!ha.grafana.enable || cfg.vip != ha.grafana.vip)
              && (!ha.nixCache.enable || cfg.vip != ha.nixCache.vip)
              && lib.all (node: node.address != cfg.vip) ha.member.nodes;
            message = "The Prometheus VIP needs a distinct usable LAN host address.";
          }
          {
            assertion = !isOrigin || (config.services.prometheus.enable && config.services.caddy.enable);
            message = "All Prometheus origin nodes must enable Prometheus and Caddy.";
          }
        ];

        environment.etc."pacemaker/prometheus.xml".text = import ./origin-xml.nix {
          inherit lib originNodes;
          inherit (cfg) vip;
          name = "prometheus";
          healthUnit = "prometheus-ha-health";
          interfaces = ha.probe.interfaces;
          preferred = {
            idSuffix = "prefer-rock";
            node = "rock3b";
          };
        };
      }
      (lib.mkIf isOrigin {
        services.caddy.virtualHosts."http://:${toString display.port}".listenAddresses = lib.mkForce [
          "0.0.0.0"
        ];
        networking.firewall.extraInputRules = ''
          iifname "${ha.member.interface}" ether saddr ${display.mac} ip saddr ${display.address} ip daddr ${cfg.vip} tcp dport ${toString display.port} accept
        '';

        systemd.services.prometheus-ha-health = {
          description = "Check Prometheus readiness and the display API proxy";
          after = [
            "caddy.service"
            "prometheus.service"
          ];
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
    ]
  );
}
