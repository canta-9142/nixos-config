{
  pkgs,
  deployRs,
  deployNodes ? import ./ha-deploy-nodes.nix,
  deployHostKeyAliases ? import ./ha-deploy-host-key-aliases.nix,
}:
let
  inherit (pkgs) lib;
  haDeployScript = builtins.path {
    path = ../scripts/ha-deploy.py;
    name = "ha-deploy.py";
  };
  haCtl = pkgs.writeShellApplication {
    name = "ha-ctl";
    runtimeInputs = [
      pkgs.git
      pkgs.openssh
      pkgs.python3
      deployRs
    ];
    text = ''
      export HA_DEPLOY_NODES=${lib.escapeShellArg (builtins.toJSON deployNodes)}
      export HA_DEPLOY_HOST_KEY_ALIASES=${lib.escapeShellArg (builtins.toJSON deployHostKeyAliases)}
      exec python3 ${haDeployScript} "$@"
    '';
  };
in
pkgs.mkShellNoCC {
  packages = with pkgs; [
    nixfmt-tree
    statix
    deadnix
    nixd
    sops
    age
    deployRs
    haCtl
    (pkgs.writeShellApplication {
      name = "ha-deploy";
      text = ''
        exec ${haCtl}/bin/ha-ctl deploy "$@"
      '';
    })
  ];
}
