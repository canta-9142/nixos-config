{
  config,
  lib,
  pkgs,
  ...
}:
let
  addresses = import ../../../lib/ha-deploy-nodes.nix;
  prometheus = config.services.prometheus;
  display = config.homelab.prometheus.display;
  isRyzen = config.networking.hostName == "ryzen";
  ryzenMetricsAddress = if isRyzen then "127.0.0.1" else addresses.ryzen;
  scrapeInterval = "30s";

  selector = ''job="node",instance=~"ryzen|rock3b|cubiea5e"'';
  idle = ''node_cpu_seconds_total{${selector},mode="idle"}'';
  available = "node_memory_MemAvailable_bytes{${selector}}";
  total = "node_memory_MemTotal_bytes{${selector}}";
  field = name: expr: ''label_replace(${expr},"field","${name}","","")'';
  nodesQuery = lib.concatStringsSep " or " [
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
  ciRunDirectory = "/run/homelab-display-ci";
  ciRunPoll = pkgs.writeShellApplication {
    name = "homelab-display-ci-poll";
    runtimeInputs = with pkgs; [ curl jq ];
    text = ''
      cd ${ciRunDirectory}
      trap 'rm -f run.tmp' EXIT
      if curl --fail --silent --show-error --max-time 5 \
        'https://git.floating-gate.com/api/v1/repos/jinji/nixos-config/actions/runs?ref=refs%2Fheads%2Fmain&page=1&limit=1' |
        jq --exit-status --compact-output '
          if (.workflow_runs | type) != "array" then error("invalid workflow_runs")
          else {workflow_runs: [.workflow_runs[:1][] | {index_in_repo, status}]} end
        ' > run.tmp; then
        mv run.tmp run.json
      else
        rm -f run.json
        exit 1
      fi
    '';
  };
  displayRoute = name: expr: ''
    @display_${name} {
      remote_ip 127.0.0.1 ${display.address}
      method GET
      expression `{http.request.uri} == "/display/v1/${name}"`
    }
    handle @display_${name} {
      reverse_proxy 127.0.0.1:${toString prometheus.port} {
        method GET
        rewrite /api/v1/query?query=${lib.escapeURL expr}
        header_up -Authorization
        header_up -Cookie
      }
    }
  '';
in
{
  options.homelab.prometheus.display = {
    address = lib.mkOption {
      type = lib.types.str;
      default = "192.168.11.151";
      description = "Reserved LAN IPv4 address of the homelab display gateway.";
    };
    mac = lib.mkOption {
      type = lib.types.str;
      default = "00:80:e0:00:10:00";
      description = "Ethernet MAC address of the homelab display gateway.";
    };
    port = lib.mkOption {
      type = lib.types.port;
      default = 9092;
      description = "TCP port serving the fixed-query display API.";
    };
  };

  config = {
    systemd.services.homelab-display-ci = {
      description = "Fetch the latest nixos-config Forgejo workflow run for Homelab Display";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe ciRunPoll;
        RuntimeDirectory = "homelab-display-ci";
        RuntimeDirectoryPreserve = "yes";
        TimeoutStartSec = "10s";
      };
    };

    systemd.timers.homelab-display-ci = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "5s";
        OnUnitInactiveSec = "15s";
        AccuracySec = "1s";
      };
    };

    services.prometheus = {
      enable = true;
      listenAddress = "127.0.0.1";
      globalConfig.scrape_interval = scrapeInterval;
      retentionTime = "15d";
      extraFlags = [ "--storage.tsdb.retention.size=2GB" ];
      scrapeConfigs = [
        {
          job_name = "node";
          metric_relabel_configs = [
            {
              source_labels = [ "__name__" ];
              regex = "nix_ci_.*";
              action = "drop";
            }
          ];
          static_configs =
            lib.mapAttrsToList
              (name: address: {
                targets = [
                  "${
                    if name == config.networking.hostName then "127.0.0.1" else address
                  }:${toString prometheus.exporters.node.port}"
                ];
                labels.instance = name;
              })
              {
                inherit (addresses) rock3b ryzen cubiea5e;
              };
        }
        {
          job_name = "nix-ci";
          scrape_interval = "5s";
          scrape_timeout = "4s";
          static_configs = [
            {
              targets = [ "${ryzenMetricsAddress}:9100" ];
              labels.instance = "ryzen";
            }
          ];
          metric_relabel_configs = [
            {
              source_labels = [ "__name__" ];
              regex = "nix_ci_.*|node_textfile_scrape_error";
              action = "keep";
            }
          ];
        }
        {
          job_name = "nix-exporter";
          scrape_interval = "5s";
          scrape_timeout = "4s";
          static_configs = [
            {
              targets = [ "${ryzenMetricsAddress}:9110" ];
              labels.instance = "ryzen";
            }
          ];
        }
      ];
    };

    # Keep Prometheus on loopback. The display cannot supply a query or a time range.
    services.caddy = {
      enable = true;
      virtualHosts."http://:${toString display.port}" = {
        listenAddresses = lib.mkDefault [ "127.0.0.1" ];
        logFormat = "output stderr";
        extraConfig = ''
          ${displayRoute "nodes" nodesQuery}
          ${displayRoute "ci" ciQuery}
          @display_ci_run {
            remote_ip 127.0.0.1 ${display.address}
            method GET
            expression `{http.request.uri} == "/display/v1/ci-run"`
          }
          handle @display_ci_run {
            root * ${ciRunDirectory}
            rewrite * /run.json
            file_server
          }
          respond 404
        '';
      };
    };
  };
}
