{
  config,
  lib,
  pkgs,
  ...
}:
let
  addresses = import ../../../lib/ha-deploy-nodes.nix;
  cfg = config.services.floating-gate-replication;
  root = "/srv/www/floating-gate";
  sourceUser = "floating-gate-export";
  sourceState = "/var/lib/${sourceUser}";
  credentialDir = "/etc/floating-gate-replication";

  exportRelease = pkgs.writeShellApplication {
    name = "floating-gate-export";
    runtimeInputs = with pkgs; [
      coreutils
      findutils
      gnutar
      gzip
    ];
    text = ''
      release=$(readlink "${root}/current")
      [[ $release =~ ^releases/[0-9a-f]{40}$ ]]
      directory="${root}/$release"
      test -s "$directory/index.html"
      test -s "$directory/rss.xml"
      unexpected=$(find "$directory" ! -type d ! -type f -print -quit)
      test -z "$unexpected"
      sha=${"$"}{release#releases/}
      printf '%s\n' "$sha"
      if [[ ${"$"}{SSH_ORIGINAL_COMMAND-} == "$sha" ]]; then
        exit 0
      fi
      exec tar -czf - -C "$directory" .
    '';
  };

  syncRelease = pkgs.writeShellApplication {
    name = "floating-gate-sync";
    runtimeInputs = with pkgs; [
      coreutils
      diffutils
      gnutar
      gzip
      openssh
      util-linux
    ];
    text = ''
      cd "${root}"
      exec 9>.staging/replication.lock
      flock 9
      stage=$(mktemp -d .staging/replication.XXXXXXXX)
      trap 'rm -rf -- "$stage"' EXIT
      mkdir "$stage/tree"

      known=""
      current=$(readlink current || true)
      if [[ $current =~ ^releases/[0-9a-f]{40}$ && -s current/index.html && -s current/rss.xml ]]; then
        known=${"$"}{current#releases/}
      fi

      ssh -T -o BatchMode=yes -o ConnectTimeout=10 -o IdentitiesOnly=yes \
        -o StrictHostKeyChecking=yes -o GlobalKnownHostsFile=/dev/null \
        -o UserKnownHostsFile="$CREDENTIALS_DIRECTORY/known_hosts" \
        -i "$CREDENTIALS_DIRECTORY/identity" "${sourceUser}@${cfg.sourceAddress}" "$known" > "$stage/export"

      {
        read -r sha
        [[ $sha =~ ^[0-9a-f]{40}$ ]]
        if [[ $sha == "$known" ]]; then
          exit 0
        fi
        tar -xzf - --no-same-owner --no-same-permissions -C "$stage/tree"
      } < "$stage/export"
      test -s "$stage/tree/index.html"
      test -s "$stage/tree/rss.xml"
      release="releases/$sha"
      if [[ -e $release ]]; then
        diff -qr -- "$release" "$stage/tree"
      else
        mv -T -- "$stage/tree" "$release"
      fi
      if [[ $(readlink current || true) != "$release" ]]; then
        ln -s -- "$release" "$stage/current"
        mv -Tf -- "$stage/current" current
      fi
    '';
  };
in
{
  options.services.floating-gate-replication = {
    export.enable = lib.mkEnableOption "read-only SSH export of the current blog release";
    pull.enable = lib.mkEnableOption "periodic pull of the current blog release";
    sourceAddress = lib.mkOption {
      type = lib.types.str;
      default = addresses.ryzen;
      description = "LAN address of the blog release source.";
    };
  };

  config = lib.mkMerge [
    (lib.mkIf cfg.export.enable {
      users.groups.${sourceUser} = { };
      users.users.${sourceUser} = {
        isSystemUser = true;
        group = sourceUser;
        shell = pkgs.bash;
      };
      systemd.tmpfiles.rules = [ "d ${sourceState} 0755 root root -" ];
      services.openssh.settings.AllowUsers = [ sourceUser ];
      services.openssh.extraConfig = ''
        Match User ${sourceUser}
          AuthorizedKeysFile ${sourceState}/authorized_keys
          ForceCommand ${lib.getExe exportRelease}
          DisableForwarding yes
          PermitTTY no
          PermitUserRC no
        Match all
      '';
    })
    (lib.mkIf cfg.pull.enable {
      systemd.services.floating-gate-sync = {
        description = "Mirror the current floating-gate release";
        after = [ "network-online.target" ];
        wants = [ "network-online.target" ];
        unitConfig.ConditionPathExists = [
          "${credentialDir}/identity"
          "${credentialDir}/known_hosts"
        ];
        serviceConfig = {
          Type = "oneshot";
          User = "site-deploy";
          Group = "site-deploy";
          UMask = "0022";
          NoNewPrivileges = true;
          PrivateTmp = true;
          ProtectSystem = "strict";
          ReadWritePaths = [ root ];
          TimeoutStartSec = "3min";
          LoadCredential = [
            "identity:${credentialDir}/identity"
            "known_hosts:${credentialDir}/known_hosts"
          ];
          ExecStart = lib.getExe syncRelease;
        };
      };
      systemd.timers.floating-gate-sync = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "2min";
          OnUnitInactiveSec = "2min";
        };
      };
    })
  ];
}
