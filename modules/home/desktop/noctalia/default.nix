{
  inputs,
  lib,
  pkgs,
  ...
}:

let
  # The nixpkgs CodexBar package is macOS-only.
  codexbar = pkgs.stdenvNoCC.mkDerivation (finalAttrs: {
    pname = "codexbar-cli";
    version = "0.76.0";
    src = pkgs.fetchurl {
      url = "https://github.com/steipete/CodexBar/releases/download/v${finalAttrs.version}/CodexBarCLI-v${finalAttrs.version}-linux-musl-${pkgs.stdenv.hostPlatform.parsed.cpu.name}.tar.gz";
      hash =
        {
          x86_64-linux = "sha256-uMJdF37glQY1NDYod4waKKj0VgeBFvsIfNKXjF1Msrk=";
          aarch64-linux = "sha256-0CRR9aDT5Chl0A9d+5Yjw3pg3KdwsraQIa9GRFzXTs4=";
        }
        .${pkgs.stdenv.hostPlatform.system};
    };
    sourceRoot = ".";
    dontBuild = true;
    dontStrip = true;
    installPhase = ''
      runHook preInstall
      mkdir -p "$out/bin"
      cp -r CodexBarCLI CodexBar_CodexBarCore.bundle "$out/bin/"
      ln -s CodexBarCLI "$out/bin/codexbar"
      runHook postInstall
    '';
    meta.mainProgram = "codexbar";
  });

  codexbarUsage = pkgs.writeShellScriptBin "codexbar-codex" ''
    exec ${lib.getExe codexbar} "$@" --provider codex
  '';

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
    extraPackages = [
      codexbar
      codexbarUsage
      forgejoCiStatus
      pkgs.coreutils
    ];
    settings = lib.mkForce (builtins.fromTOML (builtins.readFile ./settings.toml));
    systemd.enable = true;
  };
}
