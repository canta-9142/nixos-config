{
  config,
  inputs,
  lib,
  pkgs,
  ...
}:
let
  prometheus = config.services.prometheus;
  datasourceUid = "prometheus";
  scrapeInterval = "30s";
  dashboard = import ./node-dashboard.nix { inherit lib datasourceUid; };
in
{
  imports = [
    inputs.sops-nix.nixosModules.sops
    ../../modules/system/server/node-exporter.nix
    ./ci-monitoring.nix
  ];

  sops.secrets = lib.genAttrs [ "grafana_admin_password" "grafana_secret_key" ] (_: {
    sopsFile = ../../secrets/rock3b-grafana.yaml;
    owner = "grafana";
    restartUnits = [ "grafana.service" ];
  });

  systemd.additionalUpstreamSystemUnits = [ "systemd-time-wait-sync.service" ];
  systemd.services.grafana = {
    after = [ "systemd-time-wait-sync.service" ];
    requires = [ "systemd-time-wait-sync.service" ];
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
        static_configs = [
          {
            targets = [ "127.0.0.1:${toString prometheus.exporters.node.port}" ];
            labels.instance = "rock3b";
          }
          {
            targets = [ "192.168.11.201:9100" ];
            labels.instance = "ryzen";
          }
          {
            targets = [ "192.168.11.103:9100" ];
            labels.instance = "cubiea5e";
          }
        ];
      }
    ];
  };

  services.grafana = {
    enable = true;
    openFirewall = false;
    settings = {
      server = {
        http_addr = "127.0.0.1";
        http_port = 3001;
        domain = "telem.floating-gate.com";
        root_url = "https://telem.floating-gate.com/";
        enforce_domain = true;
      };
      security = {
        admin_password = "$__file{${config.sops.secrets.grafana_admin_password.path}}";
        secret_key = "$__file{${config.sops.secrets.grafana_secret_key.path}}";
        cookie_secure = true;
      };
      users.allow_sign_up = false;
      "auth.anonymous".enabled = false;
    };
    provision = {
      enable = true;
      datasources.settings.datasources = [
        {
          name = "Prometheus";
          uid = datasourceUid;
          type = "prometheus";
          access = "proxy";
          url = "http://127.0.0.1:${toString prometheus.port}";
          isDefault = true;
          editable = false;
          jsonData.timeInterval = scrapeInterval;
        }
      ];
      dashboards.settings.providers = [
        {
          name = "Node overview";
          type = "file";
          options.path = pkgs.writeTextDir "node-overview.json" (builtins.toJSON dashboard);
        }
      ];
    };
  };
}
