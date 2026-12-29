{
  pkgs,
  ...
}:

{
  services.udev.packages = with pkgs; [
    openocd
    stlink
  ];

  users.users.jinji.extraGroups = [
    "plugdev"
    "dialout"
  ];
}
