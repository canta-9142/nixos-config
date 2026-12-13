{ pkgs, ... }:
{
  boot.kernelParams = [
    # Use the existing kernel's boot tracing to correlate configuration loss.
    "trace_clock=mono"
    "trace_buf_size=1M"
    "trace_event=initcall:initcall_start,initcall:initcall_finish,module:module_load,clk:clk_enable,clk:clk_disable,clk:clk_set_rate,pci:pcie_link_event"
  ];

  boot.initrd = {
    availableKernelModules = [
      "uas"
      "nls_cp437"
      "nls_iso8859-1"
    ];
    # Both onboard Ethernet controllers must work before the NVMe root is mounted.
    kernelModules = [
      "motorcomm" # Earlier PHY diagnostic; this board currently uses Generic PHY.
      "dwmac-sun8i"
      "dwmac-sun55i"
    ];
    network.enable = true;
    systemd = {
      shell.enable = true;
      network = {
        enable = true;
        networks."10-ethernet" = {
          matchConfig.Type = "ether";
          networkConfig.DHCP = "ipv4";
          dhcpV4Config = {
            ClientIdentifier = "mac";
            Hostname = "cubiea5e-initrd";
          };
          linkConfig.RequiredForOnline = "no";
        };
      };
      extraBin = {
        blkid = "${pkgs.util-linux}/bin/blkid";
        devmem = "${pkgs.busybox}/bin/devmem";
        dmesg = "${pkgs.util-linux}/bin/dmesg";
        ip = "${pkgs.iproute2}/bin/ip";
        lspci = "${pkgs.pciutils}/bin/lspci";
        lsblk = "${pkgs.util-linux}/bin/lsblk";
      };
      services = {
        initrd-pcie-watch = {
          description = "Observe PCIe configuration before and during coldplug";
          wantedBy = [ "initrd.target" ];
          before = [
            "systemd-modules-load.service"
            "systemd-udev-trigger.service"
            "initrd-usb-debug.service"
            "initrd-switch-root.target"
          ];
          conflicts = [ "initrd-switch-root.target" ];
          unitConfig = {
            DefaultDependencies = false;
            IgnoreOnIsolate = true;
          };
          serviceConfig = {
            Type = "notify";
            NotifyAccess = "all";
            TimeoutStartSec = 5;
            TimeoutStopSec = 3;
            KillMode = "mixed";
          };
          preStart = ''
            if [ "$(stat -f -c %T /sys/kernel/tracing)" != tracefs ]; then
              mount -t tracefs tracefs /sys/kernel/tracing || true
            fi
          '';
          script = builtins.readFile ./initrd-pcie-watch.sh;
          postStop = ''
            if [ -r /sys/kernel/tracing/trace ]; then
              echo 0 > /sys/kernel/tracing/tracing_on
              cat /sys/kernel/tracing/trace > /run/cubiea5e-pcie-trace.txt
              chmod 644 /run/cubiea5e-pcie-trace.txt
            fi
          '';
        };
        initrd-usb-debug = {
          description = "Save early boot diagnostics to the debug USB stick";
          wantedBy = [ "initrd.target" ];
          after = [ "initrd-led-marker.service" ];
          before = [ "initrd-switch-root.target" ];
          conflicts = [ "initrd-switch-root.target" ];
          unitConfig = {
            DefaultDependencies = false;
            IgnoreOnIsolate = true;
          };
          serviceConfig = {
            Type = "exec";
          };
          script = builtins.readFile ./initrd-usb-debug.sh;
        };
        initrd-led-marker = {
          description = "Show initrd startup on the status LEDs";
          wantedBy = [ "initrd.target" ];
          before = [
            "systemd-modules-load.service"
            "sysroot.mount"
          ];
          unitConfig.DefaultDependencies = false;
          serviceConfig.Type = "oneshot";
          script = ''
            for trigger in /sys/class/leds/*/trigger; do
              if [ -w "$trigger" ]; then
                echo default-on > "$trigger"
              fi
            done
          '';
        };
        systemd-networkd = {
          unitConfig.IgnoreOnIsolate = true;
          before = [ "initrd-switch-root.target" ];
          conflicts = [ "initrd-switch-root.target" ];
        };
      };
    };
  };
}
