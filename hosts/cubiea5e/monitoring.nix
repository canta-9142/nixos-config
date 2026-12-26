{ config, lib, ... }:
let
  addresses = import ../../lib/ha-deploy-nodes.nix;
in
{
  imports = [ ../../modules/system/server/node-exporter.nix ];

  services.prometheus.exporters.node.listenAddress = "0.0.0.0";

  networking.firewall.extraInputRules = ''
    ${lib.optionalString config.homelab.ha.threeVotingMembers ''
      iifname "end1" ip saddr ${addresses.ryzen} ip daddr ${addresses.cubiea5e} tcp dport ${toString config.services.prometheus.exporters.node.port} accept
    ''}
    ip saddr ${addresses.rock3b} ip daddr ${addresses.cubiea5e} tcp dport ${toString config.services.prometheus.exporters.node.port} accept
  '';
}
