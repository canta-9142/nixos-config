{ config, ... }:
let
  addresses = import ../../lib/ha-deploy-nodes.nix;
in
{
  imports = [
    ../../modules/system/server/node-exporter.nix
    ../../modules/system/server/prometheus.nix
  ];

  services.prometheus.exporters.node.listenAddress = "0.0.0.0";

  networking.firewall.extraInputRules = ''
    iifname "end1" ip saddr { ${addresses.rock3b}, ${addresses.ryzen} } ip daddr ${addresses.cubiea5e} tcp dport ${toString config.services.prometheus.exporters.node.port} accept
  '';
}
