{ historyUrl }:
let
  history = {
    type = "yesoreyeram-infinity-datasource";
    uid = "nix-ci-history";
  };
  column = selector: text: type: { inherit selector text type; };
  variable = name: value: {
    inherit name;
    type = "textbox";
    hide = 2;
    query = value;
    current = {
      text = value;
      inherit value;
    };
  };
in
{
  uid = "nix-ci-derivations";
  title = "Nix CI · Derivation の差分";
  schemaVersion = 41;
  templating.list = [
    (variable "trace" "none")
    (variable "phase" "all")
  ];
  links = [
    {
      title = "Nix CI の履歴";
      type = "link";
      url = "/d/nix-ci/nix-ci";
    }
  ];
  panels = [
    {
      id = 1;
      title = "今回と前回成功の derivation";
      description = "ストア名で比較します。実ビルド時間は各名前の重複区間を除いた観測時間です。";
      type = "table";
      gridPos = {
        x = 0;
        y = 0;
        w = 24;
        h = 23;
      };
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
          url = "${historyUrl}/api/ci-derivations?trace=\${trace}&phase=\${phase}";
          root_selector = "rows";
          columns = [
            (column "phase" "工程" "string")
            (column "name" "ストア名" "string")
            (column "change" "差分" "string")
            (column "run" "今回" "string")
            (column "current_observation" "今回の観測" "string")
            (column "current_seconds" "今回の実ビルド時間" "number")
            (column "previous_run" "前回成功" "string")
            (column "previous_observation" "前回の観測" "string")
            (column "previous_seconds" "前回の実ビルド時間" "number")
            (column "delta_seconds" "実ビルド時間差" "number")
            (column "current_paths" "今回のストアパス" "string")
            (column "previous_paths" "前回のストアパス" "string")
          ];
        }
      ];
      fieldConfig = {
        defaults.noValue = "—";
        overrides =
          map
            (name: {
              matcher = {
                id = "byName";
                options = name;
              };
              properties = [
                {
                  id = "unit";
                  value = "s";
                }
              ];
            })
            [
              "今回の実ビルド時間"
              "前回の実ビルド時間"
              "実ビルド時間差"
            ];
      };
    }
  ];
}
