{ config, lib, ... }:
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
in
{
  imports = [
    ./member.nix
    ./witness.nix
  ];

  homelab.ha = {
    member = {
      inherit nodes witness;
      interface = if config.networking.hostName == "rock3b" then "end0" else "end1";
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
