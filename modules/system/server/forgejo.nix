{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.forgejo;
  ha = config.homelab.ha.forgejo.enable;
  readyFile = "${cfg.stateDir}/.migration-ready";
  versionFile = "${cfg.stateDir}/.forgejo-version";
in
{
  services.forgejo = {
    enable = true;
    package = pkgs.forgejo;
    stateDir = lib.mkDefault "/srv/forgejo";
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
        SSH_DOMAIN = lib.mkDefault "rock3b.home.arpa";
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
      backupDir = lib.mkDefault "/var/backup/forgejo";
      type = "tar.zst";
      age = "30d";
    };
  };

  systemd.services = {
    forgejo.unitConfig.ConditionPathExists = lib.mkIf (!ha) readyFile;
    forgejo-secrets = {
      unitConfig.ConditionPathExists = lib.mkIf (!ha) readyFile;
      preStart =
        lib.optionalString ha ''
          if ! test "$(cat '${versionFile}')" = '${lib.getVersion cfg.package}'; then
            echo "The replicated Forgejo data has not been cleared for this Forgejo version" >&2
            exit 1
          fi
        ''
        + ''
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
    forgejo-dump.unitConfig.ConditionPathExists = lib.mkIf (!ha) readyFile;
  };
  systemd.timers.forgejo-dump.unitConfig.ConditionPathExists = lib.mkIf (!ha) readyFile;
}
