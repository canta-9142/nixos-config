{
  config,
  lib,
  pkgs,
  ...
}:
let
  liveDirectory = "/run/nix-ci-metrics";
  trace = pkgs.writeShellScriptBin "nix-ci-trace" ''
    exec ${pkgs.python3}/bin/python3 ${../../scripts/nix-ci-trace.py} "$@"
  '';
  update = pkgs.writeShellApplication {
    name = "nix-cache-update";
    runtimeInputs = with pkgs; [
      coreutils
      curl
      gitMinimal
      jq
      config.nix.package
    ];
    text = ''
      export CACHE_UPDATE_TARGETS_FILE=${../../scripts/nix-cache-targets}
      export CACHE_UPDATE_TRACE_HELPER=${../../scripts/ci-trace.sh}
      export CACHE_UPDATE_KERNEL_HELPER=${../../scripts/build-cache-kernels.sh}
      export CACHE_UPDATE_VERIFY_HELPER=${../../scripts/verify-nix-cache.sh}
    ''
    + builtins.readFile ../../scripts/update-nix-cache.sh;
  };

in
{
  imports = [ ../../modules/system/server/forgejo-runner-registration.nix ];

  nix.settings = {
    extra-substituters = [
      "https://noctalia.cachix.org"
      "https://look.cachix.org"
    ];
    extra-trusted-public-keys = [
      "noctalia.cachix.org-1:pCOR47nnMEo5thcxNDtzWpOxNFQsBRglJzxWPp3dkU4="
      "look.cachix.org-1:8elPCeSVBzlDZXqIRKBK9GyLIK/Hoe1xiWZF0ir7uX4="
    ];
  };

  environment.systemPackages = [
    update
  ];
  systemd.tmpfiles.rules = [ "d ${liveDirectory} 0755 nix-ci nix-ci 1d" ];
  services.prometheus.exporters.node.extraFlags = [
    "--collector.textfile.directory=${liveDirectory}"
  ];
  users.groups.nix-ci = { };
  users.users.nix-ci = {
    isSystemUser = true;
    group = "nix-ci";
    home = "/var/lib/gitea-runner-nix/nix";
  };

  services.forgejo-runner.instances.nix = {
    enable = true;
    registration = {
      name = "ryzen-nix-build";
      tokenFile = "/etc/forgejo-runner/nix.env";
    };
    hostPackages = with pkgs; [
      bash
      coreutils
      curl
      gitMinimal
      nodejs_22
      config.nix.package
      trace
    ];
    settings = {
      runner = {
        labels = [ "ryzen-nix-build:host" ];
        capacity = 1;
        timeout = "12h";
      };
      cache.enabled = false;
    };
  };

  systemd.services.forgejo-runner-nix = {
    environment = {
      HOME = lib.mkForce "/var/lib/gitea-runner-nix/nix";
      NIX_REMOTE = "daemon";
      NIX_CI_METRICS_DIR = liveDirectory;
      NIX_CI_OTLP_ENDPOINT = "http://127.0.0.1:4318/v1/traces";
    };
    unitConfig.ConditionPathExists = [
      "/etc/forgejo-runner/nix.env"
      "/var/lib/nix-cache/signing-key"
    ];
    serviceConfig = {
      DynamicUser = lib.mkForce false;
      User = lib.mkForce "nix-ci";
      Group = "nix-ci";
      StateDirectory = lib.mkForce "gitea-runner-nix";
      StateDirectoryMode = "0700";
      WorkingDirectory = lib.mkForce "-/var/lib/gitea-runner-nix/nix";
      ExecPaths = lib.mkForce [ "/var/lib/gitea-runner-nix" ];
      UMask = "0077";
    };
  };

  # Workflow authors can sign and publish store outputs, but cannot read the key.
  # nix-ci remains an untrusted Nix daemon user and is not a wheel member.
  security.sudo.extraRules = [
    {
      users = [ "nix-ci" ];
      commands = [
        {
          command = "/run/current-system/sw/bin/nix-cache-publish";
          options = [ "NOPASSWD" ];
        }
      ];
    }
  ];
}
