{
  config,
  lib,
  pkgs,
  ...
}:

{
  home.pointerCursor = {
    enable = true;
    package = pkgs.bibata-cursors;
    name = "Bibata-Modern-Ice";
    size = 24;
    gtk.enable = true;
    x11.enable = true;
  };

  xdg.configFile."gtk-4.0/gtk.css".force = lib.mkForce true;

  gtk = {
    enable = true;
    colorScheme = "dark";

    font = {
      package = pkgs.noto-fonts-cjk-sans;
      name = "Noto Sans CJK JP";
      size = 12;
    };

    theme = {
      package = pkgs.everforest-gtk-theme;
      name = "Everforest-Green-Dark";
    };
    gtk4.theme = config.gtk.theme;

    iconTheme = {
      package = pkgs.papirus-icon-theme;
      name = "Papirus-Dark";
    };
  };
}
