{ config, pkgs, ... }:

{
  environment.etc."kernel-codename".source =
    pkgs.runCommand "kernel-codename"
      {
        inherit (config.boot.kernelPackages.kernel) src;
        nativeBuildInputs = [ pkgs.xz ];
      }
      ''
        set -o pipefail
        if [[ -d "$src" ]]; then
          cat "$src/Makefile"
        else
          tar -xOf "$src" --wildcards --no-wildcards-match-slash '*/Makefile'
        fi | sed -n 's/^NAME[[:blank:]]*=[[:blank:]]*//p' > "$out"
      '';
}
