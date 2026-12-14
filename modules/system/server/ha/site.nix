{
  config,
  lib,
  inputs,
  ...
}:
let
  nodes = [
    {
      name = "rock3b";
      address = "192.168.11.101";
    }
    {
      name = "cubiea5e";
      address = "192.168.11.103";
    }
  ];
  witness = "192.168.11.201";
  interfaces = {
    rock3b = "end0";
    cubiea5e = "end1";
  };
in
{
  imports = [
    ./member.nix
    ./probe.nix
    ./sbd.nix
    ./witness.nix
    (import ./drbd-probe.nix {
      interface = interfaces.${config.networking.hostName} or "enp39s0";
      size = "128M";
      nodes = {
        rock3b = {
          id = 0;
          inherit (builtins.elemAt nodes 0) address;
          disk = "/dev/disk/by-id/usb-PTK_C30_0701114045D74E59-0:0-part1";
        };
        cubiea5e = {
          id = 1;
          inherit (builtins.elemAt nodes 1) address;
          disk = "/dev/disk/by-id/usb-BUFFALO_USB_Flash_Disk_0718321F37B09B67-0:0-part1";
        };
        ryzen = {
          id = 2;
          address = witness;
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

  homelab.ha = {
    member = {
      inherit nodes witness;
      interface = interfaces.${config.networking.hostName} or "";
    };
    probe = {
      inherit interfaces;
      address = if config.homelab.ha.member.enable then "192.168.11.231" else null;
    };
    witness = {
      address = witness;
      interface = "enp39s0";
      clients = map (node: node.address) nodes;
    };
  };

  assertions = [
    {
      assertion =
        !config.homelab.ha.member.enable
        || lib.elem config.networking.hostName (map (node: node.name) nodes);
      message = "Only the SBCs may run Pacemaker in the home HA cluster.";
    }
    {
      assertion = !config.homelab.ha.witness.enable || config.networking.hostName == "ryzen";
      message = "Only Ryzen may run QNetd in the home HA cluster.";
    }
  ];
}
