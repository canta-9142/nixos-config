{ inputs, pkgs, ... }:

let
  nh = pkgs.symlinkJoin {
    name = "nh-${pkgs.nh.version}";
    paths = [ pkgs.nh ];
    nativeBuildInputs = [ pkgs.makeWrapper ];
    postBuild = ''
      wrapProgram $out/bin/nh --set NH_PRESERVE_ENV 0
    '';
  };
in
{
  imports = [ inputs.determinate.nixosModules.default ];

  nix.settings = {
    extra-experimental-features = [
      "nix-command"
      "flakes"
    ];
    extra-substituters = [ "https://install.determinate.systems" ];
    extra-trusted-public-keys = [
      "cache.flakehub.com-3:hJuILl5sVK4iKm86JzgdXW12Y2Hwd5G07qKtHTOcDCM="
    ];
  };

  environment.systemPackages = [ nh ];
}
