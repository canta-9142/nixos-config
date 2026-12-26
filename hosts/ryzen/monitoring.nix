{ config, inputs, ... }:
let
  addresses = import ../../lib/ha-deploy-nodes.nix;
in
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
    iifname "enp39s0" ip saddr ${addresses.rock3b} ip daddr ${addresses.ryzen} tcp dport ${toString config.services.prometheus.exporters.node.port} accept
    iifname "enp39s0" ip saddr ${addresses.rock3b} ip daddr ${addresses.ryzen} tcp dport ${toString config.services.nix-exporter.port} accept
  '';
}
