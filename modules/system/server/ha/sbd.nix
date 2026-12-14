{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.homelab.ha.sbd;
  sbd = import ./sbd-package.nix { inherit pkgs; };
  watchdogSeconds = 16;
  sbdEnvironment = {
    SBD_PACEMAKER = "yes";
    SBD_SYNC_RESOURCE_STARTUP = "yes";
    SBD_WATCHDOG_DEV = "/dev/watchdog0";
    SBD_WATCHDOG_TIMEOUT = toString watchdogSeconds;
  };
in
{
  options.homelab.ha.sbd.enable = lib.mkEnableOption "diskless SBD fencing on a cluster member";

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = config.homelab.ha.member.enable;
        message = "Diskless SBD requires the Corosync member configuration.";
      }
    ];

    # Allow QDevice membership synchronization to finish before the watchdog expires.
    homelab.ha.member.qdeviceSyncTimeoutMs = 12000;
    environment.systemPackages = [ sbd ];

    # Pacemaker checks the pidfile against the exact executable path.
    services.pacemaker.package = pkgs.pacemaker.overrideAttrs (old: {
      postPatch = (old.postPatch or "") + ''
        substituteInPlace lib/common/watchdog.c \
          --replace-fail 'SBIN_DIR "/sbd"' '"${sbd}/bin/sbd"'
      '';
    });

    systemd = {
      settings.Manager.RuntimeWatchdogSec = lib.mkForce "0";
      tmpfiles.rules = [
        "d /var/lib/pacemaker 0750 hacluster pacemaker -"
        "d /var/lib/pacemaker/cores 0750 hacluster pacemaker -"
      ];
      services = {
        sbd = {
          description = "Diskless SBD fencing";
          after = [ "corosync.service" ];
          requires = [ "corosync.service" ];
          partOf = [ "corosync.service" ];
          environment = sbdEnvironment // {
            # Keep Pacemaker offline until the peer's 50-second fence wait can finish.
            SBD_DELAY_START = "60";
          };
          restartIfChanged = false;
          serviceConfig = {
            Type = "forking";
            PIDFile = "/run/sbd.pid";
            ExecStart = "${sbd}/bin/sbd -p /run/sbd.pid watch";
            Restart = "on-abort";
            TimeoutStartSec = "90s";
          };
        };
        pacemaker = {
          after = [ "sbd.service" ];
          requires = [ "sbd.service" ];
          environment = sbdEnvironment;
        };
      };
    };
  };
}
