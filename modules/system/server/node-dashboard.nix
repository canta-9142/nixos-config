{ lib, datasourceUid }:
let
  datasource = {
    type = "prometheus";
    uid = datasourceUid;
  };
  diskDevices = ''device=~"nvme[0-9]+n[0-9]+|sd[a-z]+|mmcblk[0-9]+"'';
  networkDevices = [
    ''instance=~"rock3b|cubiea5e",device=~"end0|end1"''
    ''instance="ryzen",device="enp39s0"''
  ];
  networkRate =
    metric:
    lib.concatMapStringsSep " or " (
      selector: ''rate(${metric}{job="node",${selector}}[5m])''
    ) networkDevices;
  metrics = [
    {
      title = "Scrape status";
      expr = ''up{job="node"}'';
      type = "stat";
      instant = true;
      mappings = [
        {
          type = "value";
          options = {
            "0" = {
              text = "Down";
              color = "red";
            };
            "1" = {
              text = "Up";
              color = "green";
            };
          };
        }
      ];
    }
    {
      title = "CPU busy";
      expr = ''100 * (1 - avg by (instance) (rate(node_cpu_seconds_total{job="node",mode="idle"}[5m])))'';
      unit = "percent";
    }
    {
      title = "Memory used";
      expr = ''100 * (1 - node_memory_MemAvailable_bytes{job="node"} / node_memory_MemTotal_bytes{job="node"})'';
      unit = "percent";
    }
    {
      title = "CPU temperature";
      expr = ''
        max by (instance) (
          node_thermal_zone_temp{job="node",instance="rock3b",type="cpu-thermal"}
          or
          node_thermal_zone_temp{job="node",instance="cubiea5e",type=~"cpu[04]-thermal"}
          or
          (
            node_hwmon_temp_celsius{job="node",instance="ryzen"}
            and on (instance, chip)
              node_hwmon_chip_names{job="node",instance="ryzen",chip_name="k10temp"}
            and on (instance, chip, sensor)
              node_hwmon_sensor_label{job="node",instance="ryzen",label=~"(?i)tctl"}
          )
        )
      '';
      unit = "celsius";
    }
    {
      title = "Root filesystem space available";
      expr = ''node_filesystem_avail_bytes{job="node",mountpoint="/"}'';
      unit = "bytes";
    }
    {
      title = "Disk read and write throughput";
      targets = [
        {
          expr = ''rate(node_disk_read_bytes_total{job="node",${diskDevices}}[5m])'';
          legend = "{{instance}} {{device}} read";
        }
        {
          expr = ''rate(node_disk_written_bytes_total{job="node",${diskDevices}}[5m])'';
          legend = "{{instance}} {{device}} write";
        }
      ];
      unit = "Bps";
    }
    {
      title = "Network receive and transmit throughput";
      targets = [
        {
          expr = networkRate "node_network_receive_bytes_total";
          legend = "{{instance}} {{device}} receive";
        }
        {
          expr = networkRate "node_network_transmit_bytes_total";
          legend = "{{instance}} {{device}} transmit";
        }
      ];
      unit = "Bps";
    }
    {
      title = "Root filesystem used";
      expr = ''
        100 * (1 - node_filesystem_avail_bytes{job="node",mountpoint="/"}
          / node_filesystem_size_bytes{job="node",mountpoint="/"})
      '';
      unit = "percent";
    }
  ];
in
{
  uid = "node-overview";
  title = "Node overview";
  schemaVersion = 39;
  editable = false;
  refresh = "30s";
  time = {
    from = "now-6h";
    to = "now";
  };
  panels = lib.imap0 (index: metric: {
    id = index + 1;
    inherit (metric) title;
    inherit datasource;
    type = metric.type or "timeseries";
    gridPos = {
      x = 12 * lib.mod index 2;
      y = 8 * builtins.div index 2;
      w = 12;
      h = 8;
    };
    fieldConfig.defaults = {
      unit = metric.unit or "none";
      mappings = metric.mappings or [ ];
    };
    targets = lib.imap0 (targetIndex: target: {
      inherit datasource;
      inherit (target) expr;
      refId = builtins.elemAt [ "A" "B" ] targetIndex;
      legendFormat = target.legend or "{{instance}}";
      instant = metric.instant or false;
      range = !(metric.instant or false);
    }) (metric.targets or [ { inherit (metric) expr; } ]);
  }) metrics;
}
