{
  config,
  den,
  lib,
  ...
}:
let
  port = 8191;

  inherit (config.installTests) perTestedHost;
in
{
  den.aspects.services.flaresolverr = {
    # Without fonts its browser aborts at launch; the service itself is off in
    # the test VM (below).
    installChecks = [ ''machine.succeed("test -e /etc/fonts/fonts.conf")'' ];

    nixos =
      { lib, pkgs, ... }:
      {
        services.flaresolverr = {
          enable = true;
          package = pkgs.unstable.flaresolverr;
          inherit port;
        };

        systemd.services.flaresolverr = {
          # Upstream listens on all interfaces; only local indexer managers talk to it.
          environment.HOST = "127.0.0.1";
          # It only listens after its browser self-test, so units ordered after it
          # would otherwise start while it still refuses connections.
          serviceConfig = {
            ExecStartPost = "${pkgs.bash}/bin/bash -c 'until ${lib.getExe pkgs.curl} -sf http://127.0.0.1:${toString port}/ >/dev/null; do sleep 1; done'";
            # The self-test launches a browser, which can outlast the default while
            # the rest of the host is still booting.
            TimeoutStartSec = "3min";
          };
        };

        # Its browser's font manager aborts without /etc/fonts.
        fonts.fontconfig.enable = true;

        # The test VM's 1 GB can't fit the browser beside every other service;
        # it only swaps until its own startup check times out.
        installTest.extraConfig.services.flaresolverr.enable = lib.mkForce false;
      };
  };

  evalTests.flaresolverr-ready-when-serving =
    config.perHost
      (lib.filterAttrs (name: _: config.flake.nixosConfigurations ? ${name}) (
        config.hostsWith den.aspects.services.flaresolverr
      ))
      (
        name: _:
        lib.hasInfix "127.0.0.1:${toString port}/"
          config.flake.nixosConfigurations.${name}.config.systemd.services.flaresolverr.serviceConfig.ExecStartPost
      )
      true;

  evalTests.flaresolverr-fontconfig = perTestedHost den.aspects.services.flaresolverr (
    _: host: (config.installTests.installedSystem host).config.fonts.fontconfig.enable
  ) true;
}
