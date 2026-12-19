# A thin flake over default.nix, for `nix run github:psyclyx/fix` and flake
# consumers. It has no inputs: nixpkgs (and every other pin) comes from npins,
# whose fetches are all hash-locked and so allowed in pure evaluation.
{
  description = "fix: a fast, parallel Nix evaluator";

  outputs = {self}: let
    # x86_64-darwin is absent because the pinned nixpkgs (26.11) dropped it.
    systems = ["x86_64-linux" "aarch64-linux" "aarch64-darwin"];
    forAllSystems = f: builtins.listToAttrs (map (system: {
        name = system;
        value = f system;
      })
      systems);

    sources = import ./npins;
    # `system` is passed explicitly: pure flake evaluation has no
    # `builtins.currentSystem` for nixpkgs to default to.
    project = system: import ./default.nix {pkgs = import sources.nixpkgs {inherit system;};};
    # The overlay and modules don't depend on the system; any instance has them.
    any = project (builtins.head systems);
  in {
    packages = forAllSystems (system: let
      inherit (project system) fix;
    in {
      inherit fix;
      default = fix;
    });

    devShells = forAllSystems (system: {
      default = (project system).shell;
    });

    overlays.default = any.overlay;

    nixosModules = rec {
      inherit (any.nixosModules) fix;
      default = fix;
    };
    darwinModules = rec {
      inherit (any.darwinModules) fix;
      default = fix;
    };
    homeManagerModules = rec {
      inherit (any.homeManagerModules) fix;
      default = fix;
    };
  };
}
