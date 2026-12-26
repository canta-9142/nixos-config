{ inputs, pkgs, ... }:
{
  boot = {
    kernelPackages =
      inputs.nixpkgs-master.legacyPackages.${pkgs.stdenv.hostPlatform.system}.linuxPackages_latest;

    kernelPatches = [
      {
        name = "iwlwifi-ax210-6ghz-uhb-override";
        patch = ./iwlwifi-ax210-6ghz-uhb-override.patch;
      }
    ];

  };
}
