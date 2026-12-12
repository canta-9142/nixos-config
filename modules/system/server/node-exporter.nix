{ lib, ... }:
{
  services.prometheus.exporters.node = {
    enable = true;
    listenAddress = lib.mkDefault "127.0.0.1";
    openFirewall = false;
  };
}
