# The hosts including `aspect` that build a NixOS system for eval tests to read;
# `hostsWith` spans every platform.
{ config, lib }:
aspect:
lib.filterAttrs (name: _: config.flake.nixosConfigurations ? ${name}) (config.hostsWith aspect)
