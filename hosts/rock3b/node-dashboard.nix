{ lib, datasourceUid }:
let
  datasource = {
    type = "prometheus";
    uid = datasourceUid;
  };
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
      title = "Filesystem space available";
      expr = ''node_filesystem_avail_bytes{job="node",fstype=~"ext4|xfs|btrfs|zfs"}'';
      legend = "{{instance}} {{mountpoint}}";
      unit = "bytes";
    }
    {
      title = "Disk read and write throughput";
      expr = ''rate(node_disk_read_bytes_total{job="node"}[5m]) + rate(node_disk_written_bytes_total{job="node"}[5m])'';
      legend = "{{instance}} {{device}}";
      unit = "Bps";
    }
    {
      title = "Network receive and transmit throughput";
      expr = ''rate(node_network_receive_bytes_total{job="node",device!="lo"}[5m]) + rate(node_network_transmit_bytes_total{job="node",device!="lo"}[5m])'';
      legend = "{{instance}} {{device}}";
      unit = "Bps";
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
    targets = [
      {
        inherit datasource;
        inherit (metric) expr;
        refId = "A";
        legendFormat = metric.legend or "{{instance}}";
        instant = metric.instant or false;
        range = !(metric.instant or false);
      }
    ];
  }) metrics;
}
