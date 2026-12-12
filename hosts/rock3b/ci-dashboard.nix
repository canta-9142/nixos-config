{ lib }:
let
  prometheus = {
    type = "prometheus";
    uid = "prometheus";
  };
  tempo = {
    type = "tempo";
    uid = "tempo";
  };
  prometheusQuery = expr: {
    refId = "A";
    datasource = prometheus;
    format = "table";
    instant = true;
    range = false;
    inherit expr;
  };
  field = name: properties: {
    matcher = {
      id = "byName";
      options = name;
    };
    properties = lib.mapAttrsToList (id: value: { inherit id value; }) properties;
  };
  grid = x: y: w: h: {
    inherit
      x
      y
      w
      h
      ;
  };
in
{
  uid = "nix-ci";
  title = "Nix CI";
  schemaVersion = 41;
  time = {
    from = "now-7d";
    to = "now";
  };
  refresh = "5s";
  links = [
    {
      title = "Forgejo Actions";
      type = "link";
      url = "https://git.floating-gate.com/jinji/nixos-config/actions";
    }
  ];
  panels = [
    {
      id = 1;
      title = "実行中の CI";
      type = "table";
      gridPos = grid 0 0 18 9;
      datasource = prometheus;
      targets = [
        (prometheusQuery ''
          (time() - nix_ci_activity_started_seconds{job="nix-ci"})
          and on(trace_id, scope_id)
          (time() - nix_ci_scope_heartbeat_seconds{job="nix-ci"} < 30)
        '')
      ];
      transformations = [
        {
          id = "organize";
          options = {
            excludeByName = lib.genAttrs [
              "Time"
              "activity_id"
              "instance"
              "job"
              "repository"
              "run_id"
              "scope_id"
              "trace_id"
              "commit"
            ] (_: true);
            indexByName = {
              run_number = 0;
              ci_job = 1;
              attempt = 2;
              kind = 3;
              activity = 4;
              Value = 5;
            };
            renameByName = {
              run_number = "Run";
              ci_job = "Job";
              attempt = "Attempt";
              kind = "種別";
              activity = "実行中の処理";
              Value = "経過";
            };
          };
        }
      ];
      options.sortBy = [
        {
          displayName = "経過";
          desc = true;
        }
      ];
      fieldConfig = {
        defaults.noValue = "—";
        overrides = [
          (field "経過" { unit = "s"; })
          (field "Run" {
            links = [
              {
                title = "Forgejo の実行を開く";
                url = "https://git.floating-gate.com/jinji/nixos-config/actions/runs/\${__value.raw}";
              }
            ];
          })
        ];
      };
    }
    {
      id = 2;
      title = "Ryzen の稼働ビルド数";
      type = "stat";
      gridPos = grid 18 0 6 5;
      datasource = prometheus;
      description = "nix-exporter がホスト全体で観測したビルド数。";
      targets = [
        (prometheusQuery ''
          nix_exporter_active_builds
          and on(instance, job) (nix_exporter_collection_success == 1)
          and on(instance, job) (up{job="nix-exporter"} == 1)
        '')
      ];
      fieldConfig.defaults.noValue = "取得不可";
      options = {
        colorMode = "none";
        graphMode = "none";
        textMode = "value";
        reduceOptions.calcs = [ "lastNotNull" ];
      };
    }
    {
      id = 3;
      title = "CI ライブ収集";
      type = "stat";
      gridPos = grid 18 5 6 4;
      datasource = prometheus;
      targets = [
        (prometheusQuery ''
          (up{job="nix-ci"} == bool 1)
          * on(instance, job) (node_textfile_scrape_error{job="nix-ci"} == bool 0)
          or on(instance, job) (0 * up{job="nix-ci"})
        '')
      ];
      fieldConfig.defaults = {
        noValue = "取得不可";
        mappings = [
          {
            type = "value";
            options = {
              "0".text = "エラー";
              "1".text = "正常";
            };
          }
        ];
      };
      options = {
        colorMode = "none";
        graphMode = "none";
        textMode = "value";
        reduceOptions.calcs = [ "lastNotNull" ];
      };
    }
    {
      id = 4;
      title = "完了した CI のトレース";
      description = "Span ID を開くと、各工程と derivation の所要時間をタイムラインで確認できます。";
      type = "table";
      gridPos = grid 0 9 24 15;
      datasource = tempo;
      targets = [
        {
          refId = "A";
          datasource = tempo;
          queryType = "traceql";
          tableType = "spans";
          query = ''
            { resource.service.name = "nix-cache-ci" && span.ci.scope = "job" }
            | select(span.ci.run_number, span.ci.result, span.ci.commit, span.ci.attempt)
          '';
          limit = 50;
        }
      ];
    }
  ];
}
