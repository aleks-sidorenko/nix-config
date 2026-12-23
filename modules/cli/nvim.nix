{
  den,
  inputs,
  lib,
  ...
}:
{
  flake-file.inputs = {
    nix-nvim = {
      url = "github:aleks-sidorenko/nix-nvim";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    nixvim = {
      url = "github:nix-community/nixvim/nixos-26.05";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  den.aspects.cli.nvim = {
    includes = [ (den.batteries.unfree [ "cmp-emoji" ]) ];

    homeManager = {
      imports = [ inputs.nix-nvim.homeManagerModules.default ];

      programs.nix-nvim = {
        enable = true;
        theme = "catppuccin";
        dev = {
          java.enable = true;
          scala.enable = true;
          typescript.enable = true;
        };
        ai.claude-code.enable = true;
        extraConfig = {
          # The CLI is installed separately; nixvim would otherwise build its own copy.
          dependencies.claude-code.enable = false;
          # A project's stack puts the same servers on PATH; theirs win, the bundled ones cover the rest.
          plugins.lsp.servers = lib.genAttrs [ "jdtls" "metals" "ts_ls" ] (_: {
            packageFallback = true;
          });
        };
      };

      home = {
        shellAliases.vimdiff = "nvim -d";
        sessionVariables = {
          VISUAL = "nvim";
          EDITOR = "nvim";
        };
      };
    };
  };
}
