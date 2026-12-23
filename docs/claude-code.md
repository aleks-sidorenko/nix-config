# Claude Code

What the `dev.claude-code` aspect (`modules/dev/claude-code.nix`) gives
Claude Code on every host that includes it. Plugins and skills load from the
Nix store, so they update only through `just update <input>`.

## Plugins

| Plugin | Source | What it adds |
| --- | --- | --- |
| superpowers | `obra/superpowers` | Process skills: brainstorming, writing and executing plans, TDD, systematic debugging, worktrees, requesting and receiving review, verification before completion |
| humanizer | `blader/humanizer` | Rewrites prose that reads as machine-written |
| pr-review-toolkit | `anthropics/claude-plugins-official` | `/pr-review-toolkit:review-pr` and agents for code review, comments, tests, silent failures, type design and simplification |

## Skills

All from `mattpocock/skills` (`skills/engineering`).

| Skill | Invoked by | What it does |
| --- | --- | --- |
| codebase-design | model or `/codebase-design` | Vocabulary and principles for deep modules: interface, seam, depth, adapter |
| improve-codebase-architecture | `/improve-codebase-architecture` only | Scans for deepening opportunities and reports them as HTML; reads `GLOSSARY.md` and `docs/adr/` |
| domain-modeling | model or `/domain-modeling` | Challenges domain terms and records them in `GLOSSARY.md` and ADRs |
| design-review | model or `/design-review` | Reviews a diff since a fixed point on two axes: repo standards plus Fowler smells, and the originating spec |

`design-review` is upstream's `code-review`, renamed so it does not shadow the
built-in `/code-review`, patched as text at evaluation; it asks where the spec
is instead of reading an issue tracker.

## Language servers

Opt-in per project, like the toolchains: each dev stack (`modules/dev/stacks.nix`)
puts its servers in its env and declares them to Claude Code by bare command
name, so a server starts only in a project whose `.envrc` uses that stack.
Starting `claude` elsewhere leaves them off. Config comes from the stack's
`claude-plugins-official` plugin where one exists.

| Stack | Server | Package | Files |
| --- | --- | --- | --- |
| `jvm` | jdtls (`jdtls-lsp`) | `jdt-language-server` | `.java` |
| `jvm` | metals | `metals` | `.scala`, `.sbt`, `.sc` |
| `node` | typescript (`typescript-lsp`) | `typescript-language-server` | `.ts`, `.tsx`, `.js`, `.jsx`, `.mts`, `.cts`, `.mjs`, `.cjs` |

The TypeScript server uses the project's own `typescript` from
`node_modules`. The `stacks-<host>` check fails when a declared command is not
on its stack's PATH.

nvim (`modules/cli/nvim.nix`) runs the same servers: it bundles its own, but
marks them `packageFallback`, so a stack's copy on PATH wins.

## Built in

Claude Code ships these without any configuration: `/code-review` (effort
`low` to `max`), `/security-review`, `/simplify`.

## Adding one

- A plugin: a `flake = false` input, then a path in `programs.claude-code.plugins`.
- A skill: a directory with `SKILL.md` in `programs.claude-code.skills`.
- A language server: its package in a stack's `env` and its entry in that stack's `lspServers`.

Extend the `dev-claude-code` eval test (`modules/hosts/workbook/default.nix`)
and this file in the same change.
