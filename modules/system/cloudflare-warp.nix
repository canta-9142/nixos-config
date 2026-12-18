{ lib, pkgs, ... }:

let
  version = "2026.9.3927.0";
  sources = {
    x86_64-linux = {
      arch = "amd64";
      download = "noble-intel";
      hash = "sha256-G9Hb0wtbWboX3VEjQO5KJJ1Oo3BJHvsbIl2rQ7Ew/2M=";
    };
    aarch64-linux = {
      arch = "arm64";
      download = "noble-arm";
      hash = "sha256-YIhZiFvLJ9kkuKJaxrCryExIH8GJzHHwxJL8BtmNzF0=";
    };
  };
  source = sources.${pkgs.stdenv.hostPlatform.system};
in
{
  nixpkgs.config.allowUnfreePredicate = pkg: lib.getName pkg == "cloudflare-warp";
  services.cloudflare-warp = {
    enable = true;
    package = pkgs.cloudflare-warp.overrideAttrs {
      inherit version;
      src = pkgs.fetchurl {
        name = "cloudflare-warp_${version}_${source.arch}.deb";
        url = "https://downloads.cloudflareclient.com/v1/download/${source.download}/version/${version}";
        inherit (source) hash;
      };
    };
  };
  networking.firewall.checkReversePath = lib.mkDefault "loose";
}
