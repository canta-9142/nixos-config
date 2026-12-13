{ lib, historyUrl }:
let
  prometheus = {
    type = "prometheus";
    uid = "prometheus";
  };
  history = {
    type = "yesoreyeram-infinity-datasource";
    uid = "nix-ci-history";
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
  historyColumn = selector: text: type: { inherit selector text type; };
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
      title = "完了した CI と前回成功比";
      description = "同じ Job の直近の成功と比較します。Run は今回のトレース、前回比は2つのトレース、Derivation は工程ごとの差分を開きます。";
      type = "table";
      gridPos = grid 0 9 24 15;
      datasource = history;
      targets = [
        {
          refId = "A";
          datasource = history;
          type = "json";
          source = "url";
          url_options.method = "GET";
          parser = "backend";
          format = "table";
          url = "${historyUrl}/api/ci-history?from=\${__from}&to=\${__to}";
          root_selector = "rows";
          columns = [
            (historyColumn "started" "開始時刻" "timestamp_epoch_ms")
            (historyColumn "run" "Run / Attempt" "string")
            (historyColumn "job" "Job" "string")
            (historyColumn "commit" "Commit" "string")
            (historyColumn "result" "結果" "string")
            (historyColumn "phase" "工程" "string")
            (historyColumn "seconds" "所要時間" "number")
            (historyColumn "previous_run" "前回成功" "string")
            (historyColumn "previous_seconds" "前回の所要時間" "number")
            (historyColumn "delta_seconds" "前回比" "number")
            (historyColumn "derivations" "Derivation" "string")
            (historyColumn "trace_url" "trace_url" "string")
            (historyColumn "comparison_url" "comparison_url" "string")
            (historyColumn "derivation_url" "derivation_url" "string")
          ];
        }
      ];
      fieldConfig = {
        defaults.noValue = "—";
        overrides = [
          (field "trace_url" { "custom.hidden" = true; })
          (field "comparison_url" { "custom.hidden" = true; })
          (field "derivation_url" { "custom.hidden" = true; })
          (field "所要時間" { unit = "s"; })
          (field "前回の所要時間" { unit = "s"; })
          (field "Run / Attempt" {
            links = [
              {
                title = "今回のトレースを開く";
                url = "\${__data.fields.trace_url}";
              }
            ];
          })
          (field "前回比" {
            unit = "s";
            links = [
              {
                title = "今回と前回のトレースを比較する";
                url = "\${__data.fields.comparison_url}";
              }
            ];
          })
          (field "Derivation" {
            links = [
              {
                title = "この工程の derivation を比較する";
                url = "\${__data.fields.derivation_url}";
              }
            ];
          })
        ];
      };
    }
  ];
}
