{ pkgs, ... }:
{
  programs.zoxide.enable = true;

  environment.systemPackages = with pkgs; [
    micro
    git
    gh
    btop
    tree
    nvme-cli
    fastfetch
  ];
}
