{ nodes, ... }@settings:
{
  config,
  lib,
  pkgs,
  ...
}:
{
  imports = [ (import ./drbd.nix (settings // { resource = "phase3"; })) ];

  config = lib.mkIf (nodes.${config.networking.hostName}.disk != "none") {
    systemd.services.ha-drbd-test = {
      restartIfChanged = false;
      serviceConfig = {
        ExecStartPre = "${pkgs.util-linux}/bin/mountpoint -q /mnt/phase3";
        ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
      };
    };
    environment.etc."pacemaker/ha-drbd-test.xml".source = ./drbd-probe.xml;
  };
}
