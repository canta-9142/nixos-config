{ lib, pkgs, ... }:

{
  programs.fastfetch = {
    enable = true;
    package = pkgs.symlinkJoin {
      name = "${pkgs.fastfetch.name}-with-kernel-codename";
      paths = [ pkgs.fastfetch ];
      outputs = [
        "out"
        "man"
      ];
      nativeBuildInputs = [ pkgs.makeWrapper ];
      inherit (pkgs.fastfetch) meta;

      postBuild = ''
        ln -s ${lib.getMan pkgs.fastfetch} "$man"
        wrapProgram "$out/bin/fastfetch" --run ${lib.escapeShellArg ''
          export FASTFETCH_KERNEL_SUFFIX=""
          if IFS= read -r codename 2>/dev/null < /run/booted-system/etc/kernel-codename && [[ -n "$codename" ]]; then
            FASTFETCH_KERNEL_SUFFIX=" \"$codename\""
          fi
        ''}
      '';
    };
  };

  # The terminal- and width-aware fastfetch function is defined in
  # ../fish/default.nix.
  # Replace the pre-existing, unmanaged config on the first activation.
  xdg.configFile = {
    "fastfetch/config.jsonc" = {
      source = ./fastfetch.jsonc;
      force = true;
    };
    "fastfetch/narrow.jsonc".source = ./narrow.jsonc;
    "fastfetch/nixos-logo2.png".source = ../../../../assets/images/nixos-logo2.png;
  };
}
