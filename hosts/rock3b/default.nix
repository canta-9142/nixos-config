{ pkgs, ... }:
{
  imports = [
    ./hardware-configuration.nix
    ./hardware.nix
    ./kernel.nix
    ./fan-control.nix
    ./ethernet-leds.nix
    ./boot.nix
    ./networking.nix

    ../../modules/system/server
    ../../modules/system/cloudflare-warp.nix

    ./forgejo.nix
    ../../modules/system/server/floating-gate-web.nix
    ../../modules/system/server/floating-gate-replication.nix
    ../../modules/system/server/ha/site.nix
    ./monitoring.nix

    ../../users/jinji/server.nix
  ];

  networking.hostName = "rock3b";
  services.floating-gate-replication.pull.enable = true;
  homelab.ha = {
    member.enable = true;
    sbd.enable = true;
    forgejo.enable = true;
  };

  programs.direnv.enable = true;

  nixpkgs.overlays = [
    (_final: prev: {
      phytool = prev.phytool.overrideAttrs {
        env.NIX_CFLAGS_COMPILE = "-Wno-error=unused-but-set-variable";
      };
    })
  ];

  environment = {
    sessionVariables.NH_OS_FLAKE = "/home/jinji/nixos-config#rock3b";
    systemPackages = with pkgs; [
      wget
      curl
      ripgrep
      yazi
      fastfetch
      fetch
      htop
      zellij
      dnsutils
    ];
  };

  systemd.tmpfiles.rules = [
    "L+ /etc/nixos - jinji users - /home/jinji/nixos-config"
  ];

  system.stateVersion = "26.05";
}
