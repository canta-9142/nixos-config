{
  config,
  lib,
  pkgs,
  ...
}:
let
  cacheRoot = "/srv/nix-cache";
  secretKey = "/var/lib/nix-cache/signing-key";
  retentionScript = ../../scripts/nix-cache-gc.py;
  publish = pkgs.writeShellApplication {
    name = "nix-cache-publish";
    runtimeInputs = [
      config.nix.package
      pkgs.util-linux
      pkgs.python3
    ];
    text = ''
      if (( EUID != 0 )); then
        echo "Run as root; the signing key is root-only." >&2
        exit 1
      fi
      if (( $# == 0 )); then
        echo "Usage: nix-cache-publish [--group repository] /nix/store/<path> [...]" >&2
        exit 1
      fi
      group=nixos-config
      if [[ $1 == --group ]]; then
        if (( $# < 3 )); then
          echo "--group requires a repository name and at least one store path." >&2
          exit 1
        fi
        group="$2"
        shift 2
      fi
      if [[ ! $group =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
        echo "Invalid publication group." >&2
        exit 1
      fi
      for storePath in "$@"; do
        if [[ ! $storePath =~ ^/nix/store/[0123456789abcdfghijklmnpqrsvwxyz]{32}-[^/]+$ ]]; then
          echo "Expected an absolute Nix store path." >&2
          exit 1
        fi
      done
      # Validate without evaluating an installable or a flake as root.
      nix-store --check-validity "$@"
      if [[ ! -s ${secretKey} ]]; then
        echo "Missing ${secretKey}; follow docs/nix-binary-cache.md." >&2
        exit 1
      fi
      umask 022
      exec 9>/run/lock/nix-cache-publish.lock
      flock 9
      nix copy --to 'file://${cacheRoot}?secret-key=${secretKey}&compression=zstd' "$@"
      python ${retentionScript} record --group "$group" "$@"
      ${lib.optionalString config.services.nix-cache-replication.export.enable ''
        # The snapshot service takes the same lock.
        flock -u 9
        if ! ${pkgs.systemd}/bin/systemctl start nix-cache-export-snapshot.service; then
          echo "Cache mirror export is pending; the snapshot timer will retry." >&2
        fi
      ''}
    '';
  };
  gc = pkgs.writeShellApplication {
    name = "nix-cache-gc";
    runtimeInputs = [
      pkgs.python3
      pkgs.util-linux
    ];
    text = ''
      exec 9>/run/lock/nix-cache-publish.lock
      flock 9
      python ${retentionScript} gc "$@"
    '';
  };
in
{
  environment.systemPackages = [
    publish
    gc
  ];
  systemd = {
    tmpfiles.rules = [
      "d ${cacheRoot} 0755 root root -"
      "d /var/lib/nix-cache 0700 root root -"
    ];

    services.nix-cache-gc = {
      description = "Retain 14 days of Nix cache closures and each repository's latest publication";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${gc}/bin/nix-cache-gc";
        StateDirectory = "nix-cache";
        StateDirectoryMode = "0700";
        UMask = "0077";
      };
    };
    timers.nix-cache-gc = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "*-*-* 02:30:00";
        Persistent = true;
      };
    };
  };

  services.caddy = {
    enable = true;
    virtualHosts."http://:8081" = {
      listenAddresses = [ "127.0.0.1" ];
      logFormat = "output stderr";
      extraConfig = ''
        root * ${cacheRoot}
        # Negative responses must not outlive a later successful publication.
        header Cache-Control "no-store"
        @write not method GET HEAD
        respond @write 403
        file_server
      '';
    };
  };
  services.cloudflared.tunnels."aa088497-b776-4cb2-989e-935dc02ed6b3".ingress."cache.floating-gate.com" =
    "http://127.0.0.1:8081";
}
