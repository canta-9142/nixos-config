{ config, pkgs, ... }:

let
  inherit (config.gtk) font iconTheme;
  qtctSettings = {
    Appearance = {
      style = config.qt.style.name;
      icon_theme = iconTheme.name;
    };
    Fonts.general = builtins.toJSON "${font.name},${toString font.size}";
  };
in
{
  qt = {
    enable = true;
    platformTheme.name = "qtct";
    style.name = "kvantum";
    qt5ctSettings = qtctSettings;
    qt6ctSettings = qtctSettings;

    kvantum = {
      enable = true;
      themes = [ pkgs.materia-everforest-kvantum ];
      settings.General.theme = "MateriaEverforestDark";
    };
  };
}
