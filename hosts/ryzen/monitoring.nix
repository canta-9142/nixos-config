{ config, inputs, ... }:
{
  imports = [
    ../../modules/system/server/grafana-nodes.nix
    ../../modules/system/server/nix-ci-monitoring.nix
    ../../modules/system/server/node-exporter.nix
    inputs.nix-exporter.nixosModules.default
  ];

  services.prometheus.exporters.node.listenAddress = "0.0.0.0";

  services.nix-exporter = {
    enable = true;
    listenAddress = "0.0.0.0";
  };

  networking.firewall.extraInputRules = ''
    iifname "enp39s0" ip saddr 192.168.11.101 ip daddr 192.168.11.201 tcp dport ${toString config.services.prometheus.exporters.node.port} accept
    iifname "enp39s0" ip saddr 192.168.11.101 ip daddr 192.168.11.201 tcp dport ${toString config.services.nix-exporter.port} accept
  '';
}
