{ inputs, lib, ... }:
let
  kernelPkgs = import inputs.nixpkgs-master {
    localSystem = "x86_64-linux";
    crossSystem = "aarch64-linux";
  };
  kernelPackages = kernelPkgs.linuxPackages_7_3;
  kernelVersion = kernelPackages.kernel.version;
in
{
  imports = [
    {
      options.boot.extraModulePackages = lib.mkOption {
        apply =
          packages:
          map (
            package:
            if (package.pname or "") == "aic8800-sdio" && lib.versionAtLeast kernelVersion "7.3" then
              package.overrideAttrs (old: {
                patches =
                  old.patches
                  ++ [ ./patches/aic8800-kernel-7.3.patch ]
                  ++ lib.optional (lib.versionAtLeast kernelVersion "7.4") ./patches/aic8800-kernel-7.4.patch;
                # The upstream install phase copies the .ko files directly.
                # Generate the certificates Nixpkgs expects after fixup strips them.
                postFixup = (old.postFixup or "") + ''
                  for module in "$out"/lib/modules/*/extra/*.ko; do
                    ${lib.getExe kernelPkgs.buildPackages.kmodigest} "$module"
                  done
                '';
              })
            else
              package
          ) packages;
      };

      options.boot.kernelPatches = lib.mkOption {
        apply =
          patches:
          map (
            patch:
            if (patch.name or "") == "a523-cpu-ccu-driver" && lib.versionAtLeast kernelVersion "7.3" then
              patch
              // {
                # Linux 7.3 uses bit 12 for IOSC calibration. Rebase the CPU
                # patch's header context and give its private flag bit 13.
                patch = builtins.toFile "a523-cpu-ccu-driver-7.3.patch" (
                  builtins.replaceStrings
                    [
                      "@@ -21,6 +21,10 @@"
                      " #define CCU_FEATURE_UPDATE_BIT\t\tBIT(11)\n"
                      "+#define CCU_FEATURE_CLEAR_MOD\t\tBIT(12)"
                    ]
                    [
                      "@@ -21,7 +21,11 @@"
                      " #define CCU_FEATURE_UPDATE_BIT\t\tBIT(11)\n #define CCU_FEATURE_IOSC_CALIBRATION\tBIT(12)\n"
                      "+#define CCU_FEATURE_CLEAR_MOD\t\tBIT(13)"
                    ]
                    (builtins.readFile patch.patch)
                );
              }
            else
              patch
          ) patches;
      };
    }
  ];
  boot = {
    # Compile the patched ARM kernel on Ryzen without QEMU.
    inherit kernelPackages;
    kernelPatches = lib.mkAfter (
      [
        {
          name = "sunxi-pcie-link-training";
          patch = ./patches/sunxi-pcie-link-training.patch;
        }
      ]
      ++ lib.optional (kernelVersion == "7.3.11") {
        name = "a523-restore-pa-gpio-interrupt";
        patch = ./patches/a523-restore-pa-gpio-interrupt.patch;
      }
    );
  };
}
