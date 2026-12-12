{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.forgejo;
  grafana = config.services.grafana.settings.server;
  readyFile = "${cfg.stateDir}/.migration-ready";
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
          service = "ssh://127.0.0.1:2222";
        }
        {
          hostname = "git.floating-gate.com";
          service = "http://127.0.0.1:3000";
        }
        {
          hostname = grafana.domain;
          service = "http://${grafana.http_addr}:${toString grafana.http_port}";
        }
        { service = "http_status:404"; }
      ];
    }
  );
in
{
  services.forgejo = {
    enable = true;
    package = pkgs.forgejo;
    stateDir = "/srv/forgejo";
    database.type = "sqlite3";
    lfs.enable = true;

    settings = {
      server = {
        DOMAIN = "git.floating-gate.com";
        ROOT_URL = "https://git.floating-gate.com/";
        PROTOCOL = "http";
        HTTP_ADDR = "0.0.0.0";
        HTTP_PORT = 3000;
        APP_DATA_PATH = "${cfg.stateDir}/data";
        DISABLE_SSH = false;
        START_SSH_SERVER = true;
        BUILTIN_SSH_SERVER_USER = "git";
        SSH_DOMAIN = "rock3b.home.arpa";
        SSH_PORT = 2222;
        SSH_LISTEN_HOST = "0.0.0.0";
        SSH_LISTEN_PORT = 2222;
      };
      database.SQLITE_JOURNAL_MODE = "WAL";
      service = {
        DISABLE_REGISTRATION = true;
        SHOW_REGISTRATION_BUTTON = false;
      };
      actions.ENABLED = true;
      log.LEVEL = "Info";
    };

    dump = {
      enable = true;
      interval = "03:30";
      backupDir = "/var/backup/forgejo";
      type = "tar.zst";
      age = "30d";
    };
  };

  networking.firewall.extraInputRules = ''
    ip saddr 192.168.11.201 ip daddr 192.168.11.101 tcp dport 3000 accept
    ip saddr 192.168.11.0/24 ip daddr 192.168.11.101 tcp dport 2222 accept
    ip saddr 100.96.0.0/12 ip daddr 100.96.0.4 tcp dport 2222 accept
  '';

  services.cloudflared = {
    enable = true;
    tunnels.${tunnelId} = {
      inherit credentialsFile;
      ingress."git.floating-gate.com" = "http://127.0.0.1:3000";
      default = "http_status:404";
    };
  };

  systemd.services = {
    forgejo.unitConfig.ConditionPathExists = readyFile;
    forgejo-secrets = {
      unitConfig.ConditionPathExists = readyFile;
      preStart = ''
        # Check the migrated database and keys before Forgejo can initialize.
        for file in \
          data/forgejo.db \
          custom/conf/secret_key \
          custom/conf/internal_token \
          custom/conf/oauth2_jwt_secret \
          custom/conf/lfs_jwt_secret \
          data/ssh/gitea.rsa \
          data/jwt/private.pem \
          data/actions_id_token/private.pem; do
          if ! test -s "${cfg.stateDir}/$file"; then
            echo "Missing migrated Forgejo file: $file" >&2
            exit 1
          fi
        done
      '';
    };
    forgejo-dump.unitConfig.ConditionPathExists = readyFile;
    ${tunnelUnit} = {
      unitConfig.ConditionPathExists = [
        readyFile
        credentialsFile
      ];
      serviceConfig.ExecStart = lib.mkForce "${lib.getExe config.services.cloudflared.package} tunnel --config=${tunnelConfig} --no-autoupdate run";
    };
  };
  systemd.timers.forgejo-dump.unitConfig.ConditionPathExists = readyFile;
}
