{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.homelab.ha.witness;
in
{
  options.homelab.ha.witness = {
    enable = lib.mkEnableOption "the QNetd quorum witness";
    address = lib.mkOption { type = lib.types.str; };
    interface = lib.mkOption { type = lib.types.str; };
    clients = lib.mkOption { type = lib.types.listOf lib.types.str; };
  };

  config = lib.mkIf cfg.enable {
    users.groups.coroqnetd = { };
    users.users.coroqnetd = {
      isSystemUser = true;
      group = "coroqnetd";
    };

    environment.systemPackages = [
      pkgs.corosync-qdevice
      pkgs.nss.tools
    ];
    systemd.tmpfiles.rules = [ "d /etc/corosync/qnetd 0700 coroqnetd coroqnetd -" ];

    networking.firewall.extraInputRules = ''
      iifname "${cfg.interface}" ip saddr { ${lib.concatStringsSep ", " cfg.clients} } ip daddr ${cfg.address} tcp dport 5403 accept
    '';

    systemd.services.corosync-qnetd = {
      description = "Corosync quorum network daemon";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      restartIfChanged = false;
      serviceConfig = {
        User = "coroqnetd";
        Group = "coroqnetd";
        ExecStart = "${pkgs.corosync-qdevice}/bin/corosync-qnetd -f -4 -l ${cfg.address} -s req -c on";
        RuntimeDirectory = "corosync-qnetd";
        RuntimeDirectoryMode = "0700";
        Restart = "on-failure";
        RestartSec = "5s";
        NoNewPrivileges = true;
      };
    };
  };
}
