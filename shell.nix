let
  lock = builtins.fromJSON (builtins.readFile ./flake.lock);
  rootInputs = lock.nodes.${lock.root}.inputs;
  fetchInput = name: builtins.fetchTree lock.nodes.${rootInputs.${name}}.locked;

  nixpkgs = fetchInput "nixpkgs";
  deployRsSrc = fetchInput "deploy-rs";

  pkgs = import nixpkgs { };
  deployRsFlake = import "${deployRsSrc}/flake.nix";
  deployRsOverlay =
    (deployRsFlake.outputs {
      self = { };
      nixpkgs = null;
      utils.lib = {
        defaultSystems = [ ];
        eachSystem = _: _: { };
      };
    }).overlays.default;
  deployRs = (deployRsOverlay pkgs pkgs).deploy-rs.deploy-rs;
in
import ./lib/devshell.nix {
  inherit pkgs deployRs;
}
