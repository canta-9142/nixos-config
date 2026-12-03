{
  inputs,
  lib,
  pkgs,
  ...
}:

let
  forgejoCiStatus = pkgs.writeShellApplication {
    name = "forgejo-ci-status";
    bashOptions = [ "pipefail" ];
    runtimeInputs = with pkgs; [
      coreutils
      curl
      gawk
      gnugrep
      jq
      libnotify
      util-linux
    ];
    text = builtins.readFile ./forgejo-ci-status.sh;
  };
in
{
  disabledModules = [ "programs/noctalia" ];

  imports = [
    inputs.noctalia.homeModules.default
  ];

  programs.noctalia = {
    enable = true;
    extraPackages = [ forgejoCiStatus ];
    settings = lib.mkForce (builtins.fromTOML (builtins.readFile ./settings.toml));
    systemd.enable = true;
  };
}
