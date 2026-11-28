{ inputs, pkgs, ... }:

{
  imports = [ inputs.umbriel.nixosModules.default ];

  programs.umbriel.enable = true;

  xdg.portal.config.umbriel."org.freedesktop.impl.portal.FileChooser" = [ "gtk" ];

  systemd.user.services.umbriel-polkit = {
    description = "PolicyKit Authentication Agent for Umbriel";
    wantedBy = [ "umbriel.service" ];
    after = [ "graphical-session.target" ];
    partOf = [ "graphical-session.target" ];
    serviceConfig = {
      ExecStart = "${pkgs.kdePackages.polkit-kde-agent-1}/libexec/polkit-kde-authentication-agent-1";
      Restart = "on-failure";
      RestartSec = 1;
      TimeoutStopSec = 10;
    };
  };
}
