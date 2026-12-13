{ pkgs, ... }:
{
  # Preserve the clock, power-domain and power-management settings used by the working NVMe boot.
  boot.kernelParams = [
    "clk_ignore_unused"
    "pd_ignore_unused"
    "iomem=relaxed"
    "pcie_aspm=off"
    "cpufreq.off=1"
    "nvme_core.default_ps_max_latency_us=0"
  ];

  boot.initrd.systemd = {
    extraBin.setpci = "${pkgs.pciutils}/bin/setpci";
    services = {
      initrd-pcie-gen1 = {
        description = "Retrain the Cubie A5E NVMe link to Gen1 before coldplug";
        wantedBy = [ "initrd.target" ];
        after = [ "initrd-pcie-watch.service" ];
        before = [
          "systemd-modules-load.service"
          "systemd-udev-trigger.service"
          "sysroot.mount"
        ];
        unitConfig.DefaultDependencies = false;
        serviceConfig = {
          Type = "oneshot";
          TimeoutStartSec = 10;
        };
        script = builtins.readFile ./initrd-pcie-gen1.sh;
      };
      initrd-pcie-recover = {
        description = "Restore the observed lost PCIe configuration for diagnosis";
        wantedBy = [ "initrd.target" ];
        after = [
          "systemd-modules-load.service"
          "systemd-udev-trigger.service"
        ];
        before = [ "sysroot.mount" ];
        unitConfig.DefaultDependencies = false;
        serviceConfig.Type = "oneshot";
        script = ''
          set -eu
          export PATH=/bin
          [ "$(tr -d '\000' < /proc/device-tree/model)" = 'Radxa Cubie A5E' ] || exit 0
          udevadm settle --timeout=30
          endpoint=/sys/bus/pci/devices/0000:01:00.0
          [ -d "$endpoint" ] || exit 0
          [ "$(cat "$endpoint/vendor")" = 0x1e95 ] || exit 0
          [ "$(cat "$endpoint/device")" = 0x1007 ] || exit 0
          read -r start end _ < "$endpoint/resource"
          [ "$start" = 0x0000000022000000 ] || exit 0
          [ "$end" = 0x0000000022003fff ] || exit 0
          [ "$(setpci -s 0000:00:00.0 18.l)" = 00000000 ] || exit 0
          [ "$(setpci -s 0000:00:00.0 COMMAND.w)" = 0000 ] || exit 0
          [ "$(setpci -s 0000:01:00.0 10.l)" = 00000004 ] || exit 0
          [ "$(setpci -s 0000:01:00.0 14.l)" = 00000000 ] || exit 0
          if [ -L "$endpoint/driver" ]; then
            [[ "$(readlink "$endpoint/driver")" = */nvme ]] || exit 0
            echo 'Detaching NVMe after verified PCIe configuration loss'
            echo 0000:01:00.0 > /sys/bus/pci/drivers/nvme/unbind
          fi
          echo 'Restoring lost bridge bus numbers, command bits and NVMe BAR'
          setpci -s 0000:00:00.0 18.l=00ff0100:00ffffff COMMAND.w=0007:0007
          setpci -s 0000:01:00.0 10.l=22000004 14.l=00000000
          setpci -s 0000:00:00.0 COMMAND.w 18.l
          setpci -s 0000:01:00.0 10.l 14.l
          echo 0000:01:00.0 > /sys/bus/pci/drivers_probe
        '';
      };
    };
  };
}
