{ config, pkgs, ... }:

let
  inherit (config.gtk) font iconTheme;
  themeName = "MateriaEverforestDark";
  # Match the window and view backgrounds in Everforest-Green-Dark.
  windowBackground = "#272e33";
  viewBackground = "#293136";
  kvantumTheme = pkgs.materia-everforest-kvantum.overrideAttrs (old: {
    postPatch = (old.postPatch or "") + ''
      theme=${themeName}/${themeName}
      substituteInPlace "$theme.kvconfig" \
        --replace-fail 'alt.base.color=#333c43' 'alt.base.color=${viewBackground}' \
        --replace-fail 'base.color=#333c43' 'base.color=${viewBackground}' \
        --replace-fail 'window.color=#333c43' 'window.color=${windowBackground}'
      substituteInPlace "$theme.svg" \
        --replace-fail '#333c43' '${windowBackground}'
    '';
  });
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
      themes = [ kvantumTheme ];
      settings.General.theme = themeName;
    };
  };
}
