{ pkgs, ... }:
{
  boot = {
    kernelPackages = pkgs.linuxPackages_latest;

    kernelPatches = [
      {
        name = "iwlwifi-ax210-6ghz-diagnostic";
        patch = ./iwlwifi-ax210-6ghz-diagnostic.patch;
      }
    ];

  };
}
