{
  config,
  lib,
  ...
}:
let
  addresses = import ../../lib/ha-deploy-nodes.nix;
  display = config.homelab.prometheus.display;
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
  networking.firewall.extraInputRules = ''
    # Temporary transition rule until the display switches from rock3b to the Prometheus VIP.
    iifname "end0" ether saddr ${display.mac} ip saddr ${display.address} ip daddr ${addresses.rock3b} tcp dport ${toString display.port} accept
  ''
  + lib.optionalString config.homelab.ha.threeVotingMembers ''
    iifname "end0" ip saddr { ${addresses.ryzen}, ${addresses.cubiea5e} } ip daddr ${addresses.rock3b} tcp dport ${toString config.services.prometheus.exporters.node.port} accept
  '';
}
