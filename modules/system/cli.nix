{ pkgs, ... }:
{
  programs.zoxide.enable = true;

  environment.systemPackages = with pkgs; [
    vim
    micro
    git
    gh
    btop
    tree
    nvme-cli
    fastfetch
  ];
}
