{
  config,
  lib,
  inputs,
  pkgs,
  ...
}:
let
  inherit (config.homelab.ha) threeVotingMembers;
  inherit (config.networking) hostName;
  addresses = import ../../../../lib/ha-deploy-nodes.nix;
  nodeNetwork = {
    rock3b = {
      address = addresses.rock3b;
      interface = "end0";
    };
    cubiea5e = {
      address = addresses.cubiea5e;
      interface = "end1";
    };
    ryzen = {
      address = addresses.ryzen;
      interface = "enp39s0";
    };
  };
  forgejoVip = "192.168.11.231";

  sbcNames = [
    "rock3b"
    "cubiea5e"
  ];
  memberNames = sbcNames ++ lib.optional threeVotingMembers "ryzen";
  nodes = map (name: {
    inherit name;
    inherit (nodeNetwork.${name}) address;
  }) memberNames;
  interfaces = lib.genAttrs memberNames (name: nodeNetwork.${name}.interface);
  ryzenIsMember = hostName == "ryzen" && threeVotingMembers;
  ryzenIsWitness = hostName == "ryzen" && !threeVotingMembers;
in
{
  imports = [
    ./blog.nix
    ./deploy.nix
    ./forgejo.nix
    ./grafana.nix
    ./member.nix
    ./nix-cache.nix
    ./probe.nix
    ./prometheus.nix
    ./sbd.nix
    ./witness.nix
    (import ./drbd.nix {
      resource = "forgejo";
      interface = interfaces.${hostName} or nodeNetwork.ryzen.interface;
      size = "16G";
      nodes = {
        rock3b = {
          id = 0;
          inherit (nodeNetwork.rock3b) address;
          disk = "/dev/disk/by-partuuid/3767b133-02";
        };
        cubiea5e = {
          id = 1;
          inherit (nodeNetwork.cubiea5e) address;
          disk = "/dev/disk/by-partuuid/30d88c59-02";
        };
        ryzen = {
          id = 2;
          inherit (nodeNetwork.ryzen) address;
          disk = "none";
        };
      };
      driver =
        cfg:
        let
          drbd = cfg.boot.kernelPackages.drbd.override (
            lib.optionalAttrs (cfg.networking.hostName != "ryzen") {
              # The pinned unstable Coccinelle build fails in OCaml 4.14.5's manpages.
              coccinelle = inputs.nixpkgs-stable.legacyPackages.x86_64-linux.coccinelle;
            }
          );
        in
        drbd.overrideAttrs (old: {
          patches =
            (old.patches or [ ])
            ++ lib.optional (
              old.version == "9.3.4" && lib.versionAtLeast cfg.boot.kernelPackages.kernel.version "7.4"
            ) ./drbd-linux-7.4.patch;
        });
    })
  ];

  options.homelab.ha.threeVotingMembers = lib.mkEnableOption "Ryzen as a Corosync voting member";

  config = {
    homelab.ha = {
      threeVotingMembers = true;
      member = {
        enable = lib.mkIf ryzenIsMember true;
        inherit nodes;
        witness = if threeVotingMembers then null else nodeNetwork.ryzen.address;
        interface = interfaces.${hostName} or "";
      };
      sbd.enable = lib.mkIf ryzenIsMember true;
      witness = {
        enable = ryzenIsWitness;
        inherit (nodeNetwork.ryzen) address interface;
        clients = map (name: nodeNetwork.${name}.address) sbcNames;
      };
      probe = {
        inherit interfaces;
        address = if config.homelab.ha.member.enable then forgejoVip else null;
      };

      forgejo.vip = forgejoVip;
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
      blog = {
        enable = true;
        vip = "192.168.11.232";
        tunnelId = "46c7bbc2-fb14-4813-ae5d-77cdddb3478f";
      };
      prometheus = {
        enable = true;
        vip = "192.168.11.235";
      };
    };

    boot.kernelModules = lib.optional ryzenIsMember "sp5100_tco";

    systemd.services.forgejo-drbd-witness = lib.mkIf ryzenIsWitness {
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
        assertion = !config.homelab.ha.member.enable || lib.elem hostName memberNames;
        message = "Only configured members may run Pacemaker in the home HA cluster.";
      }
      {
        assertion = !config.homelab.ha.witness.enable || hostName == "ryzen";
        message = "Only Ryzen may run QNetd in the home HA cluster.";
      }
    ];
  };
}
