{ inputs, ... }:
{
  imports = [
    ./nixos.nix
    inputs.home-manager.nixosModules.home-manager
  ];
  users.users.jinji.extraGroups = [
    "networkManager"
    "input"
    "audio"
    "video"
  ];
  home-manager = {
    users.jinji =
      {
        config,
        lib,
        pkgs,
        ...
      }:
      {
        imports = [ ./desktop-home.nix ];

        # Keep the preferences file writable by Processing.
        home.activation.processingFileChooser = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
          preferences=${lib.escapeShellArg "${config.xdg.configHome}/processing/preferences.txt"}
          run mkdir -p -- "$(dirname -- "$preferences")"
          if ${pkgs.gnugrep}/bin/grep -qs '^chooser\.files\.native=' "$preferences"; then
            run ${pkgs.gnused}/bin/sed -i 's/^chooser\.files\.native=.*/chooser.files.native=false/' "$preferences"
          else
            run tee -a -- "$preferences" >/dev/null <<< $'\nchooser.files.native=false'
          fi
        '';
      };
    useGlobalPkgs = true;
    useUserPackages = true;
    extraSpecialArgs = { inherit inputs; };
  };

  sops = {
    defaultSopsFile = ../../secrets/ssh.yaml;
    age = {
      keyFile = "/home/jinji/.config/sops/age/keys.txt";
      generateKey = false;
      sshKeyPaths = [ ];
    };
    secrets = {
      ssh_private_key = {
        owner = "jinji";
        mode = "0400";
      };
      ha_sudo_private_key = {
        owner = "jinji";
        mode = "0400";
      };
    };
  };

  environment.variables.SOPS_AGE_KEY_FILE = "/home/jinji/.config/sops/age/keys.txt";
}
