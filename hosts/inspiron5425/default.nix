{
  config,
  inputs,
  lib,
  ...
}:

let
  loginAuth = config.security.pam.services.login.rules.auth;
in
{
  imports = [
    ./hardware-configuration.nix
    ./boot.nix
    ./kernel.nix
    ./luks.nix
    ./networking.nix

    ../../modules/system/nix
    ../../modules/system/cli.nix
    ../../modules/system/fastfetch.nix
    ../../modules/system/fish.nix
    ../../modules/system/ssh.nix
    ../../modules/system/audio.nix
    ../../modules/system/desktop
    ../../modules/system/distrobox.nix
    ../../modules/system/cloudflare-warp.nix
    ../../modules/system/embedded-dev.nix
    ../../modules/system/security/apparmor.nix
    ../../modules/system/security/sudo.nix
    ../../modules/system/printing.nix
    inputs.sops-nix.nixosModules.sops

    ./nix-client.nix
    ./locale.nix
    ./services.nix
    ./packages.nix
    ./wayrdp.nix
    ./remote-rebuild

    ../../users/jinji/desktop.nix
  ];

  nixpkgs.overlays = import ../../overlays/desktop.nix { inherit inputs; };

  programs.fish.shellAbbrs = {
    nbl = "nh os boot --builders '' --max-jobs 10";
    nsl = "nh os switch --builders '' --max-jobs 10";
    ntl = "nh os test --builders '' --max-jobs 10";
  };
  environment.sessionVariables.NH_OS_FLAKE = "/home/jinji/nixos-config#inspiron5425";

  services.fprintd = {
    enable = true;
    enablePam = false;
  };

  home-manager.users.jinji.programs.hyprlock.settings.auth.fingerprint.enabled = true;

  # Keep login's account and session rules. In SDDM's auth stack, try the
  # password first so a correct password never waits for the fingerprint scan.
  security.pam.services.sddm.rules.auth = lib.mkForce (
    lib.mapAttrs
      (
        _: rule:
        removeAttrs rule [
          "name"
          "args"
        ]
      )
      (
        loginAuth
        // {
          unix-early = loginAuth.unix-early // {
            settings = loginAuth.unix-early.settings // {
              nullok = false;
            };
          };
          unix = loginAuth.unix // {
            settings = loginAuth.unix.settings // {
              nullok = false;
            };
          };
          fprintd = loginAuth.fprintd // {
            enable = true;
            order = loginAuth.unix.order + 1;
            settings = {
              max-tries = 1;
              timeout = 10;
            };
          };
        }
      )
  );

  networking.hostName = "inspiron5425";
  # Forgejo's migrated host key on Mesh port 2222; separate from management SSH.
  programs.ssh.knownHosts.ryzen-forgejo = {
    hostNames = [
      "[ryzen.home.arpa]:2222"
      "[rock3b.home.arpa]:2222"
    ];
    publicKey = "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAACAQCrQ8EiAAiVQ5/4cn9Og21VCPVQfyJ5Q7aXsC2g9pBzA2qLCA8GFoZfGQBukWRk2LsQLTD1jIY2QP9HJIAMM9pBLXZnu+Cv9Aptwvw9vrGlUChfMgkWy+t0FhYkrUsTed+Ay7b1UsIeOVnD02IzIp9dInNoURVqak4sYaOgL4+Ha/v6lh+Elq+rGhSVHEgWIuqa1W7Sqn/fKtEratsqwi99ogkEKMRMvRusjBFUA49DMGn5w9CRB4/ilaJBNhfTFVOz1XCJfZzjfONwT+YpB0g8HqbAa9kGHVfRMyHSX93Yz6wSunTNp8RccjmjeqHCRl9EVwmCaXWrWx4OLzNe/CSo3c4SurYa2ekkUIse7rLhyXkKtwz0vYkMFlqpR1rTKKe4W7+n02ur7FzDS7Lcx3ZNwzZqj2SXykhzZNt3bQdsSY7J0kJ6esD3NkIIJxAR6ReylHSXcMOWDyhIuoH4KyyzZZoTPLuFDPiZf3GqsJ6qdw6hAEoBoKYx6xobuW9KSPh/lDsRC//LPxoMAry0Us/n9RAZ/aTFkd+d4mrYtg37wkHhsDvN7ddfPJiqaVsH3MQQpW+itGbp37EYNjdHjwM0vMhMzud93RZPuZFqHxklLLEBYjWdoYW2bFatRdA+VV1tPGfElGjFwqbfC/235Z7k14XTwLjqot9KvKjGYb97ww==";
  };
  system.stateVersion = "26.05";
}
