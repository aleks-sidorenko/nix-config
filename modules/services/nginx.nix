{
  config,
  den,
  lib,
  ...
}:
let
  realHosts =
    aspect:
    lib.filterAttrs (name: _: config.flake.nixosConfigurations ? ${name}) (config.hostsWith aspect);

  withDefaults =
    vhost:
    {
      requiresProxyAuth = false;
      proxyWebsockets = true;
      clientMaxBodySize = "10m";
      locations = { };
    }
    // vhost;

  # Backends start slowly, so a vhost is polled until it answers. Only an
  # unreachable ingress (000) or a failing backend (5xx) is wrong; a vhost
  # that needs proxy auth must refuse a request carrying no credentials.
  checkFor =
    serverName: requiresProxyAuth:
    let
      status = "curl -sk -o /dev/null -w '%{http_code}' --resolve ${serverName}:443:127.0.0.1 https://${serverName}/";
      command =
        if requiresProxyAuth then
          ''[ "$(${status})" = 401 ]''
        else
          ''c=$(${status}); [ "$c" -gt 0 ] && [ "$c" -lt 500 ]'';
    in
    "machine.wait_until_succeeds(${builtins.toJSON command})";

  redirectCheckFor =
    serverName:
    "machine.succeed(${builtins.toJSON ''[ "$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: ${serverName}' http://127.0.0.1/)" = 301 ]''})";

  # No certificate for a name nginx doesn't serve: the handshake itself fails
  # (35), where serving another site's certificate would reach the 444 (52).
  # Read in Python: the driver's shell stops at curl's failure before a test of $?.
  rejectCheck = ''assert machine.execute("curl -sk --resolve unknown.invalid:443:127.0.0.1 https://unknown.invalid/")[0] == 35'';

  duplicateNames =
    vhosts: lib.attrNames (lib.filterAttrs (_: vs: lib.length vs > 1) (lib.groupBy (v: v.name) vhosts));

  # Without the catch-all, which serves no name.
  served = config: removeAttrs config.services.nginx.virtualHosts [ "_" ];
in
{
  den.quirks.vhosts.description = "Services nginx proxies to: { name; port; requiresProxyAuth ? false; proxyWebsockets ? true; clientMaxBodySize ? \"10m\"; locations ? { }; }, served at `<name>.<public>`, the `system.networking.domains.public` setting.";

  den.aspects.services.nginx = {
    # Ingress is scoped to the tailnet interface.
    includes = [
      den.aspects.security.sops
      den.aspects.services.tailscale
      den.aspects.system.networking
    ];

    # Read back from the rendered vhosts, so a record exists for each name
    # nginx serves and for no other.
    published-names =
      { config, ... }:
      lib.mapAttrsToList (_: vhost: vhost.serverName) (served config);

    # Read back from the rendered vhosts, so each check tests what nginx serves.
    installChecks =
      { config, ... }:
      lib.concatLists (
        lib.mapAttrsToList (_: vhost: [
          (checkFor vhost.serverName (vhost.basicAuthFile != null))
          (redirectCheckFor vhost.serverName)
        ]) (served config)
      )
      ++ [ rejectCheck ];

    # Reboots keep the certificate, so they never re-order against the
    # issuer's rate limits.
    persist.directories = [ "/var/lib/acme" ];

    nixos =
      {
        config,
        host,
        pkgs,
        vhosts,
        ...
      }:
      let
        published = map withDefaults vhosts;
        htpasswd = config.sops.secrets."service-ingress-htpasswd".path;
        inherit (host.settings.system.networking.domains) public;
      in
      {
        # listToAttrs would keep one of two same-named vhosts and drop the other.
        assertions = [
          {
            assertion = duplicateNames vhosts == [ ];
            message = "vhosts: ${lib.concatStringsSep ", " (duplicateNames vhosts)} contributed more than once; vhost names must be unique.";
          }
        ];

        # Always declared, so a host can't gain an auth-requiring vhost without it.
        sops.secrets."service-ingress-htpasswd" = {
          owner = config.services.nginx.user;
          inherit (config.services.nginx) group;
          mode = "0400";
        };

        # Read by systemd's LoadCredential, so root-owned is enough.
        sops.secrets."service-ingress-acme-token" = { };

        # One wildcard over every site: the issuer never reaches the host, and
        # the certificate log names no service.
        security.acme = {
          acceptTerms = true;
          certs.${public} = {
            extraDomainNames = [ "*.${public}" ];
            dnsProvider = "cloudflare";
            # A fixed wait instead of lego's propagation checks: they query over
            # UDP from the host, and uplinks that intercept port 53 answer from a
            # resolver that has cached the challenge name's NXDOMAIN.
            extraLegoFlags = [
              "--dns.propagation-wait"
              "60s"
            ];
            credentialFiles.CF_DNS_API_TOKEN_FILE = config.sops.secrets."service-ingress-acme-token".path;
            inherit (config.services.nginx) group;
          };
        };

        services.nginx = {
          enable = true;
          recommendedTlsSettings = true;
          recommendedOptimisation = true;
          recommendedGzipSettings = true;

          proxyTimeout = "600s";

          appendHttpConfig = ''
            proxy_headers_hash_max_size 1024;
            proxy_headers_hash_bucket_size 128;
          '';

          virtualHosts =
            lib.listToAttrs (
              map (
                vhost:
                lib.nameValuePair vhost.name (
                  {
                    serverName = "${vhost.name}.${public}";
                    useACMEHost = public;
                    forceSSL = true;
                    extraConfig = ''
                      client_max_body_size ${vhost.clientMaxBodySize};
                    '';
                    locations = vhost.locations // {
                      "/" = {
                        proxyPass = "http://127.0.0.1:${toString vhost.port}";
                        recommendedProxySettings = true;
                        inherit (vhost) proxyWebsockets;
                        extraConfig = ''
                          proxy_buffering off;
                        '';
                      };
                    };
                  }
                  // lib.optionalAttrs vhost.requiresProxyAuth { basicAuthFile = htpasswd; }
                )
              ) published
            )
            // {
              # An unmatched Host would otherwise fall through to whichever vhost
              # nginx defines first, silently serving the wrong service. 444 closes
              # the connection without a response, so a stale name fails visibly.
              "_" = {
                default = true;
                rejectSSL = true;
                extraConfig = "return 444;";
              };
            };
        };

        # Split-horizon LAN DNS points the service names at this host's LAN
        # address, so the LAN reaches nginx directly and the ports are open on
        # every interface. Proxy-auth sites rely on basic auth there too; 80
        # only redirects to 443.
        networking.firewall.allowedTCPPorts = [
          80
          443
        ];

        installTest.extraConfig = {
          environment.systemPackages = [ pkgs.curl ];
          # No network to order over; nginx serves the self-signed placeholder.
          systemd.services."acme-order-renew-${public}".enable = lib.mkForce false;
          systemd.timers."acme-renew-${public}".enable = lib.mkForce false;
        };
      };
  };

  evalTests = {
    nginx-duplicate-vhosts = {
      expr = duplicateNames [
        { name = "a"; }
        { name = "b"; }
        { name = "a"; }
      ];
      expected = [ "a" ];
    };

    nginx-vhost-checks = {
      expr = [
        (checkFor "open.example.test" false)
        (checkFor "guarded.example.test" true)
        (redirectCheckFor "open.example.test")
        rejectCheck
      ];
      expected = [
        ''machine.wait_until_succeeds("c=$(curl -sk -o /dev/null -w '%{http_code}' --resolve open.example.test:443:127.0.0.1 https://open.example.test/); [ \"$c\" -gt 0 ] && [ \"$c\" -lt 500 ]")''
        ''machine.wait_until_succeeds("[ \"$(curl -sk -o /dev/null -w '%{http_code}' --resolve guarded.example.test:443:127.0.0.1 https://guarded.example.test/)\" = 401 ]")''
        ''machine.succeed("[ \"$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: open.example.test' http://127.0.0.1/)\" = 301 ]")''
        ''assert machine.execute("curl -sk --resolve unknown.invalid:443:127.0.0.1 https://unknown.invalid/")[0] == 35''
      ];
    };

    nginx-serves-tls = config.perHost (realHosts den.aspects.services.nginx) (
      name: host:
      let
        inherit (config.flake.nixosConfigurations.${name}.config.services.nginx) virtualHosts;
        public = host.settings.system.networking.domains.public;
      in
      virtualHosts._.rejectSSL
      && lib.all (v: v.forceSSL && v.useACMEHost == public) (
        lib.attrValues (removeAttrs virtualHosts [ "_" ])
      )
    ) true;

    nginx-wildcard-cert =
      config.perHost (realHosts den.aspects.services.nginx)
        (
          name: host:
          let
            c = config.flake.nixosConfigurations.${name}.config;
            public = host.settings.system.networking.domains.public;
            cert = c.security.acme.certs.${public};
          in
          {
            inherit (cert) dnsProvider extraLegoFlags;
            wildcard = cert.extraDomainNames == [ "*.${public}" ];
            token = cert.credentialFiles ? CF_DNS_API_TOKEN_FILE;
            readableByNginx = cert.group == c.services.nginx.group;
          }
        )
        {
          dnsProvider = "cloudflare";
          extraLegoFlags = [
            "--dns.propagation-wait"
            "60s"
          ];
          wildcard = true;
          token = true;
          readableByNginx = true;
        };

    nginx-persists-acme = config.perHost (realHosts den.aspects.services.nginx) (
      name: host:
      lib.elem "/var/lib/acme" (
        map (d: d.dirPath)
          config.flake.nixosConfigurations.${name}.config.environment.persistence.${host.settings.storage.impermanence.root}.directories
      )
    ) true;

    install-never-orders-certs =
      config.installTests.perTestedHost den.aspects.services.nginx
        (
          name: host:
          let
            ordering =
              system:
              let
                public = host.settings.system.networking.domains.public;
              in
              {
                order = system.config.systemd.services."acme-order-renew-${public}".enable;
                renew = system.config.systemd.timers."acme-renew-${public}".enable;
              };
          in
          {
            installed = ordering (config.installTests.installedSystem host);
            real = ordering config.flake.nixosConfigurations.${name};
          }
        )
        {
          installed = {
            order = false;
            renew = false;
          };
          real = {
            order = true;
            renew = true;
          };
        };
  };
}
