{
  config,
  lib,
  inputs,
  pkgs,
  ...
}:
let
  inherit (config.homelab.ha) threeVotingMembers;
  sbcNodes = [
    {
      name = "rock3b";
      address = "192.168.11.101";
    }
    {
      name = "cubiea5e";
      address = "192.168.11.103";
    }
  ];
  ryzenAddress = "192.168.11.201";
  nodes =
    sbcNodes
    ++ lib.optional threeVotingMembers {
      name = "ryzen";
      address = ryzenAddress;
    };
  forgejoVip = "192.168.11.231";
  interfaces = {
    rock3b = "end0";
    cubiea5e = "end1";
  }
  // lib.optionalAttrs threeVotingMembers {
    ryzen = "enp39s0";
  };
in
{
  imports = [
    ./blog.nix
    ./forgejo.nix
    ./grafana.nix
    ./member.nix
    ./nix-cache.nix
    ./probe.nix
    ./sbd.nix
    ./witness.nix
    (import ./drbd.nix {
      resource = "forgejo";
      interface = interfaces.${config.networking.hostName} or "enp39s0";
      size = "16G";
      nodes = {
        rock3b = {
          id = 0;
          inherit (builtins.elemAt nodes 0) address;
          disk = "/dev/disk/by-partuuid/3767b133-02";
        };
        cubiea5e = {
          id = 1;
          inherit (builtins.elemAt nodes 1) address;
          disk = "/dev/disk/by-partuuid/30d88c59-02";
        };
        ryzen = {
          id = 2;
          address = ryzenAddress;
          disk = "none";
        };
      };
      driver =
        cfg:
        if cfg.networking.hostName == "ryzen" then
          cfg.boot.kernelPackages.drbd
        else
          # The pinned unstable Coccinelle build fails in OCaml 4.14.5's manpages.
          cfg.boot.kernelPackages.drbd.override {
            coccinelle = inputs.nixpkgs-stable.legacyPackages.x86_64-linux.coccinelle;
          };
    })
  ];

  options.homelab.ha.threeVotingMembers = lib.mkEnableOption "Ryzen as a Corosync voting member";

  config = {
    homelab.ha = {
      nixCache = {
        enable = true;
        vip = "192.168.11.234";
        tunnelId = "d2681014-8dc6-4378-bd6e-5a76e0efd8b6";
      };
      grafana = {
        enable = true;
        vip = "192.168.11.233";
        tunnelId = "aaad6593-c469-40a9-b5bc-bf4be748ea85";
      };
      threeVotingMembers = true;
      blog = {
        enable = true;
        vip = "192.168.11.232";
        tunnelId = "46c7bbc2-fb14-4813-ae5d-77cdddb3478f";
      };
      forgejo.vip = forgejoVip;
      member = {
        inherit nodes;
        witness = if threeVotingMembers then null else ryzenAddress;
        interface = interfaces.${config.networking.hostName} or "";
      };
      probe = {
        inherit interfaces;
        address = if config.homelab.ha.member.enable then forgejoVip else null;
      };
      member.enable = lib.mkIf (threeVotingMembers && config.networking.hostName == "ryzen") true;
      sbd.enable = lib.mkIf (threeVotingMembers && config.networking.hostName == "ryzen") true;
      witness = {
        enable = config.networking.hostName == "ryzen" && !threeVotingMembers;
        address = ryzenAddress;
        interface = "enp39s0";
        clients = map (node: node.address) sbcNodes;
      };
    };

    boot.kernelModules = lib.optional (
      threeVotingMembers && config.networking.hostName == "ryzen"
    ) "sp5100_tco";

    systemd.services.forgejo-drbd-witness =
      lib.mkIf (config.networking.hostName == "ryzen" && !threeVotingMembers)
        {
          description = "Diskless DRBD quorum witness for Forgejo";
          wantedBy = [ "multi-user.target" ];
          wants = [ "network-online.target" ];
          after = [ "network-online.target" ];
          path = [ pkgs.kmod ];
          restartIfChanged = false;
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = "${pkgs.drbd}/bin/drbdadm adjust forgejo";
            ExecStop = "${pkgs.drbd}/bin/drbdadm down forgejo";
          };
        };

    assertions = [
      {
        assertion =
          !config.homelab.ha.member.enable
          || lib.elem config.networking.hostName (map (node: node.name) nodes);
        message = "Only configured members may run Pacemaker in the home HA cluster.";
      }
      {
        assertion = !config.homelab.ha.witness.enable || config.networking.hostName == "ryzen";
        message = "Only Ryzen may run QNetd in the home HA cluster.";
      }
    ];
  };
}
