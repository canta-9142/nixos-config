{ lib, ... }:
{
  imports = [
    ../../users/jinji/server.nix
    ./hardware-configuration.nix
    ./storage.nix
    ./storage-health
    ./forgejo.nix
    ./immich.nix
    ./runner.nix
    ./web.nix
    ./nix-cache.nix
    ./nix-ci.nix
    ./monitoring.nix
    ../../modules/system/server
    ../../modules/system/server/ha/site.nix
    ../../modules/system/cloudflare-warp.nix
    ../../modules/system/server/maintenance.nix
    ./nix-builder.nix
  ];

  homelab.ha.witness.enable = true;

  networking = {
    hostName = "ryzen";
    # The router reserves the address using the physical Ethernet MAC.
    useDHCP = lib.mkDefault true;
    firewall.enable = true;
  };

  services.caddy = {
    enableReload = false;
    globalConfig = "admin off";
  };

  boot = {
    blacklistedKernelModules = [ "nouveau" ];
    binfmt.emulatedSystems = [ "aarch64-linux" ];
  };

  environment.sessionVariables.NH_OS_FLAKE = "/home/jinji/nixos-config#ryzen";

  system.stateVersion = "26.05";
}
