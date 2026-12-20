{ pkgs, ... }:
{
  imports = [
    ./hardware-configuration.nix
    ./kernel.nix
    ./initrd-debug.nix
    ./initrd-nvme.nix

    ../../modules/system/server
    ../../modules/system/cloudflare-warp.nix

    ./monitoring.nix
    ../../modules/system/server/floating-gate-web.nix
    ../../modules/system/server/floating-gate-replication.nix
    ../../modules/system/server/nix-cache-replication.nix
    ../../modules/system/server/forgejo.nix
    ../../modules/system/server/ha/site.nix

    ../../users/jinji/server.nix
  ];

  services = {
    floating-gate-replication.pull.enable = true;
    nix-cache-replication.mirror.enable = true;
  };

  homelab.ha = {
    member.enable = true;
    sbd.enable = true;
    forgejo.enable = true;
  };

  networking = {
    hostName = "cubiea5e";
    networkmanager = {
      enable = true;
      dispatcherScripts = [
        {
          source = "${
            pkgs.writeShellApplication {
              name = "cubiea5e-ethernet-leds";
              runtimeInputs = [ pkgs.phytool ];
              text = ''
                case "$1:$2" in
                  end0:up|end1:up) ;;
                  *) exit 0 ;;
                esac

                phy_id="/sys/class/net/$1/phydev/phy_id"
                [[ -r "$phy_id" && $(<"$phy_id") == 0x7b744412 ]] || exit 0

                phy="$1/1"
                page=$(phytool read "$phy/31")
                trap 'phytool write "$phy/31" "$page" || exit 1' EXIT
                phytool write "$phy/31" 0x0d04
                leds=$(phytool read "$phy/16")

                # MAE0621A LED1 (green): light at 10/100/1000 Mbps without activity blinking.
                phytool write "$phy/16" "$(( (leds & ~0x0360) | 0x0160 ))"
              '';
            }
          }/bin/cubiea5e-ethernet-leds";
          type = "basic";
        }
      ];
    };
  };

  systemd.network.links."10-cubie-end1" = {
    matchConfig.Path = "platform-4510000.ethernet";
    linkConfig = {
      NamePolicy = "keep kernel database onboard slot path";
      AlternativeNamesPolicy = "database onboard slot path mac";
      MACAddressPolicy = "none";
      MACAddress = "9e:28:93:3c:f6:73";
    };
  };

  programs.direnv.enable = true;
  environment = {
    sessionVariables.NH_OS_FLAKE = "/home/jinji/nixos-config#cubiea5e";
    systemPackages = [ pkgs.pciutils ];
  };

  systemd.tmpfiles.rules = [
    "L+ /etc/nixos - jinji users - /home/jinji/nixos-config"
  ];

  system.stateVersion = "26.05";
}
