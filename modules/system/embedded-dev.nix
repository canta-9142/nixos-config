{
  pkgs,
  ...
}:

{
  services.udev.packages = with pkgs; [
    openocd
    stlink
  ];

  environment.systemPackages = with pkgs; [
    picocom
    usbutils
    openocd
    stlink
  ];

  users.users.jinji.extraGroups = [
    "plugdev"
    "dialout"
  ];
}
