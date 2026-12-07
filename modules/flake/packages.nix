{ config, lib, ... }:
let
  # Each folder under packages/ is a callPackage file usable outside this flake.
  dir = ../../packages;
  names = lib.attrNames (lib.filterAttrs (_: type: type == "directory") (builtins.readDir dir));
  build = callPackage: lib.genAttrs names (name: callPackage (dir + "/${name}/package.nix") { });
in
{
  options.packagesOverlay = lib.mkOption {
    type = lib.types.raw;
    readOnly = true;
    description = "`overlays.default`, for the aspects that install a package: a NixOS host reading it through `flake` makes the flake's outputs depend on themselves.";
  };

  config = {
    packagesOverlay = final: _prev: build final.callPackage;
    flake.overlays.default = config.packagesOverlay;

    perSystem =
      { pkgs, ... }:
      let
        # Packages take each other as arguments, as the overlay's `final` gives them.
        packages = build (lib.callPackageWith (pkgs // packages));
      in
      {
        inherit packages;
        # Building a package runs its checkPhase.
        checks = lib.mapAttrs' (name: lib.nameValuePair "package-${name}") packages;
      };
  };
}
