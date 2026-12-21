{ inputs, ... }:
{
  imports = [
    ./nixos.nix
    inputs.home-manager.nixosModules.home-manager
  ];

  home-manager = {
    useGlobalPkgs = true;
    useUserPackages = true;
    users.jinji = {
      imports = [ ../../modules/home/programs/git.nix ];
      home.stateVersion = "26.05";
    };
  };

  security.sudo.extraRules = [
    {
      users = [ "jinji" ];
      commands = [
        {
          command = "ALL";
          options = [ "NOPASSWD" ];
        }
      ];
    }
  ];

  users.users.jinji.openssh.authorizedKeys.keys = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILEPtrVcxLNcVNkdjM80No+IjJ9Viijp8O13mopAwaEX jinji@inspiron-5425"
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIbTXYrsNABWfGo6T73c3Y9s/4DA5vzlNTZz8Wi2wlNd i1roche@yuri"
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDz8iF25NZTWEJoYdIZld4YaNUCuFVL4yT+IlaZz5X3u i1roche@yuri-iphone"
  ];
}
