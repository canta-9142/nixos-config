{ config, pkgs, ... }:

let
  port = toString 3389;
  wayrdp = pkgs.stdenv.mkDerivation {
    pname = "wayrdp";
    version = "unstable-2026-09-17";

    src = pkgs.fetchFromGitHub {
      owner = "danilofalcao";
      repo = "wayrdp";
      rev = "4e04701c232a7366b32f1aa8fa976cd2bdfa8875";
      hash = "sha256-14xNBJnR3wAs/oH1/ODVFjzm4mEh81VWUU9GTW0KAdU=";
    };

    patches = [ ./wayrdp-pointer-buttons.patch ];

    nativeBuildInputs = with pkgs; [
      makeWrapper
      pkg-config
      wayland-scanner
    ];
    buildInputs = with pkgs; [
      freerdp
      libxkbcommon
      openssl
      pipewire
      wayland
    ];
    makeFlags = [
      "STAGING=${pkgs.wayland-protocols}/share/wayland-protocols/staging"
      "WLR=${pkgs.wlr-protocols}/share/wlr-protocols/unstable"
    ];

    installPhase = ''
      runHook preInstall
      install -Dm755 build/wayrdp "$out/bin/wayrdp"
      wrapProgram "$out/bin/wayrdp" --prefix PATH : ${pkgs.lib.makeBinPath [ pkgs.openssl ]}
      runHook postInstall
    '';
  };
in
{
  environment.systemPackages = [ wayrdp ];

  networking.firewall.extraCommands = ''
    iptables -w -A nixos-fw -i CloudflareWARP -s 100.96.0.0/12 -d 100.96.0.0/12 -p tcp --dport ${port} -j nixos-fw-accept
  '';

  sops.secrets.wayrdp_password_hash = {
    sopsFile = ../../secrets/wayrdp.yaml;
    key = "password_hash";
  };
  sops.templates."wayrdp.conf" = {
    owner = "jinji";
    mode = "0400";
    content = ''
      bind = 0.0.0.0
      port = ${port}
      username = jinji
      password_hash = ${config.sops.placeholder.wayrdp_password_hash}
    '';
  };

  systemd.user.services.wayrdp = {
    description = "Share the Umbriel desktop over RDP";
    wantedBy = [ "umbriel.service" ];
    after = [ "graphical-session.target" ];
    partOf = [ "umbriel.service" ];
    unitConfig.ConditionUser = "jinji";
    environment.WAYRDP_CONFIG = config.sops.templates."wayrdp.conf".path;
    serviceConfig = {
      ExecStart = "${wayrdp}/bin/wayrdp";
      Restart = "on-failure";
      RestartSec = 3;
      UMask = "0077";
    };
  };
}
