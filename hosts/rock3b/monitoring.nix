{
  config,
  lib,
  ...
}:
let
  addresses = import ../../lib/ha-deploy-nodes.nix;
in
{
  imports = [
    ../../modules/system/server/node-exporter.nix
    ../../modules/system/server/prometheus.nix
    ../../modules/system/server/nix-ci-monitoring.nix
    ../../modules/system/server/grafana-nodes.nix
  ];

  services.prometheus.exporters.node.listenAddress =
    lib.mkIf config.homelab.ha.threeVotingMembers "0.0.0.0";
  networking.firewall.extraInputRules = lib.mkIf config.homelab.ha.threeVotingMembers ''
    iifname "end0" ip saddr { ${addresses.ryzen}, ${addresses.cubiea5e} } ip daddr ${addresses.rock3b} tcp dport ${toString config.services.prometheus.exporters.node.port} accept
  '';
}
