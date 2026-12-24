{ inputs, pkgs, ... }:

{
  imports = [ inputs.nix-flatpak.nixosModules.nix-flatpak ];

  nixpkgs.config.allowUnfree = true;
  programs.nix-ld.enable = true;

  environment.systemPackages = with pkgs; [
    wget
    curl
    fish
    ripgrep
    yazi
    mc
    jq
    nixfmt-tree
    statix
    deadnix
    nixd
    sops
    age
    meld

    bubblewrap
    fd
    eza
    bat
    libqalculate

    e2fsprogs
    usbutils

    smartmontools

    iw
    wireguard-tools
    wireguard-ui
    cloudflared

    flatpak
    flatpak-builder
    wineWow64Packages.wayland
    zathura
    vlc
    luciole
    chromium
    firefox
    google-chrome
    discord
    easyeffects
    spotatui
    slack
    thunderbird
    libreoffice
    gimp
    inkscape
    krita
    xmind
    kicad
    ltspice
    arduino-ide
    processing
    kooha
    pympress
    github-desktop
    antigravity-cli

    inputs.home-manager.packages.${pkgs.stdenv.hostPlatform.system}.default
    inputs.nclean.packages.${pkgs.stdenv.hostPlatform.system}.default
    inputs.qshare.packages.${pkgs.stdenv.hostPlatform.system}.default
    inputs.herdr.packages.${pkgs.stdenv.hostPlatform.system}.default
    inputs.look.packages.${pkgs.stdenv.hostPlatform.system}.default
    inputs.ytkew.packages.${pkgs.stdenv.hostPlatform.system}.default
    inputs.ghgrab.packages.${pkgs.stdenv.hostPlatform.system}.default
    inputs.line-linux.packages.${pkgs.stdenv.hostPlatform.system}.default
    gitwand
  ];

  services.flatpak = {
    enable = true;
    update.onActivation = true;
    uninstallUnmanaged = true;
    remotes = [
      {
        name = "flathub";
        location = "https://dl.flathub.org/repo/flathub.flatpakrepo";
      }
    ];
    packages = [
      "org.gitfourchette.gitfourchette"
    ];
  };

  # nix-flatpak accesses Flathub during activation.  On a switch that also
  # restarts NetworkManager, wait until networking (including DNS) is ready.
  systemd.services.flatpak-managed-install = {
    wants = [ "network-online.target" ];
    after = [
      "NetworkManager.service"
      "NetworkManager-wait-online.service"
      "network-online.target"
    ];
  };
}
