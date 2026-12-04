{ config, ... }:
{
  den.aspects.cli.pdf = {
    os.nixpkgs.overlays = [ config.flake.overlays.default ];

    homeManager =
      { pkgs, ... }:
      {
        home.packages = [
          pkgs.pdf-tools
          # For what the wrappers do not cover: pages, merging PDFs, gs presets.
          pkgs.pdfcpu
          pkgs.ghostscript
        ];
      };
  };
}
