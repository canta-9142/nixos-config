{
  config,
  lib,
  pkgs,
  ...
}:
let
  agent = pkgs.writeShellApplication {
    name = "ha-deploy-agent";
    runtimeInputs = [
      pkgs.python3
      pkgs.systemd
      config.nix.package
      pkgs.pacemaker
      pkgs.corosync
      pkgs.drbd
    ];
    text = ''
      exec python3 ${../../../../scripts/ha-deploy-agent.py} "$@"
    '';
  };
in
{
  config = lib.mkIf config.homelab.ha.member.enable {
    security.pam.sshAgentAuth = {
      enable = true;
      authorizedKeysFiles = [ "/etc/sudo-authorized-keys/%u" ];
    };
    environment.systemPackages = [ agent ];
    environment.etc = {
      "sudo-authorized-keys/jinji" = {
        source = ../../../../users/jinji/ha-sudo.pub;
        # PAM checks the canonical path, including its parent directories.
        mode = "0444";
      };
      "ha-deploy.json".text = builtins.toJSON {
        inherit (config.homelab.ha.member) nodes;
        forgejoVip = config.homelab.ha.forgejo.vip;
        health = {
          "forgejo-app" = "http://${config.homelab.ha.forgejo.vip}:3000/api/healthz";
          "blog-origin" = "http://${config.homelab.ha.blog.vip}:8082/";
        };
        sbd = {
          inherit (config.homelab.ha.sbd) enable;
          inherit (config.systemd.services.sbd) environment;
          inherit (config.systemd.services.sbd.serviceConfig) TimeoutStartSec;
        };
        forgejoVersion = config.services.forgejo.package.version or null;
      };
    };
    security.sudo.extraRules = [
      {
        users = [ "jinji" ];
        commands =
          map
            (action: {
              command = "${agent}/bin/ha-deploy-agent ${action}";
              options = [ "NOPASSWD" ];
            })
            [
              "inspect"
              "cluster"
              "drbd"
            ];
      }
    ];
  };
}
