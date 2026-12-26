{
  config,
  lib,
  pkgs,
  ...
}:
let
  addresses = import ../../lib/ha-deploy-nodes.nix;
  grafana = config.services.grafana.settings.server;
  readyFile = "/srv/forgejo/.migration-ready";
  ha = config.homelab.ha.forgejo.enable;
  forgejoOrigin = if ha then config.homelab.ha.forgejo.vip else "127.0.0.1";
  tunnelId = "e2916b65-6ee7-469d-bf6f-3964ec1d544a";
  tunnelUnit = "cloudflared-tunnel-${tunnelId}";
  credentialsFile = "/var/lib/cloudflared/${tunnelId}.json";
  # cloudflared evaluates ingress in order, with the SSH path before Web.
  tunnelConfig = pkgs.writeText "cloudflared-rock3b-forgejo.json" (
    builtins.toJSON {
      tunnel = tunnelId;
      credentials-file = "/run/credentials/${tunnelUnit}.service/credentials.json";
      ingress = [
        {
          hostname = "git.floating-gate.com";
          path = "^/ssh$";
          service = "ssh://${forgejoOrigin}:2222";
        }
        {
          hostname = "git.floating-gate.com";
          service = "http://${forgejoOrigin}:3000";
        }
        {
          hostname = grafana.domain;
          service = "http://127.0.0.1:${toString grafana.http_port}";
        }
        { service = "http_status:404"; }
      ];
    }
  );
in
{
  imports = [ ../../modules/system/server/forgejo.nix ];

  networking.firewall.extraInputRules = ''
    ip saddr ${addresses.ryzen} ip daddr ${addresses.rock3b} tcp dport 3000 accept
    ip saddr 192.168.11.0/24 ip daddr ${addresses.rock3b} tcp dport 2222 accept
    ip saddr 100.96.0.0/12 ip daddr 100.96.0.4 tcp dport 2222 accept
  '';

  services.cloudflared = {
    enable = true;
    tunnels.${tunnelId} = {
      inherit credentialsFile;
      ingress."git.floating-gate.com" = "http://${forgejoOrigin}:3000";
      default = "http_status:404";
    };
  };

  systemd.services = {
    ${tunnelUnit} = {
      unitConfig.ConditionPathExists = lib.optional (!ha) readyFile ++ [ credentialsFile ];
      serviceConfig.ExecStart = lib.mkForce "${lib.getExe config.services.cloudflared.package} tunnel --config=${tunnelConfig} --no-autoupdate run";
    };
  };
}
