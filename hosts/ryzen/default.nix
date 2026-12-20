{ config, lib, ... }:
let
  ha = config.homelab.ha;
  runnerOrigin =
    if ha.forgejo.routeViaVip then
      ha.forgejo.vip
    else
      (lib.findFirst (node: node.name == "rock3b") null ha.member.nodes).address;
  runnerUrl = "http://${runnerOrigin}:3000";
in
{
  imports = [
    ./hardware-configuration.nix
    ./fan-control.nix
    ./storage.nix

    ../../modules/system/server
    ../../modules/system/cloudflare-warp.nix

    ./storage-health
    ./forgejo.nix
    ./immich.nix
    ./web-runner.nix
    ./web.nix
    ./nix-cache.nix
    ../../modules/system/server/nix-cache-replication.nix
    ./nix-ci.nix
    ./monitoring.nix
    ../../modules/system/server/ha/site.nix
    ../../modules/system/server/maintenance.nix
    ./nix-builder.nix

    ../../users/jinji/server.nix
  ];

  homelab.ha = {
    forgejo.routeViaVip = true;
  };

  networking = {
    hostName = "ryzen";
    # The router reserves the address using the physical Ethernet MAC.
    useDHCP = lib.mkDefault true;
    firewall.enable = true;
  };

  services = {
    nix-cache-replication.export.enable = true;
    caddy = {
      enableReload = false;
      globalConfig = "admin off";
    };
    # Both the Nix CI runner and the web build runner use this Forgejo endpoint.
    forgejo-runner.instances = {
      nix.settings.server.connections.default.url = runnerUrl;
      web.settings.server.connections.default.url = runnerUrl;
    };
  };

  boot = {
    blacklistedKernelModules = [ "nouveau" ];
    binfmt.emulatedSystems = [ "aarch64-linux" ];
  };

  environment.sessionVariables.NH_OS_FLAKE = "/home/jinji/nixos-config#ryzen";

  system.stateVersion = "26.05";
}
