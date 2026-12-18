{
  config,
  lib,
  ...
}:
{
  imports = [
    ../../modules/system/server/node-exporter.nix
    ../../modules/system/server/nix-ci-monitoring.nix
    ../../modules/system/server/grafana-nodes.nix
  ];

  services.prometheus.exporters.node.listenAddress =
    lib.mkIf config.homelab.ha.threeVotingMembers "0.0.0.0";
  networking.firewall.extraInputRules = lib.mkIf config.homelab.ha.threeVotingMembers ''
    iifname "end0" ip saddr 192.168.11.201 ip daddr 192.168.11.101 tcp dport ${toString config.services.prometheus.exporters.node.port} accept
  '';
}
