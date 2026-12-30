{
  config,
  lib,
  ...
}:
let
  addresses = import ../../lib/ha-deploy-nodes.nix;
  displayAddress = "192.168.11.151";
  displayPort = "9092";
  selector = ''job="node",instance=~"ryzen|rock3b|cubiea5e"'';
  idle = ''node_cpu_seconds_total{${selector},mode="idle"}'';
  available = "node_memory_MemAvailable_bytes{${selector}}";
  total = "node_memory_MemTotal_bytes{${selector}}";
  field = name: expr: ''label_replace(${expr},"field","${name}","","")'';
  query = lib.concatStringsSep " or " [
    (field "cpu" "100*(1-avg by(instance)(rate(${idle}[5m])))")
    (field "observed" "min by(instance)(timestamp(${idle}))")
    (field "memory" "100*(1-${available}/${total})")
    (field "memory_observed" "timestamp(${available})")
  ];
  # Keep distinct parallel activities with the same name, as in the live CI panel.
  active = ''
    max by(run_number,ci_job,attempt,kind,activity,activity_id) (
      (time() - nix_ci_activity_started_seconds{job="nix-ci"})
      and on(trace_id,scope_id) (time() - nix_ci_scope_heartbeat_seconds{job="nix-ci"} < 30)
    )
  '';
  # The unlabeled total distinguishes an idle runner (zero) from a failed scrape (no rows).
  ciQuery = ''
    (topk(12, ${active}) or count(${active}) or vector(0))
    and on() (up{job="nix-ci",instance="ryzen"} == 1)
    and on() (node_textfile_scrape_error{job="nix-ci",instance="ryzen"} == 0)
  '';
  displayRoute = name: expr: ''
    @display_${name} {
      remote_ip ${displayAddress}
      method GET
      expression `{http.request.uri} == "/display/v1/${name}"`
    }
    handle @display_${name} {
      reverse_proxy 127.0.0.1:${toString config.services.prometheus.port} {
        method GET
        rewrite /api/v1/query?query=${lib.escapeURL expr}
        header_up -Authorization
        header_up -Cookie
      }
    }
  '';
in
{
  imports = [
    ../../modules/system/server/node-exporter.nix
    ../../modules/system/server/nix-ci-monitoring.nix
    ../../modules/system/server/grafana-nodes.nix
  ];

  services.prometheus.exporters.node.listenAddress =
    lib.mkIf config.homelab.ha.threeVotingMembers "0.0.0.0";
  networking.firewall.extraInputRules = ''
    iifname "end0" ether saddr 00:80:e0:00:10:00 ip saddr ${displayAddress} ip daddr ${addresses.rock3b} tcp dport ${displayPort} accept
  ''
  + lib.optionalString config.homelab.ha.threeVotingMembers ''
    iifname "end0" ip saddr ${addresses.ryzen} ip daddr ${addresses.rock3b} tcp dport ${toString config.services.prometheus.exporters.node.port} accept
  '';

  # Keep Prometheus on loopback. The display cannot supply a query or a time range.
  services.caddy.virtualHosts."http://:${displayPort}" = {
    listenAddresses = [ "0.0.0.0" ];
    logFormat = "output stderr";
    extraConfig = ''
      ${displayRoute "nodes" query}
      ${displayRoute "ci" ciQuery}
      respond 404
    '';
  };
}
