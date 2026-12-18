{ config, lib, ... }:
{
  imports = [ ../../modules/system/server/node-exporter.nix ];

  services.prometheus.exporters.node.listenAddress = "0.0.0.0";

  networking.firewall.extraInputRules = ''
    ${lib.optionalString config.homelab.ha.threeVotingMembers ''
      iifname "end1" ip saddr 192.168.11.201 ip daddr 192.168.11.103 tcp dport ${toString config.services.prometheus.exporters.node.port} accept
    ''}
    ip saddr 192.168.11.101 ip daddr 192.168.11.103 tcp dport ${toString config.services.prometheus.exporters.node.port} accept
  '';
}
