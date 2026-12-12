{ lib, pkgs, ... }:
let
  retentionDays = 7;
  traceRetention = "${toString (retentionDays * 24)}h";
  historyPort = 3210;
  historyUrl = "http://127.0.0.1:${toString historyPort}";
  tempoConfig = (pkgs.formats.yaml { }).generate "tempo-ci.yaml" {
    server = {
      http_listen_address = "127.0.0.1";
      http_listen_port = 3200;
      grpc_listen_address = "127.0.0.1";
    };
    memberlist.bind_addr = [ "127.0.0.1" ];
    distributor.receivers.otlp.protocols.grpc.endpoint = "127.0.0.1:4417";
    storage.trace = {
      backend = "local";
      wal.path = "/var/lib/tempo/wal";
      local.path = "/var/lib/tempo/blocks";
    };
    live_store = {
      wal = {
        path = "/var/lib/tempo/live";
        ingestion_time_range_slack = "13h";
      };
      shutdown_marker_dir = "/var/lib/tempo/shutdown-marker";
    };
    backend_scheduler = {
      local_work_path = "/var/lib/tempo/scheduler";
      provider.compaction.compaction.block_retention = traceRetention;
    };
    backend_worker.compaction.block_retention = traceRetention;
    usage_report.reporting_enabled = false;
  };
  dashboard = import ./ci-dashboard.nix { inherit lib historyUrl; };
  derivationsDashboard = import ./ci-derivations-dashboard.nix { inherit historyUrl; };
in
{
  systemd.services = {
    tempo = {
      description = "Grafana Tempo for Nix CI traces";
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        ExecStart = "${pkgs.tempo}/bin/tempo -target=all -config.file=${tempoConfig}";
        DynamicUser = true;
        StateDirectory = "tempo";
        WorkingDirectory = "/var/lib/tempo";
        Restart = "on-failure";
      };
    };

    nix-ci-history = {
      description = "Compare Nix CI run durations from Tempo";
      wantedBy = [ "multi-user.target" ];
      after = [ "tempo.service" ];
      serviceConfig = {
        ExecStart = "${pkgs.python3}/bin/python3 ${../../scripts/nix-ci-history.py} --port ${toString historyPort} --tempo-url http://127.0.0.1:3200 --retention-days ${toString retentionDays}";
        DynamicUser = true;
        Restart = "on-failure";
      };
    };

    opentelemetry-collector = {
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      serviceConfig.RestartSec = 5;
    };
  };

  services = {
    opentelemetry-collector = {
      enable = true;
      settings = {
        receivers.otlp.protocols.http.endpoint = "192.168.11.101:4318";
        processors.batch = { };
        exporters.otlp_grpc = {
          endpoint = "127.0.0.1:4417";
          tls.insecure = true;
        };
        service.pipelines.traces = {
          receivers = [ "otlp" ];
          processors = [ "batch" ];
          exporters = [ "otlp_grpc" ];
        };
      };
    };

    prometheus.scrapeConfigs = [
      {
        job_name = "nix-ci";
        scrape_interval = "5s";
        scrape_timeout = "4s";
        static_configs = [
          {
            targets = [ "192.168.11.201:9100" ];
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
            targets = [ "192.168.11.201:9110" ];
            labels.instance = "ryzen";
          }
        ];
      }
    ];

    grafana.declarativePlugins = [
      pkgs.grafanaPlugins.prometheus
      pkgs.grafanaPlugins.tempo
      pkgs.grafanaPlugins.yesoreyeram-infinity-datasource
    ];

    grafana.provision = {
      datasources.settings.datasources = [
        {
          name = "Tempo";
          uid = "tempo";
          type = "tempo";
          access = "proxy";
          url = "http://127.0.0.1:3200";
          editable = false;
        }
        {
          name = "Nix CI history";
          uid = "nix-ci-history";
          type = "yesoreyeram-infinity-datasource";
          access = "proxy";
          editable = false;
          jsonData.allowedHosts = [ historyUrl ];
        }
      ];
      dashboards.settings.providers = [
        {
          name = "Nix CI";
          type = "file";
          options.path = pkgs.writeTextDir "nix-ci.json" (builtins.toJSON dashboard);
        }
        {
          name = "Nix CI derivations";
          type = "file";
          options.path = pkgs.writeTextDir "nix-ci-derivations.json" (builtins.toJSON derivationsDashboard);
        }
      ];
    };
  };

  networking.firewall.extraInputRules = ''
    ip saddr 192.168.11.201 ip daddr 192.168.11.101 tcp dport 4318 accept
  '';
}
