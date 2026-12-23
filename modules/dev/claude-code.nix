{ inputs, ... }:
{
  flake-file.inputs = {
    llm-agents = {
      url = "github:numtide/llm-agents.nix";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
    # Plugins and skills load from the store, so updates go through `just update <input>`.
    superpowers = {
      url = "github:obra/superpowers";
      flake = false;
    };
    humanizer = {
      url = "github:blader/humanizer";
      flake = false;
    };
    mattpocock-skills = {
      url = "github:mattpocock/skills";
      flake = false;
    };
    claude-plugins-official = {
      url = "github:anthropics/claude-plugins-official";
      flake = false;
    };
  };

  den.aspects.dev.claude-code = {
    # `useGlobalPkgs` makes the home read the host's pkgs, so the overlay is set here.
    os.nixpkgs.overlays = [ inputs.llm-agents.overlays.shared-nixpkgs ];

    homeManager =
      {
        config,
        lib,
        pkgs,
        ...
      }:
      let
        mattpocock = "${inputs.mattpocock-skills}/skills/engineering";

        # Its name would shadow the built-in /code-review, and it points to a setup skill not installed here.
        designReview = pkgs.runCommand "design-review-skill" { } ''
          cp -r ${mattpocock}/code-review $out
          chmod -R u+w $out
          sed -i \
            -e 's/^name: code-review$/name: design-review/' \
            -e '/setup-matt-pocock-skills/d' \
            $out/SKILL.md
        '';

        # Upstream plugin config with the server pinned to a store path, so nothing joins PATH.
        lspFrom =
          plugin: package:
          lib.mapAttrs (_: s: s // { command = lib.getExe' package s.command; })
            (lib.importJSON "${inputs.claude-plugins-official}/plugins/${plugin}/.claude-plugin/plugin.json")
            .lspServers;

        # settings.json is kept writable (a copy, not a store symlink) because Claude
        # mutates it at runtime (e.g. permissions granted from a prompt).
        # We seed it declaratively here; the activation below overwrites on each switch.
        settingsFile = (pkgs.formats.json { }).generate "claude-settings.json" {
          attribution = {
            commit = "";
            pr = "";
          };
          includeCoAuthoredBy = false;
          effortLevel = "high";
          alwaysThinkingEnabled = true;
          skipDangerousModePermissionPrompt = true;
        };
      in
      {
        programs = {
          # The native module owns the package, plugins, skills and CLAUDE.md (read-only is fine).
          # Leaving `settings` empty makes it skip settings.json, which the activation below writes.
          claude-code = {
            enable = true;
            package = pkgs.llm-agents.claude-code;
            plugins = [
              inputs.superpowers
              inputs.humanizer
              "${inputs.claude-plugins-official}/plugins/pr-review-toolkit"
            ];
            # improve-codebase-architecture loads codebase-design for its vocabulary.
            skills = {
              codebase-design = "${mattpocock}/codebase-design";
              improve-codebase-architecture = "${mattpocock}/improve-codebase-architecture";
              domain-modeling = "${mattpocock}/domain-modeling";
              design-review = designReview;
            };
            lspServers =
              lspFrom "jdtls-lsp" pkgs.jdt-language-server
              // lspFrom "typescript-lsp" pkgs.typescript-language-server;

            context = ''
              # Global Guidelines

              ## Communication

              - Be concise and direct — lead with the answer, no filler or flattery.
              - Ask when genuinely ambiguous — prefer a quick clarifying question over guessing on decisions that are hard to reverse.

              ## Coding Principles

              - **DRY** — one source of truth; extract shared logic instead of duplicating it.
              - **YAGNI** — build for current needs, not speculative future ones.
              - **KISS** — prefer the simplest solution that works; boring over clever.
              - **SRP** — a module or function does one thing.
              - **Low coupling & high cohesion** — minimize dependencies between modules; keep related logic together in one place.

              ## Code Style

              - Match surrounding style — follow the conventions already in the file and repo rather than importing your own.
              - Prefer editing existing files over creating new ones; don't add files (docs, scripts) that weren't requested.
              - Avoid self-explanatory comments. Comment only when the reason is hard to guess from the code — explain WHY the code exists, not WHAT it does.

              ## Dev Environment

              - Most projects I own use a `nix develop` shell and a `justfile` for common commands — run tooling inside the dev shell and prefer existing `just` recipes over raw commands.
              - Keep recipe naming consistent across repos so the dev experience stays uniform; follow the repo's existing naming scheme when adding recipes.
              - If a CLI command is run repeatedly, consider adding it as a `just` recipe.

              ## Verification

              - Verify before claiming done — run the build, tests, and lint, and cite the output. Never assert "it works" without evidence.

              ## Safety

              - Never commit secrets — respect existing secret management (SOPS, env, etc.).
              - Confirm before irreversible or outward-facing actions (force-push, deleting data, publishing).

              ## Git Commits

              Follow [Conventional Commits v1.0.0](https://www.conventionalcommits.org/en/v1.0.0/): `<type>[(scope)][!]: <description>`

              Types: `feat`, `fix`, `docs`, `refactor`, `chore`, `test`, `style`, `ci`, `perf`, `build`. Use `!` or `BREAKING CHANGE:` footer for breaking changes.

              ## Git Branches

              Branch names MUST follow: `<type>/<short-description>`

              - Name the branch after the primary goal of the work, not individual commits
              - Use the same `type` prefixes as commits: `feat/`, `fix/`, `docs/`, `refactor/`, `chore/`, `test/`, `ci/`, `perf/`, `build/`
              - Use kebab-case for the description: `feat/add-wifi-module`, `fix/hyprland-crash`

              ## Pull Requests

              - PR title follows Conventional Commits format, reflecting the primary goal of the work
              - PR branch should be based off `master`
            '';
          };

          # Agent-local state and working docs, never committed to any repo.
          git.ignores = [
            ".claude/"
            ".superpowers/"
            "docs/superpowers/"
          ];
        };

        home = {
          shellAliases = {
            cl = "claude";
            cla = "claude --permission-mode auto";
            cly = "claude --dangerously-skip-permissions";
          };

          activation = {
            claudeSettings = config.lib.dag.entryAfter [ "writeBoundary" ] ''
              target="${config.home.homeDirectory}/.claude/settings.json"
              run mkdir -p "$(dirname "$target")"
              run install -m 0644 ${settingsFile} "$target"
            '';
          };
        };
      };
  };
}
